-- Closes the tables to anyone who is not logged in, and limits each login to its own society
-- (phase 2 of the access hardening; phase 1 is 20261226150000_server_side_login.sql).
--
-- The apps have their own logins, so the API could not tell who was calling and every table was
-- readable and writable with the public key. Now each device signs in to Supabase anonymously,
-- which gives it a private identity (`auth.uid()`), and the `app_login_*` functions tie that
-- identity to the admin, guard, resident or superadmin who proved who they are.
--
-- Applying this file changes nothing for users: every new rule also passes while the tables are
-- "open", which stays the default. When the updated apps are live, close the tables with
--   SELECT private.lock_tables();
-- and undo that at any time with
--   SELECT private.unlock_tables();
-- Steps and requirements: docs/architecture/TABLE-ACCESS.md.

-- ---------------------------------------------------------------------------
-- Settings and sessions
-- ---------------------------------------------------------------------------

ALTER TABLE private.login_settings
  ADD COLUMN tables_locked boolean NOT NULL DEFAULT false,
  -- true: a phone nobody registered may join any flat after an OTP, as before.
  ADD COLUMN otp_self_join boolean NOT NULL DEFAULT false,
  -- Lets the database itself (cron, triggers) call Edge Functions that check their caller.
  ADD COLUMN internal_key uuid NOT NULL DEFAULT gen_random_uuid();

CREATE TABLE private.app_sessions (
  auth_uid uuid PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('admin', 'guard', 'resident', 'superadmin')),
  subject_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX app_sessions_subject ON private.app_sessions (kind, subject_id);

-- A login that has passed its first check and still owes a step (authenticator code, name).
CREATE TABLE private.pending_logins (
  auth_uid uuid PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('superadmin', 'join')),
  subject_id uuid,
  flat_id uuid,
  phone text,
  method text,
  expires_at timestamptz NOT NULL DEFAULT now() + interval '20 minutes'
);

CREATE TABLE private.verified_phones (
  auth_uid uuid PRIMARY KEY,
  phone text NOT NULL,
  verified_at timestamptz NOT NULL DEFAULT now()
);

-- Fingerprint login: the device keeps a random key, the database keeps its hash.
CREATE TABLE private.device_keys (
  key_hash bytea PRIMARY KEY,
  credential_id uuid NOT NULL REFERENCES public.biometric_credentials (id) ON DELETE CASCADE,
  kind text NOT NULL,
  subject_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.app_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.pending_logins ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.verified_phones ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.device_keys ENABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- Who is calling (used inside the policies)
-- ---------------------------------------------------------------------------

CREATE FUNCTION private.tables_locked()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT tables_locked FROM private.login_settings $$;

CREATE FUNCTION private.my_kind()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT kind FROM private.app_sessions WHERE auth_uid = auth.uid() $$;

CREATE FUNCTION private.my_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT subject_id FROM private.app_sessions WHERE auth_uid = auth.uid() $$;

CREATE FUNCTION private.my_flat()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT u.flat_id FROM private.app_sessions s
  JOIN public.resident_users u ON u.id = s.subject_id
  WHERE s.auth_uid = auth.uid() AND s.kind = 'resident'
$$;

CREATE FUNCTION private.subject_society(p_kind text, p_id uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT CASE p_kind
    WHEN 'admin' THEN (SELECT society_id FROM public.admins WHERE id = p_id)
    WHEN 'guard' THEN (SELECT society_id FROM public.guards WHERE id = p_id)
    WHEN 'resident' THEN (SELECT f.society_id FROM public.resident_users u
                          JOIN public.flats f ON f.id = u.flat_id WHERE u.id = p_id)
  END
$$;

CREATE FUNCTION private.my_society()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT private.subject_society(kind, subject_id) FROM private.app_sessions WHERE auth_uid = auth.uid()
$$;

-- True while the tables are open, and always for a superadmin.
CREATE FUNCTION private.unrestricted()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT NOT private.tables_locked() OR COALESCE(private.my_kind() = 'superadmin', false) $$;

-- What a notice's target_id can contain for the calling resident.
CREATE FUNCTION private.my_notice_ids()
RETURNS text[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT ARRAY[u.flat_number, u.id::text, btrim(u.name)] FROM public.resident_users u
  WHERE private.my_kind() = 'resident' AND u.id = private.my_id()
$$;

CREATE FUNCTION private.phone10(p_phone text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$ SELECT right(regexp_replace(COALESCE(p_phone, ''), '\D', '', 'g'), 10) $$;

-- ---------------------------------------------------------------------------
-- Starting and ending sessions
-- ---------------------------------------------------------------------------

-- The profile a client gets after a login. Never contains a password or TOTP secret.
CREATE FUNCTION private.login_profile(p_kind text, p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT CASE p_kind
    WHEN 'admin' THEN (
      SELECT to_jsonb(a) - 'password' || jsonb_build_object('society_roles',
        CASE WHEN r.id IS NULL THEN NULL ELSE jsonb_build_object(
          'permissions', r.permissions, 'slug', r.slug, 'role_name', r.role_name) END)
      FROM public.admins a LEFT JOIN public.society_roles r ON r.id = a.role_id WHERE a.id = p_id)
    WHEN 'guard' THEN (SELECT to_jsonb(g) - 'password' FROM public.guards g WHERE g.id = p_id)
    WHEN 'resident' THEN (
      SELECT to_jsonb(u) - 'password' || jsonb_build_object('society_id', f.society_id)
      FROM public.resident_users u JOIN public.flats f ON f.id = u.flat_id WHERE u.id = p_id)
    WHEN 'superadmin' THEN (
      SELECT to_jsonb(s) - 'password'
        || jsonb_build_object('totp_secret', CASE WHEN COALESCE(s.totp_secret, '') <> '' THEN 'configured' END)
      FROM public.super_admins s WHERE s.id = p_id)
  END
$$;

-- Ties this device to a login and returns the login answer. A superadmin with an authenticator
-- only gets a pending login until the code is checked.
CREATE FUNCTION private.start_session(p_kind text, p_id uuid, p_code_checked boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_row jsonb := private.login_profile(p_kind, p_id);
BEGIN
  IF v_row IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  IF v_uid IS NULL THEN
    -- Without an identity the login could not be recognised afterwards.
    IF private.tables_locked() THEN RETURN jsonb_build_object('status', 'error', 'message', 'no_device_session'); END IF;
    RETURN jsonb_build_object('status', 'ok', 'row', v_row);
  END IF;

  DELETE FROM private.app_sessions WHERE auth_uid = v_uid;
  DELETE FROM private.pending_logins WHERE auth_uid = v_uid;
  IF p_kind = 'superadmin' AND NOT p_code_checked
     AND (v_row ->> 'totp_enabled')::boolean AND v_row ->> 'totp_secret' IS NOT NULL THEN
    INSERT INTO private.pending_logins (auth_uid, kind, subject_id) VALUES (v_uid, 'superadmin', p_id);
  ELSE
    INSERT INTO private.app_sessions (auth_uid, kind, subject_id) VALUES (v_uid, p_kind, p_id);
  END IF;
  RETURN jsonb_build_object('status', 'ok', 'row', v_row);
END;
$$;

CREATE FUNCTION private.describe_session(p_uid uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'locked', private.tables_locked(),
    'kind', s.kind,
    'subject_id', s.subject_id,
    'society_id', private.subject_society(s.kind, s.subject_id),
    'flat_id', (SELECT u.flat_id FROM public.resident_users u WHERE s.kind = 'resident' AND u.id = s.subject_id),
    'flat_number', (SELECT u.flat_number FROM public.resident_users u WHERE s.kind = 'resident' AND u.id = s.subject_id))
  FROM (SELECT 1) one LEFT JOIN private.app_sessions s ON s.auth_uid = p_uid
$$;

CREATE FUNCTION public.app_current_session()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT private.describe_session(auth.uid()) $$;

CREATE FUNCTION public.app_logout()
RETURNS void LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
  DELETE FROM private.app_sessions WHERE auth_uid = auth.uid();
  DELETE FROM private.pending_logins WHERE auth_uid = auth.uid();
  DELETE FROM private.verified_phones WHERE auth_uid = auth.uid();
$$;

-- A deleted login, or one whose password changes, is signed out everywhere else. The stored
-- hash is watched because `capture_password` may blank the column itself.
CREATE FUNCTION private.password_hash_changed()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  DELETE FROM private.app_sessions
  WHERE kind = OLD.kind AND subject_id = OLD.subject_id AND auth_uid IS DISTINCT FROM auth.uid();
  DELETE FROM private.device_keys WHERE kind = OLD.kind AND subject_id = OLD.subject_id;
  RETURN NULL;
END;
$$;
CREATE TRIGGER end_sessions
  AFTER DELETE OR UPDATE OF password_hash ON private.login_secrets
  FOR EACH ROW EXECUTE FUNCTION private.password_hash_changed();

-- ---------------------------------------------------------------------------
-- Logins: the checks of phase 1 move to `private`, the public functions add the session
-- ---------------------------------------------------------------------------

ALTER FUNCTION public.app_login_admin(uuid, text, text) SET SCHEMA private;
ALTER FUNCTION private.app_login_admin(uuid, text, text) RENAME TO check_admin;
ALTER FUNCTION public.app_login_guard(uuid, text, text) SET SCHEMA private;
ALTER FUNCTION private.app_login_guard(uuid, text, text) RENAME TO check_guard;
ALTER FUNCTION public.app_login_resident(uuid, uuid, text, text) SET SCHEMA private;
ALTER FUNCTION private.app_login_resident(uuid, uuid, text, text) RENAME TO check_resident;
ALTER FUNCTION public.app_login_superadmin(text, text) SET SCHEMA private;
ALTER FUNCTION private.app_login_superadmin(text, text) RENAME TO check_superadmin;
ALTER FUNCTION public.app_verify_superadmin_totp(uuid, text) SET SCHEMA private;
ALTER FUNCTION private.app_verify_superadmin_totp(uuid, text) RENAME TO check_superadmin_totp;

CREATE FUNCTION public.app_login_admin(p_society_id uuid, p_admin_id text, p_password text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE r jsonb := private.check_admin(p_society_id, p_admin_id, p_password);
BEGIN
  IF r ->> 'status' <> 'ok' THEN RETURN r; END IF;
  RETURN private.start_session('admin', (r #>> '{row,id}')::uuid);
END;
$$;

CREATE FUNCTION public.app_login_guard(p_society_id uuid, p_guard_id text, p_password text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE r jsonb := private.check_guard(p_society_id, p_guard_id, p_password);
BEGIN
  IF r ->> 'status' <> 'ok' THEN RETURN r; END IF;
  RETURN private.start_session('guard', (r #>> '{row,id}')::uuid);
END;
$$;

CREATE FUNCTION public.app_login_superadmin(p_username text, p_password text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE r jsonb := private.check_superadmin(p_username, p_password);
BEGIN
  IF r ->> 'status' <> 'ok' THEN RETURN r; END IF;
  RETURN private.start_session('superadmin', (r #>> '{row,id}')::uuid);
END;
$$;

-- The code only counts on the device that has just passed the password or fingerprint step.
CREATE FUNCTION public.app_verify_superadmin_totp(p_id uuid, p_code text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE r jsonb;
BEGIN
  IF private.tables_locked() AND NOT EXISTS (
    SELECT 1 FROM private.pending_logins
    WHERE auth_uid = auth.uid() AND kind = 'superadmin' AND subject_id = p_id AND expires_at > now()) THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  r := private.check_superadmin_totp(p_id, p_code);
  IF r ->> 'status' <> 'ok' THEN RETURN r; END IF;
  RETURN private.start_session('superadmin', p_id, true) - 'row';
END;
$$;

-- Extra answers for a resident:
--   other_flat            right password, but the phone is registered on another flat
--   new_household_member  right flat password, phone without a login yet; `step` says what the
--                         app must ask before calling app_join_flat
CREATE FUNCTION public.app_login_resident(p_society_id uuid, p_flat_id uuid, p_phone text, p_password text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  r jsonb := private.check_resident(p_society_id, p_flat_id, p_phone, p_password);
  v_key text := 'resident:' || p_society_id || ':' || p_phone;
  v_other boolean;
BEGIN
  CASE r ->> 'status'
    WHEN 'ok' THEN RETURN private.start_session('resident', (r #>> '{row,id}')::uuid);
    WHEN 'new_household_member' THEN
      IF EXISTS (SELECT 1 FROM public.resident_users WHERE phone = p_phone) THEN
        RETURN jsonb_build_object('status', 'other_flat');
      END IF;
      RETURN private.begin_join(p_flat_id, p_phone, 'password');
    WHEN 'invalid' THEN
      IF p_flat_id IS NOT NULL AND NOT private.login_blocked(v_key) THEN
        SELECT EXISTS (
          SELECT 1 FROM public.resident_users u JOIN public.flats f ON f.id = u.flat_id
          WHERE f.society_id = p_society_id AND f.id <> p_flat_id AND u.phone = p_phone
            AND private.password_matches('resident', u.id, p_password)) INTO v_other;
        PERFORM private.record_login(v_key, v_other);
        IF v_other THEN RETURN jsonb_build_object('status', 'other_flat'); END IF;
      END IF;
      RETURN r;
    ELSE RETURN r;
  END CASE;
END;
$$;

-- ---------------------------------------------------------------------------
-- OTP login. The Edge Function `verify-phone-login` checks the Firebase token and records the
-- phone for this device; the functions below never trust a phone number sent by the client.
-- ---------------------------------------------------------------------------

CREATE FUNCTION public.app_record_verified_phone(p_uid uuid, p_phone text)
RETURNS void LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
  INSERT INTO private.verified_phones (auth_uid, phone) VALUES (p_uid, private.phone10(p_phone))
  ON CONFLICT (auth_uid) DO UPDATE SET phone = excluded.phone, verified_at = now()
$$;

CREATE FUNCTION public.app_login_phone(p_kind text, p_society_id uuid, p_flat_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_phone text;
  v_id uuid;
  v_mode text;
  v_flat uuid;
BEGIN
  SELECT phone INTO v_phone FROM private.verified_phones
  WHERE auth_uid = auth.uid() AND verified_at > now() - interval '15 minutes';
  IF v_phone IS NULL OR length(v_phone) < 10 THEN RETURN jsonb_build_object('status', 'not_verified'); END IF;

  IF p_kind = 'guard' THEN
    SELECT id, auth_mode INTO v_id, v_mode FROM public.guards
    WHERE society_id = p_society_id AND private.phone10(phone) = v_phone
    ORDER BY (auth_mode = 'otp') DESC NULLS LAST LIMIT 1;
    IF v_id IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
    IF v_mode IS DISTINCT FROM 'otp' THEN RETURN jsonb_build_object('status', 'password_mode'); END IF;
    RETURN private.start_session('guard', v_id);
  END IF;

  IF p_kind IS DISTINCT FROM 'resident' THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  SELECT u.id, u.flat_id INTO v_id, v_flat
  FROM public.resident_users u JOIN public.flats f ON f.id = u.flat_id
  WHERE f.society_id = p_society_id AND u.phone = v_phone LIMIT 1;
  IF v_id IS NOT NULL THEN
    IF p_flat_id IS NOT NULL AND v_flat <> p_flat_id THEN RETURN jsonb_build_object('status', 'other_flat'); END IF;
    RETURN private.start_session('resident', v_id);
  END IF;
  IF p_flat_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.flats WHERE id = p_flat_id AND society_id = p_society_id) THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  IF EXISTS (SELECT 1 FROM public.resident_users WHERE phone = v_phone) THEN
    RETURN jsonb_build_object('status', 'other_flat');
  END IF;
  RETURN private.begin_join(p_flat_id, v_phone, 'otp');
END;
$$;

-- ---------------------------------------------------------------------------
-- First login of a phone on a flat. The relation lists match src/lib/memberCategories.ts.
-- ---------------------------------------------------------------------------

CREATE FUNCTION private.may_log_in(p_relation text)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$
  SELECT lower(btrim(COALESCE(p_relation, ''))) IN
    ('owner', 'spouse', 'son', 'daughter', 'father', 'mother', 'family', 'brother', 'sister', 'tenant')
$$;

CREATE FUNCTION private.primary_member(p_flat_id uuid)
RETURNS public.members LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT m FROM public.members m
  WHERE m.flat_id = p_flat_id
    AND (m.is_primary OR (private.may_log_in(m.relation) AND lower(btrim(m.relation)) <> 'tenant'))
  ORDER BY m.is_primary DESC NULLS LAST, m.created_at LIMIT 1
$$;

CREATE FUNCTION private.add_resident_login(p_flat_id uuid, p_phone text, p_name text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_first boolean := NOT EXISTS (SELECT 1 FROM public.resident_users WHERE flat_id = p_flat_id);
  v_id uuid;
BEGIN
  -- A blank password makes the flat's shared one apply; the first login has to choose it.
  INSERT INTO public.resident_users (flat_id, flat_number, name, phone, password, must_change_password)
  SELECT f.id, f.flat_number, p_name, p_phone, CASE WHEN v_first THEN gen_random_uuid()::text ELSE '' END, v_first
  FROM public.flats f WHERE f.id = p_flat_id
  RETURNING id INTO v_id;
  RETURN private.start_session('resident', v_id);
END;
$$;

-- Decides how a phone without a login may continue on a flat. After an OTP alone the phone must
-- already be known there (a member's or the owner's number); otherwise the flat password or the
-- admin is needed, because anyone can receive an OTP on their own phone.
CREATE FUNCTION private.begin_join(p_flat_id uuid, p_phone text, p_method text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_member public.members;
  v_primary public.members := private.primary_member(p_flat_id);
  v_step text;
BEGIN
  SELECT * INTO v_member FROM public.members
  WHERE flat_id = p_flat_id AND private.phone10(phone) = p_phone
  ORDER BY private.may_log_in(relation) DESC, is_primary DESC NULLS LAST LIMIT 1;
  IF v_member.id IS NOT NULL THEN
    IF NOT private.may_log_in(v_member.relation) AND v_member.is_primary IS NOT TRUE THEN
      RETURN jsonb_build_object('status', 'staff_no_app');
    END IF;
    RETURN private.add_resident_login(p_flat_id, p_phone, v_member.name);
  END IF;

  IF p_method = 'otp' AND private.tables_locked()
     AND NOT (SELECT otp_self_join FROM private.login_settings)
     AND NOT EXISTS (SELECT 1 FROM public.flats WHERE id = p_flat_id AND private.phone10(owner_phone) = p_phone) THEN
    RETURN jsonb_build_object('status', 'ask_admin');
  END IF;
  IF auth.uid() IS NULL THEN
    RETURN CASE WHEN private.tables_locked()
      THEN jsonb_build_object('status', 'error', 'message', 'no_device_session')
      -- App versions from phase 1 finish the join themselves while the tables are open.
      ELSE jsonb_build_object('status', 'new_household_member') END;
  END IF;

  v_step := CASE
    WHEN NOT EXISTS (SELECT 1 FROM public.members WHERE flat_id = p_flat_id) THEN 'first_primary'
    WHEN v_primary.id IS NULL THEN 'no_primary'
    WHEN private.phone10(v_primary.phone) = '' THEN 'claim_primary'
    ELSE 'new_member' END;
  INSERT INTO private.pending_logins (auth_uid, kind, flat_id, phone, method)
  VALUES (auth.uid(), 'join', p_flat_id, p_phone, p_method)
  ON CONFLICT (auth_uid) DO UPDATE SET kind = 'join', subject_id = NULL, flat_id = excluded.flat_id,
    phone = excluded.phone, method = excluded.method, expires_at = excluded.expires_at;
  RETURN jsonb_build_object('status', 'new_household_member', 'step', v_step,
    'name', CASE WHEN v_step = 'claim_primary' THEN v_primary.name END);
END;
$$;

-- p_action: 'first_primary' (name, gender), 'claim_primary', or 'new_member' (all fields).
CREATE FUNCTION public.app_join_flat(
  p_action text, p_name text DEFAULT NULL, p_gender text DEFAULT NULL, p_relation text DEFAULT NULL,
  p_id_front text DEFAULT NULL, p_id_back text DEFAULT NULL, p_police text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_join private.pending_logins;
  v_primary public.members;
  v_name text := left(btrim(COALESCE(p_name, '')), 120);
  v_staff boolean := NOT private.may_log_in(p_relation);
BEGIN
  SELECT * INTO v_join FROM private.pending_logins
  WHERE auth_uid = auth.uid() AND kind = 'join' AND expires_at > now();
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  v_primary := private.primary_member(v_join.flat_id);

  IF p_action = 'first_primary' AND v_name <> ''
     AND NOT EXISTS (SELECT 1 FROM public.members WHERE flat_id = v_join.flat_id) THEN
    INSERT INTO public.members (flat_id, name, phone, relation, gender, is_primary)
    VALUES (v_join.flat_id, v_name, v_join.phone, 'owner', NULLIF(p_gender, ''), true);
    UPDATE public.flats SET owner_name = v_name, is_occupied = true WHERE id = v_join.flat_id;
  ELSIF p_action = 'claim_primary' AND v_primary.id IS NOT NULL AND private.phone10(v_primary.phone) = '' THEN
    UPDATE public.members SET phone = v_join.phone WHERE id = v_primary.id;
    v_name := v_primary.name;
  ELSIF p_action = 'new_member' AND v_name <> '' AND btrim(COALESCE(p_relation, '')) <> '' AND v_primary.id IS NOT NULL THEN
    INSERT INTO public.members (flat_id, name, phone, relation, gender, is_primary,
                                id_photo_front, id_photo_back, police_verification)
    VALUES (v_join.flat_id, v_name, v_join.phone, p_relation, NULLIF(p_gender, ''), false,
            CASE WHEN v_staff THEN p_id_front END, CASE WHEN v_staff THEN NULLIF(p_id_back, '') END,
            CASE WHEN v_staff THEN COALESCE(p_police, 'pending') END);
    IF v_staff THEN
      DELETE FROM private.pending_logins WHERE auth_uid = auth.uid();
      RETURN jsonb_build_object('status', 'staff_no_app');
    END IF;
  ELSE
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  RETURN private.add_resident_login(v_join.flat_id, v_join.phone, v_name);
END;
$$;

-- ---------------------------------------------------------------------------
-- Fingerprint login
-- ---------------------------------------------------------------------------

-- Returns the device's key once. The caller must own the `biometric_credentials` row.
CREATE FUNCTION public.app_register_device(p_credential_id uuid)
RETURNS text LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_key text := encode(extensions.gen_random_bytes(32), 'hex');
BEGIN
  INSERT INTO private.device_keys (key_hash, credential_id, kind, subject_id)
  SELECT extensions.digest(v_key, 'sha256'), b.id, s.kind, s.subject_id
  FROM public.biometric_credentials b
  JOIN private.app_sessions s ON s.kind = b.user_type AND s.subject_id = b.user_id
  WHERE b.id = p_credential_id AND s.auth_uid = auth.uid();
  RETURN CASE WHEN FOUND THEN v_key END;
END;
$$;

CREATE FUNCTION public.app_login_device(p_kind text, p_key text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  SELECT subject_id INTO v_id FROM private.device_keys
  WHERE key_hash = extensions.digest(COALESCE(p_key, ''), 'sha256') AND kind = p_kind;
  IF v_id IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  RETURN private.start_session(p_kind, v_id);
END;
$$;

-- ---------------------------------------------------------------------------
-- What the login screen may know, and requests made from it
-- ---------------------------------------------------------------------------

CREATE FUNCTION public.app_login_societies()
RETURNS TABLE (id uuid, name text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT s.id, s.name FROM public.societies s WHERE s.is_active ORDER BY s.name $$;

CREATE FUNCTION public.app_login_flats(p_society_id uuid)
RETURNS TABLE (id uuid, flat_number text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT f.id, f.flat_number FROM public.flats f WHERE f.society_id = p_society_id ORDER BY f.flat_number $$;

-- Tells the society's admin that someone needs a new password. It answers the same whether or
-- not the account exists.
CREATE FUNCTION public.app_request_password_reset(p_society_id uuid, p_kind text, p_identifier text)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_raw text := btrim(COALESCE(p_identifier, ''));
  v_phone text := private.phone10(v_raw);
  v_key text := 'reset:' || p_society_id || ':' || p_kind || ':' || upper(v_raw);
  v_name text;
  v_where text;
BEGIN
  IF v_raw = '' OR private.login_blocked(v_key) THEN RETURN; END IF;
  PERFORM private.record_login(v_key, false);
  IF p_kind = 'resident' THEN
    SELECT u.name, 'Flat ' || u.flat_number INTO v_name, v_where
    FROM public.resident_users u JOIN public.flats f ON f.id = u.flat_id
    WHERE f.society_id = p_society_id AND (u.phone = v_phone OR lower(u.email) = lower(v_raw)) LIMIT 1;
  ELSIF p_kind = 'guard' THEN
    SELECT g.name, 'ID: ' || g.guard_id INTO v_name, v_where FROM public.guards g
    WHERE g.society_id = p_society_id
      AND (g.guard_id = upper(v_raw) OR (length(v_phone) = 10 AND private.phone10(g.phone) = v_phone)) LIMIT 1;
  ELSIF p_kind = 'admin' THEN
    SELECT a.name, 'ID: ' || a.admin_id INTO v_name, v_where FROM public.admins a
    WHERE a.society_id = p_society_id AND (a.admin_id = upper(v_raw) OR lower(a.email) = lower(v_raw)) LIMIT 1;
  END IF;
  IF v_name IS NULL THEN RETURN; END IF;
  INSERT INTO public.notifications (title, message, type, target_type, society_id)
  VALUES ('🔑 Password Reset Request',
          format('%s (%s, %s) is requesting a password reset. Please reset their password from the admin panel.',
                 v_name, p_kind, v_where),
          'password_reset_request', 'admin', p_society_id);
END;
$$;

-- A phone or browser keeps its push token when another person logs in on it, so the row must be
-- able to change hands. With a session, the session decides whose token it is.
CREATE FUNCTION public.app_register_push_token(
  p_token text, p_user_type text, p_user_id text, p_flat_number text DEFAULT NULL, p_society_id uuid DEFAULT NULL)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_me jsonb := private.describe_session(auth.uid());
  v_kind text := COALESCE(v_me ->> 'kind', p_user_type);
  v_flat text := CASE WHEN v_me ->> 'kind' IS NULL THEN p_flat_number ELSE v_me ->> 'flat_number' END;
  v_society uuid := CASE WHEN v_me ->> 'kind' IS NULL THEN p_society_id ELSE (v_me ->> 'society_id')::uuid END;
BEGIN
  IF COALESCE(p_token, '') = '' OR (v_me ->> 'kind' IS NULL AND private.tables_locked()) THEN RETURN; END IF;
  INSERT INTO public.fcm_web_tokens AS t (token, user_type, app_user_id, flat_number, society_id)
  VALUES (p_token, v_kind,
          -- Guards are addressed by their guard id, everybody else by row id.
          CASE WHEN v_me ->> 'kind' IS NULL OR v_kind = 'guard' THEN p_user_id ELSE v_me ->> 'subject_id' END,
          v_flat, v_society)
  ON CONFLICT (token) DO UPDATE SET user_type = excluded.user_type, app_user_id = excluded.app_user_id,
    flat_number = excluded.flat_number, society_id = excluded.society_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- For Edge Functions only (service role)
-- ---------------------------------------------------------------------------

CREATE FUNCTION public.app_service_session(p_uid uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT private.describe_session(p_uid) $$;

CREATE FUNCTION public.app_service_key_ok(p_key text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$ SELECT internal_key::text = p_key FROM private.login_settings $$;

-- After the recovery code from the superadmin's e-mail was checked.
CREATE FUNCTION public.app_service_start_superadmin(p_uid uuid, p_id uuid)
RETURNS void LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
  INSERT INTO private.app_sessions (auth_uid, kind, subject_id) VALUES (p_uid, 'superadmin', p_id)
  ON CONFLICT (auth_uid) DO UPDATE SET kind = 'superadmin', subject_id = excluded.subject_id, created_at = now()
$$;

-- Ten wrong recovery codes in 15 minutes block further tries. NULL asks without recording.
CREATE FUNCTION public.app_service_attempt(p_key text, p_ok boolean DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF private.login_blocked(p_key) THEN RETURN false; END IF;
  IF p_ok IS NOT NULL THEN PERFORM private.record_login(p_key, p_ok); END IF;
  RETURN true;
END;
$$;

-- ---------------------------------------------------------------------------
-- Policies
-- ---------------------------------------------------------------------------

-- Replaces every policy of a table. In the rules, {kind} {me} {society} {flat} stand for the
-- caller; each is looked up once per query. NULL means only a superadmin (or open tables).
CREATE FUNCTION private.set_access(p_table regclass, p_read text, p_insert text, p_update text, p_delete text)
RETURNS void LANGUAGE plpgsql SET search_path = ''
AS $$
DECLARE
  v_policy record;
  v_cmd text;
  v_rule text;
BEGIN
  FOR v_policy IN SELECT polname FROM pg_catalog.pg_policy WHERE polrelid = p_table LOOP
    EXECUTE format('DROP POLICY %I ON %s', v_policy.polname, p_table);
  END LOOP;
  EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', p_table);
  FOR v_cmd, v_rule IN VALUES ('SELECT', p_read), ('INSERT', p_insert), ('UPDATE', p_update), ('DELETE', p_delete) LOOP
    v_rule := '(SELECT private.unrestricted())' || COALESCE(' OR (' || v_rule || ')', '');
    v_rule := replace(v_rule, '{kind}', '(SELECT private.my_kind())');
    v_rule := replace(v_rule, '{me}', '(SELECT private.my_id())');
    v_rule := replace(v_rule, '{society}', '(SELECT private.my_society())');
    v_rule := replace(v_rule, '{flat}', '(SELECT private.my_flat())');
    EXECUTE format('CREATE POLICY %I ON %s FOR %s TO public %s', 'app_' || lower(v_cmd), p_table, v_cmd,
      CASE v_cmd WHEN 'INSERT' THEN format('WITH CHECK (%s)', v_rule)
                 WHEN 'UPDATE' THEN format('USING (%s) WITH CHECK (%s)', v_rule, v_rule)
                 ELSE format('USING (%s)', v_rule) END);
  END LOOP;
END;
$$;

DO $policies$
DECLARE
  t text;
  c_society CONSTANT text := 'society_id = {society}';
  c_admin CONSTANT text := '{kind} = ''admin'' AND society_id = {society}';
  c_staff CONSTANT text := '{kind} IN (''admin'', ''guard'') AND society_id = {society}';
  c_my_flat CONSTANT text := 'flat_id = {flat}';
  -- "In a flat / meeting / ... I may see": the subquery applies that table's own read rule.
  c_flats CONSTANT text := 'flat_id IN (SELECT id FROM public.flats)';
  v_parent text;
BEGIN
  -- Society accounts and back office: admins only.
  FOREACH t IN ARRAY ARRAY[
    'bank_reconciliation_matches', 'bank_statement_imports', 'bank_statement_lines',
    'event_food_fund_adjustments', 'expense_groups', 'finance_entries',
    'finance_monthly_bill_dispatch_log', 'finance_opening_balance_anchors',
    'finance_reminder_dispatch_log', 'finance_reminder_settings', 'fixed_assets',
    'head_fund_adjustments', 'reserve_fund_transfers',
    'saved_report_definitions', 'society_maintenance_receipt_counters', 'emergency_alerts',
    'society_roles', 'admins'] LOOP
    PERFORM private.set_access(('public.' || t)::regclass, c_admin, c_admin, c_admin, c_admin);
  END LOOP;

  -- Their detail rows follow the parent.
  FOR t, v_parent IN VALUES
    ('finance_entry_allocations', 'finance_entry_id IN (SELECT id FROM public.finance_entries)'),
    ('finance_entry_counterparties', 'finance_entry_id IN (SELECT id FROM public.finance_entries)'),
    ('expenses', 'group_id IN (SELECT id FROM public.expense_groups)'),
    ('expense_splits', 'expense_id IN (SELECT id FROM public.expenses)'),
    ('guard_attachments', 'guard_id IN (SELECT id FROM public.guards)'),
    ('guard_documents', 'guard_id IN (SELECT id FROM public.guards)') LOOP
    v_parent := '{kind} = ''admin'' AND ' || v_parent;
    PERFORM private.set_access(('public.' || t)::regclass, v_parent, v_parent, v_parent, v_parent);
  END LOOP;

  -- Of these a resident sees the own flat's rows.
  FOR t, v_parent IN VALUES
    ('donation_payments', 'campaign_id IN (SELECT id FROM public.donation_campaigns)'),
    ('event_contributions', 'event_id IN (SELECT id FROM public.events)'),
    ('event_rsvps', 'event_id IN (SELECT id FROM public.events)') LOOP
    v_parent := '{kind} = ''admin'' AND ' || v_parent;
    PERFORM private.set_access(('public.' || t)::regclass, c_my_flat || ' OR (' || v_parent || ')', v_parent, v_parent, v_parent);
  END LOOP;
  PERFORM private.set_access('public.parking_spaces', 'allocated_flat_id = {flat} OR (' || c_admin || ')', c_admin, c_admin, c_admin);

  -- Everybody in the society reads, admins write.
  FOREACH t IN ARRAY ARRAY['committee_duties_charts', 'maintenance_charges', 'polls', 'poll_documents',
    'society_bank_accounts', 'society_dashboard_banners', 'geofence_settings', 'donation_campaigns', 'events'] LOOP
    PERFORM private.set_access(('public.' || t)::regclass, c_society, c_admin, c_admin, c_admin);
  END LOOP;
  PERFORM private.set_access('public.committee_duty_rows', 'chart_id IN (SELECT id FROM public.committee_duties_charts)',
    '{kind} = ''admin'' AND chart_id IN (SELECT id FROM public.committee_duties_charts)',
    '{kind} = ''admin'' AND chart_id IN (SELECT id FROM public.committee_duties_charts)',
    '{kind} = ''admin'' AND chart_id IN (SELECT id FROM public.committee_duties_charts)');
  -- A household keeps its own committee photo up to date.
  PERFORM private.set_access('public.committee_members', c_society, c_admin,
    c_society || ' AND ({kind} = ''admin'' OR flat_id = {flat})', c_admin);

  -- Society, logins and people.
  PERFORM private.set_access('public.societies', 'id = {society}', NULL, '{kind} = ''admin'' AND id = {society}', NULL);
  PERFORM private.set_access('public.super_admins', NULL, NULL, NULL, NULL);
  PERFORM private.set_access('public.guards', c_staff, c_admin, c_admin, c_admin);
  PERFORM private.set_access('public.flats', c_society, c_admin,
    c_society || ' AND ({kind} = ''admin'' OR id = {flat})', c_admin);
  PERFORM private.set_access('public.resident_users',
    c_my_flat || ' OR ({kind} IN (''admin'', ''guard'') AND ' || c_flats || ')',
    c_my_flat || ' OR ({kind} = ''admin'' AND ' || c_flats || ')',
    c_my_flat || ' OR ({kind} = ''admin'' AND ' || c_flats || ')',
    c_my_flat || ' OR ({kind} = ''admin'' AND ' || c_flats || ')');
  PERFORM private.set_access('public.members', c_flats,
    c_my_flat || ' OR ({kind} = ''admin'' AND ' || c_flats || ')',
    c_my_flat || ' OR ({kind} = ''admin'' AND ' || c_flats || ')',
    c_my_flat || ' OR ({kind} = ''admin'' AND ' || c_flats || ')');
  v_parent := '{kind} IN (''admin'', ''resident'') AND member_id IN (SELECT id FROM public.members'
    || ' WHERE {kind} = ''admin'' OR flat_id = {flat})';
  PERFORM private.set_access('public.member_documents', v_parent, v_parent, v_parent, v_parent);
  PERFORM private.set_access('public.biometric_credentials', 'user_type = {kind} AND user_id = {me}',
    'user_type = {kind} AND user_id = {me}', 'user_type = {kind} AND user_id = {me}', 'user_type = {kind} AND user_id = {me}');
  PERFORM private.set_access('public.resident_vehicles',
    c_society || ' OR ' || c_flats,
    c_my_flat || ' OR (' || c_staff || ')', c_my_flat || ' OR (' || c_staff || ')', c_my_flat || ' OR (' || c_staff || ')');

  -- Gate.
  FOREACH t IN ARRAY ARRAY['blacklist', 'guard_daily_duty', 'guard_shifts'] LOOP
    PERFORM private.set_access(('public.' || t)::regclass, c_staff, c_staff, c_staff, c_staff);
  END LOOP;
  -- Residents see who visited their own flat; a visit only names the flat number.
  PERFORM private.set_access('public.visitors', '(' || c_staff || ') OR (' || c_society
    || ' AND flat_number = (SELECT flat_number FROM public.flats WHERE id = {flat}))', c_staff, c_staff, c_staff);
  FOREACH t IN ARRAY ARRAY['guard_duty_incidents', 'guard_duty_staff_attendance', 'guard_duty_system_checks'] LOOP
    v_parent := 'duty_id IN (SELECT id FROM public.guard_daily_duty)';
    PERFORM private.set_access(('public.' || t)::regclass, v_parent, v_parent, v_parent, v_parent);
  END LOOP;
  v_parent := c_my_flat || ' OR ({kind} IN (''admin'', ''guard'') AND ' || c_flats || ')';
  PERFORM private.set_access('public.visitor_passes', v_parent, v_parent, v_parent, v_parent);
  PERFORM private.set_access('public.approval_requests', v_parent,
    '{kind} IN (''admin'', ''guard'') AND ' || c_flats, v_parent, '{kind} = ''admin'' AND ' || c_flats);

  -- Payments: a resident sees the flat's own and can only submit unverified ones.
  v_parent := '{kind} = ''admin'' AND (society_id = {society} OR ' || c_flats || ')';
  PERFORM private.set_access('public.maintenance_payments', c_my_flat || ' OR (' || v_parent || ')',
    '(' || c_my_flat || ' AND payment_status = ''pending'' AND verified_by IS NULL AND verified_at IS NULL)'
      || ' OR (' || v_parent || ')', v_parent, v_parent);

  -- Notices. Same audience rules as src/lib/notificationAudience.ts.
  v_parent := c_society || ' AND ({kind} IN (''admin'', ''guard'') OR target_type = ''all'''
    || ' OR (target_type IN (''flat'', ''user'') AND string_to_array(regexp_replace(target_id, ''\s*,\s*'', '','', ''g''), '','')'
    || ' && (SELECT private.my_notice_ids())::text[]))';
  PERFORM private.set_access('public.notifications', v_parent, c_staff, v_parent, c_admin);
  v_parent := 'notification_id IN (SELECT id FROM public.notifications)';
  PERFORM private.set_access('public.notification_comments', v_parent,
    v_parent || ' AND ({kind} = ''admin'' OR (author_role = ''resident'' AND author_resident_id = {me}))',
    '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent);
  PERFORM private.set_access('public.notification_dismissals', '{kind} = ''resident'' AND resident_id = {me}',
    '{kind} = ''resident'' AND resident_id = {me}', '{kind} = ''resident'' AND resident_id = {me}',
    '{kind} = ''resident'' AND resident_id = {me}');
  PERFORM private.set_access('public.fcm_web_tokens',
    '(user_type = {kind} AND app_user_id = {me}::text) OR (' || c_admin || ')', NULL, NULL,
    '(user_type = {kind} AND app_user_id = {me}::text) OR (' || c_admin || ')');

  -- Meetings and documents: residents see what was published.
  v_parent := c_society || ' AND ({kind} IN (''admin'', ''guard'') OR published)';
  PERFORM private.set_access('public.meetings', v_parent, c_admin, c_admin, c_admin);
  PERFORM private.set_access('public.society_documents', c_society || ' AND ({kind} = ''admin'' OR published)', c_admin, c_admin, c_admin);
  FOREACH t IN ARRAY ARRAY['meeting_agenda_items', 'meeting_attendees', 'meeting_decisions', 'meeting_documents', 'meeting_suggestions'] LOOP
    v_parent := 'meeting_id IN (SELECT id FROM public.meetings)';
    PERFORM private.set_access(('public.' || t)::regclass, v_parent,
      CASE t WHEN 'meeting_agenda_items' THEN v_parent || ' AND ({kind} = ''admin'' OR ({kind} = ''resident'' AND source = ''resident'' AND status = ''proposed''))'
             WHEN 'meeting_suggestions' THEN v_parent || ' AND {kind} IN (''admin'', ''resident'')'
             ELSE '{kind} = ''admin'' AND ' || v_parent END,
      '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent);
  END LOOP;
  v_parent := 'meeting_document_id IN (SELECT id FROM public.meeting_documents)';
  PERFORM private.set_access('public.meeting_document_signatures', v_parent,
    '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent);

  -- Polls and elections: one's own vote, nomination, consent or proxy.
  v_parent := 'poll_id IN (SELECT id FROM public.polls)';
  PERFORM private.set_access('public.poll_options', v_parent,
    v_parent || ' AND ({kind} = ''admin'' OR (flat_id = {flat} AND COALESCE(votes_count, 0) = 0))',
    '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent);
  PERFORM private.set_access('public.poll_votes', v_parent,
    v_parent || ' AND voter_id = {me}::text', '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent);
  -- Ballots are secret: a household sees its own, the admin counts them.
  PERFORM private.set_access('public.poll_election_ballots',
    v_parent || ' AND ({kind} = ''admin'' OR flat_id = {flat})',
    v_parent || ' AND flat_id = {flat} AND voter_id = {me}::text', '{kind} = ''admin'' AND ' || v_parent, '{kind} = ''admin'' AND ' || v_parent);
  PERFORM private.set_access('public.election_audit_events', c_society, c_society, c_admin, c_admin);
  PERFORM private.set_access('public.election_voting_method_consents', c_society,
    c_society || ' AND member_id IN (SELECT id FROM public.members WHERE flat_id = {flat})', c_admin, c_admin);
  PERFORM private.set_access('public.election_proxies', c_society,
    c_society || ' AND ({kind} = ''admin'' OR principal_member_id IN (SELECT id FROM public.members WHERE flat_id = {flat}))', c_admin, c_admin);

  -- Support, logs, texts.
  v_parent := 'society_id = {society} AND ({kind} = ''admin'' OR ({kind} = ''resident'' AND submitter_resident_id = {me}::text))';
  PERFORM private.set_access('public.support_tickets', v_parent, v_parent, NULL, NULL);
  PERFORM private.set_access('public.audit_logs', c_admin,
    c_society || ' OR event_type IN (''login_failed'', ''logout'')', NULL, NULL);
  PERFORM private.set_access('public.society_content_translations', 'true', c_admin, c_admin, c_admin);
  PERFORM private.set_access('public.platform_branding', 'true', NULL, NULL, NULL);
  -- No longer used by the apps.
  PERFORM private.set_access('public.password_reset_tokens', NULL, NULL, NULL, NULL);
  PERFORM private.set_access('public.otp_codes', NULL, NULL, NULL, NULL);
  PERFORM private.set_access('public.superadmin_recovery_challenges', NULL, NULL, NULL, NULL);
END;
$policies$;

-- ---------------------------------------------------------------------------
-- Columns a resident may change in rows they are allowed to update
-- ---------------------------------------------------------------------------

CREATE FUNCTION private.limit_resident_columns()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_changed text;
BEGIN
  IF private.tables_locked() AND private.my_kind() IN ('resident', 'guard') THEN
    SELECT string_agg(n.key, ', ') INTO v_changed
    FROM jsonb_each(to_jsonb(NEW)) n
    WHERE n.value IS DISTINCT FROM to_jsonb(OLD) -> n.key AND n.key <> 'updated_at'
      AND (n.key = ANY (TG_ARGV)) = (TG_ARGV[0] = 'except');
    IF v_changed IS NOT NULL THEN
      RAISE EXCEPTION 'Only an admin can change: %', v_changed USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER limit_resident_columns BEFORE UPDATE ON public.flats FOR EACH ROW
  EXECUTE FUNCTION private.limit_resident_columns('owner_name', 'is_occupied');
CREATE TRIGGER limit_resident_columns BEFORE UPDATE ON public.committee_members FOR EACH ROW
  EXECUTE FUNCTION private.limit_resident_columns('photo');
CREATE TRIGGER limit_resident_columns BEFORE UPDATE ON public.notifications FOR EACH ROW
  EXECUTE FUNCTION private.limit_resident_columns('is_read', 'read_at');
CREATE TRIGGER limit_resident_columns BEFORE UPDATE ON public.approval_requests FOR EACH ROW
  EXECUTE FUNCTION private.limit_resident_columns('status', 'responded_at');
CREATE TRIGGER limit_resident_columns BEFORE UPDATE ON public.members FOR EACH ROW
  EXECUTE FUNCTION private.limit_resident_columns('except', 'flat_id', 'election_disqualified_until');

-- Residents could write any number into votes_count. When locked, the votes themselves count.
CREATE FUNCTION private.count_poll_vote()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF private.tables_locked() THEN
    UPDATE public.poll_options SET votes_count =
      (SELECT count(*) FROM public.poll_votes WHERE option_id = NEW.option_id)
    WHERE id = NEW.option_id;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER count_poll_vote AFTER INSERT ON public.poll_votes FOR EACH ROW
  EXECUTE FUNCTION private.count_poll_vote();

-- ---------------------------------------------------------------------------
-- Files. The four public buckets stay readable by whoever has a file's exact address; listing,
-- uploading, replacing and deleting now need a login.
-- ---------------------------------------------------------------------------

DO $storage$
DECLARE
  v_policy record;
  v_cmd text;
  v_rule text;
  c_mine CONSTANT text := 'owner_id = (SELECT auth.uid())::text';
  c_admin_files CONSTANT text :=
    '(SELECT private.my_kind()) = ''admin'' AND position((SELECT private.my_society())::text IN name) > 0';
BEGIN
  FOR v_policy IN SELECT polname FROM pg_policy WHERE polrelid = 'storage.objects'::regclass
    AND concat(pg_get_expr(polqual, polrelid), pg_get_expr(polwithcheck, polrelid))
      ~ '(guard-documents|notification-media|society-photos|platform-assets|society-documents)' LOOP
    EXECUTE format('DROP POLICY %I ON storage.objects', v_policy.polname);
  END LOOP;
  FOR v_cmd, v_rule IN VALUES
    ('SELECT', c_mine || ' OR (' || c_admin_files || ')'
      || ' OR (bucket_id = ''society-documents'' AND (name IN (SELECT storage_path FROM public.society_documents)'
      || ' OR name IN (SELECT letterhead_storage_path FROM public.societies)))'),
    ('INSERT', '(bucket_id = ''notification-media'' AND (SELECT private.my_kind()) IS NOT NULL)'
      || ' OR (bucket_id = ''guard-documents'' AND (SELECT private.my_kind()) = ''admin'')'
      || ' OR (bucket_id = ''society-documents'' AND ' || c_admin_files || ')'),
    ('UPDATE', c_mine || ' OR (' || c_admin_files || ')'),
    ('DELETE', '(SELECT private.my_kind()) = ''admin'' AND (' || c_mine || ' OR (' || c_admin_files || '))') LOOP
    v_rule := 'bucket_id IN (''guard-documents'', ''notification-media'', ''society-photos'', ''platform-assets'', ''society-documents'')'
      || ' AND ((SELECT private.unrestricted()) OR ' || v_rule || ')';
    EXECUTE format('CREATE POLICY %I ON storage.objects FOR %s TO public %s', 'app_files_' || lower(v_cmd), v_cmd,
      CASE v_cmd WHEN 'INSERT' THEN format('WITH CHECK (%s)', v_rule) ELSE format('USING (%s)', v_rule) END);
  END LOOP;
END;
$storage$;

-- ---------------------------------------------------------------------------
-- Calls from the database to Edge Functions carry the internal key
-- ---------------------------------------------------------------------------

DO $calls$
DECLARE v_def text;
BEGIN
  SELECT pg_get_functiondef('public.notify_visitor_approval_push()'::regprocedure) INTO v_def;
  EXECUTE replace(v_def, $old$'{"Content-Type": "application/json"}'::jsonb$old$,
    $new$jsonb_build_object('Content-Type', 'application/json', 'x-internal-key', (SELECT internal_key FROM private.login_settings))$new$);
END;
$calls$;

-- The monthly bill job too, where pg_cron runs it.
DO $cron$
BEGIN
  IF to_regclass('cron.job') IS NULL THEN RETURN; END IF;
  PERFORM cron.alter_job(jobid, command := replace(command, $old$'{"Content-Type": "application/json"}'::jsonb$old$,
    $new$jsonb_build_object('Content-Type', 'application/json', 'x-internal-key', (SELECT internal_key FROM private.login_settings))$new$))
  FROM cron.job WHERE jobname = 'issue-monthly-maintenance-1st';
END;
$cron$;

-- ---------------------------------------------------------------------------
-- Closing and reopening
-- ---------------------------------------------------------------------------

-- Refuses to close while a table would stay open anyway: no row security, or a policy that did
-- not come from this file (for example one made in the dashboard).
CREATE FUNCTION private.lock_tables()
RETURNS text LANGUAGE plpgsql SET search_path = ''
AS $$
DECLARE v_open text;
BEGIN
  SELECT string_agg(DISTINCT c.relname, ', ') INTO v_open
  FROM pg_catalog.pg_class c LEFT JOIN pg_catalog.pg_policy p ON p.polrelid = c.oid AND p.polpermissive
  WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p')
    AND (NOT c.relrowsecurity
      OR (p.oid IS NOT NULL AND p.polname NOT LIKE 'app\_%'
          AND COALESCE(pg_catalog.pg_get_expr(p.polqual, p.polrelid), 'false') <> 'false')
      OR (p.oid IS NOT NULL AND p.polname NOT LIKE 'app\_%'
          AND COALESCE(pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid), 'false') <> 'false'));
  IF v_open IS NOT NULL THEN RAISE EXCEPTION 'These tables have no closed rules yet: %', v_open; END IF;
  UPDATE private.login_settings SET tables_locked = true;
  RETURN 'closed';
END;
$$;

CREATE FUNCTION private.unlock_tables()
RETURNS text LANGUAGE sql SET search_path = ''
AS $$ UPDATE private.login_settings SET tables_locked = false RETURNING 'open' $$;

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------

REVOKE ALL ON ALL TABLES IN SCHEMA private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon, authenticated;
-- Policies run as the caller, so these must be callable. They only describe the caller. The
-- schema stays out of the API.
GRANT USAGE ON SCHEMA private TO anon, authenticated;
GRANT EXECUTE ON FUNCTION private.unrestricted(), private.my_kind(), private.my_id(), private.my_society(),
  private.my_flat(), private.my_notice_ids() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.app_record_verified_phone(uuid, text), public.app_service_session(uuid),
  public.app_service_key_ok(text), public.app_service_start_superadmin(uuid, uuid),
  public.app_service_attempt(text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.app_record_verified_phone(uuid, text), public.app_service_session(uuid),
  public.app_service_key_ok(text), public.app_service_start_superadmin(uuid, uuid),
  public.app_service_attempt(text, boolean) TO service_role;
