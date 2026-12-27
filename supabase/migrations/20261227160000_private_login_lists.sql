-- Login without public lists, for one app that serves many societies.
--
-- Before, anyone could list every society and all its flat numbers without logging in. Now:
--   * societies are found by typing part of the name, or the society's login code;
--   * after an OTP, a phone sees only the flats it is registered on, in any society;
--   * with a password, the flat number is typed, and a wrong one gets the same answer as a wrong
--     password.
-- It also lets one phone have a login on more than one flat, for people who own several.
-- See docs/architecture/TABLE-ACCESS.md.

DROP FUNCTION public.app_login_societies();
DROP FUNCTION public.app_login_flats(uuid);

-- ---------------------------------------------------------------------------
-- Finding a society
-- ---------------------------------------------------------------------------

-- Admins give this code to residents and guards. 0-9 and A-F, so no letter looks like a digit.
ALTER TABLE public.societies
  ADD COLUMN login_code text NOT NULL UNIQUE DEFAULT upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));

-- At most five matches, so the full list cannot be read in one go. A name needs three letters.
CREATE FUNCTION public.app_find_society(p_query text)
RETURNS TABLE (id uuid, name text, city text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH q AS (SELECT lower(btrim(COALESCE(p_query, ''))) AS v)
  SELECT s.id, s.name, s.city FROM public.societies s, q
  WHERE s.is_active AND (lower(s.login_code) = q.v OR (length(q.v) >= 3 AND strpos(lower(s.name), q.v) > 0))
  ORDER BY lower(s.login_code) = q.v DESC, strpos(lower(s.name), q.v), s.name
  LIMIT 5
$$;

-- ---------------------------------------------------------------------------
-- Sessions: say which society it is, and refuse a society that is switched off. Until now only
-- the list on the login screen left those out.
-- ---------------------------------------------------------------------------

ALTER FUNCTION private.start_session(text, uuid, boolean) RENAME TO start_active_session;

CREATE FUNCTION private.start_session(p_kind text, p_id uuid, p_code_checked boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_society public.societies;
  v_reply jsonb;
BEGIN
  SELECT * INTO v_society FROM public.societies WHERE id = private.subject_society(p_kind, p_id);
  IF v_society.is_active IS FALSE THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  v_reply := private.start_active_session(p_kind, p_id, p_code_checked);
  IF v_society.id IS NOT NULL AND v_reply ? 'row' THEN
    v_reply := jsonb_set(v_reply, '{row,society_name}', to_jsonb(v_society.name));
  END IF;
  RETURN v_reply;
END;
$$;

-- ---------------------------------------------------------------------------
-- One phone, several flats
-- ---------------------------------------------------------------------------

ALTER TABLE public.resident_users DROP CONSTRAINT IF EXISTS resident_users_phone_key;
ALTER TABLE public.resident_users ADD CONSTRAINT resident_users_phone_flat_key UNIQUE (phone, flat_id);

-- Where a phone may log in after an OTP: a flat with a login, a household member or an owner
-- with this number.
CREATE FUNCTION private.flats_of_phone(p_phone text)
RETURNS SETOF uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT f.id FROM public.flats f JOIN public.societies s ON s.id = f.society_id
  WHERE length(p_phone) = 10 AND s.is_active AND f.id IN (
    SELECT u.flat_id FROM public.resident_users u WHERE private.phone10(u.phone) = p_phone
    UNION SELECT m.flat_id FROM public.members m
      WHERE private.phone10(m.phone) = p_phone AND (m.is_primary OR private.may_log_in(m.relation))
    UNION SELECT o.id FROM public.flats o WHERE private.phone10(o.owner_phone) = p_phone)
$$;

-- The phone this device proved with an OTP in the last 15 minutes, or null.
CREATE FUNCTION private.my_verified_phone()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT phone FROM private.verified_phones
  WHERE auth_uid = auth.uid() AND verified_at > now() - interval '15 minutes' AND length(phone) = 10
$$;

-- After `verify-phone-login`: the flats to choose from. Without any, the person has to ask the admin.
CREATE FUNCTION public.app_my_flats()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_phone text := private.my_verified_phone();
  v_flats jsonb;
BEGIN
  IF v_phone IS NULL THEN RETURN jsonb_build_object('status', 'not_verified'); END IF;
  SELECT jsonb_agg(jsonb_build_object('flat_id', f.id, 'flat_number', f.flat_number,
                                      'society_id', s.id, 'society_name', s.name) ORDER BY s.name, f.flat_number)
  INTO v_flats
  FROM public.flats f JOIN public.societies s ON s.id = f.society_id
  WHERE f.id IN (SELECT private.flats_of_phone(v_phone));
  IF v_flats IS NOT NULL THEN RETURN jsonb_build_object('status', 'ok', 'flats', v_flats); END IF;
  RETURN jsonb_build_object('status', CASE
    WHEN EXISTS (SELECT 1 FROM public.members WHERE private.phone10(phone) = v_phone) THEN 'staff_no_app'
    ELSE 'ask_admin' END);
END;
$$;

-- A guard names the society; a resident only the flat, which must be one of `app_my_flats`.
CREATE OR REPLACE FUNCTION public.app_login_phone(p_kind text, p_society_id uuid DEFAULT NULL, p_flat_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_phone text := private.my_verified_phone();
  v_id uuid;
  v_mode text;
BEGIN
  IF v_phone IS NULL THEN RETURN jsonb_build_object('status', 'not_verified'); END IF;

  IF p_kind = 'guard' THEN
    SELECT id, auth_mode INTO v_id, v_mode FROM public.guards
    WHERE society_id = p_society_id AND private.phone10(phone) = v_phone
    ORDER BY (auth_mode = 'otp') DESC NULLS LAST LIMIT 1;
    IF v_id IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
    IF v_mode IS DISTINCT FROM 'otp' THEN RETURN jsonb_build_object('status', 'password_mode'); END IF;
    RETURN private.start_session('guard', v_id);
  END IF;

  IF p_kind IS DISTINCT FROM 'resident' THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  IF p_flat_id IS NULL OR p_flat_id NOT IN (SELECT private.flats_of_phone(v_phone)) THEN
    RETURN jsonb_build_object('status', 'ask_admin');
  END IF;
  SELECT id INTO v_id FROM public.resident_users
  WHERE flat_id = p_flat_id AND private.phone10(phone) = v_phone LIMIT 1;
  IF v_id IS NOT NULL THEN RETURN private.start_session('resident', v_id); END IF;
  RETURN private.begin_join(p_flat_id, v_phone, 'otp');
END;
$$;

-- Same as before, without `otp_self_join`: letting any phone join any flat needs the flat list.
CREATE OR REPLACE FUNCTION private.begin_join(p_flat_id uuid, p_phone text, p_method text)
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

  IF p_method = 'otp'
     AND NOT EXISTS (SELECT 1 FROM public.flats WHERE id = p_flat_id AND private.phone10(owner_phone) = p_phone) THEN
    RETURN jsonb_build_object('status', 'ask_admin');
  END IF;
  IF auth.uid() IS NULL THEN RETURN jsonb_build_object('status', 'error', 'message', 'no_device_session'); END IF;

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
ALTER TABLE private.login_settings DROP COLUMN otp_self_join;

-- ---------------------------------------------------------------------------
-- Password login with a typed flat number
-- ---------------------------------------------------------------------------

-- "a 101", "A-101" and "A101" mean the same flat, unless the society has several that differ
-- only in this; then it must be typed exactly.
CREATE FUNCTION private.find_flat(p_society_id uuid, p_flat_number text)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH f AS (
    SELECT id, lower(btrim(flat_number)) = lower(btrim(p_flat_number)) AS exact
    FROM public.flats
    WHERE society_id = p_society_id AND regexp_replace(p_flat_number, '[^[:alnum:]]', '', 'g') <> ''
      AND lower(regexp_replace(flat_number, '[^[:alnum:]]', '', 'g')) = lower(regexp_replace(p_flat_number, '[^[:alnum:]]', '', 'g')))
  SELECT CASE WHEN count(*) FILTER (WHERE exact) = 1 THEN (array_agg(id) FILTER (WHERE exact))[1]
              WHEN count(*) = 1 THEN (array_agg(id))[1] END
  FROM f
$$;

DROP FUNCTION public.app_login_resident(uuid, uuid, text, text);

-- Extra answers, all of which need a right password:
--   other_flat            the phone and password belong to another flat of the society
--   new_household_member  right flat password, phone without a login on this flat; `step` says
--                         what the app must ask before calling app_join_flat
CREATE FUNCTION public.app_login_resident(p_society_id uuid, p_flat_number text, p_phone text, p_password text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_flat uuid := private.find_flat(p_society_id, p_flat_number);
  v_phone_key text := 'resident:' || p_society_id || ':' || p_phone;
  v_flat_key text := 'resident:' || p_society_id || ':flat:' || lower(regexp_replace(COALESCE(p_flat_number, ''), '[^[:alnum:]]', '', 'g'));
  r jsonb;
  v_other boolean;
BEGIN
  IF v_flat IS NOT NULL THEN
    r := private.check_resident(p_society_id, v_flat, p_phone, p_password);
  ELSIF private.login_blocked(v_flat_key) THEN
    -- An unknown flat is refused and locked like a known one, so nobody can tell which exist.
    r := jsonb_build_object('status', 'locked');
  ELSE
    PERFORM extensions.crypt(COALESCE(p_password, ''), extensions.gen_salt('bf', 10));
    PERFORM private.record_login(v_flat_key, false);
    r := jsonb_build_object('status', 'invalid');
  END IF;

  CASE r ->> 'status'
    WHEN 'ok' THEN RETURN private.start_session('resident', (r #>> '{row,id}')::uuid);
    WHEN 'new_household_member' THEN RETURN private.begin_join(v_flat, p_phone, 'password');
    WHEN 'invalid' THEN
      IF NOT private.login_blocked(v_phone_key) THEN
        SELECT EXISTS (
          SELECT 1 FROM public.resident_users u JOIN public.flats f ON f.id = u.flat_id
          WHERE f.society_id = p_society_id AND f.id IS DISTINCT FROM v_flat AND u.phone = p_phone
            AND private.password_matches('resident', u.id, p_password)) INTO v_other;
        PERFORM private.record_login(v_phone_key, v_other);
        IF v_other THEN RETURN jsonb_build_object('status', 'other_flat'); END IF;
      END IF;
      RETURN r;
    ELSE RETURN r;
  END CASE;
END;
$$;

REVOKE ALL ON FUNCTION private.start_session(text, uuid, boolean), private.flats_of_phone(text),
  private.my_verified_phone(), private.find_flat(uuid, text) FROM PUBLIC, anon, authenticated;
