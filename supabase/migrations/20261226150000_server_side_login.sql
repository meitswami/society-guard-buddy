-- Server-side password checks and hashed credentials (phase 1 of the access hardening).
--
-- Until now every client read `admins`, `guards`, `resident_users` and `super_admins` with the
-- public API key and compared plain-text passwords itself. This migration:
--   * keeps bcrypt hashes and the superadmin TOTP secret in the `private` schema, which the
--     API does not expose;
--   * fills them from the existing rows, and from every later write through triggers, so the
--     clients' existing inserts/updates keep working;
--   * adds the `app_*` functions that clients call to log in and change passwords.
--
-- It is additive: old clients keep working, because the plain-text columns stay until
--   SELECT private.retire_plaintext_credentials();
-- is run, once the updated web and mobile clients are live. See docs/architecture/LOGIN-SECURITY.md.

CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Storage
-- ---------------------------------------------------------------------------

CREATE TABLE private.login_secrets (
  kind text NOT NULL CHECK (kind IN ('admin', 'guard', 'resident', 'superadmin')),
  subject_id uuid NOT NULL,
  password_hash text,
  totp_secret text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (kind, subject_id)
);

CREATE TABLE private.login_failures (
  key text PRIMARY KEY,
  failures int NOT NULL,
  window_start timestamptz NOT NULL
);

CREATE TABLE private.login_settings (
  only_row boolean PRIMARY KEY DEFAULT true CHECK (only_row),
  plaintext_retired boolean NOT NULL DEFAULT false
);
INSERT INTO private.login_settings DEFAULT VALUES;

ALTER TABLE private.login_secrets ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.login_failures ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.login_settings ENABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION private.password_matches(p_kind text, p_id uuid, p_password text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  -- 'OTP_AUTH' is the placeholder stored for guards who log in by OTP: never a password.
  SELECT COALESCE(btrim(p_password), '') NOT IN ('', 'OTP_AUTH') AND EXISTS (
    SELECT 1 FROM private.login_secrets s
    WHERE s.kind = p_kind AND s.subject_id = p_id
      AND s.password_hash IN (
        extensions.crypt(p_password, s.password_hash),
        extensions.crypt(btrim(p_password), s.password_hash)
      )
  );
$$;

-- At most 10 failures per account in 15 minutes.
CREATE FUNCTION private.login_blocked(p_key text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM private.login_failures f
    WHERE f.key = p_key AND f.failures >= 10 AND f.window_start > now() - interval '15 minutes'
  );
$$;

CREATE FUNCTION private.record_login(p_key text, p_ok boolean)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF p_ok THEN
    DELETE FROM private.login_failures WHERE key = p_key;
    RETURN;
  END IF;
  INSERT INTO private.login_failures AS f (key, failures, window_start)
  VALUES (p_key, 1, now())
  ON CONFLICT (key) DO UPDATE SET
    failures = CASE WHEN f.window_start > now() - interval '15 minutes' THEN f.failures + 1 ELSE 1 END,
    window_start = CASE WHEN f.window_start > now() - interval '15 minutes' THEN f.window_start ELSE now() END;
END;
$$;

-- RFC 6238 code (SHA-1, 6 digits, 30 s) for a base32 secret, as authenticator apps compute it.
CREATE FUNCTION private.totp_code(p_secret text, p_step bigint)
RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = ''
AS $$
DECLARE
  clean text := regexp_replace(upper(p_secret), '[^A-Z2-7]', '', 'g');
  key bytea := ''::bytea;
  buf int := 0;
  bits int := 0;
  mac bytea;
  pos int;
  num bigint;
BEGIN
  FOR i IN 1..length(clean) LOOP
    buf := (buf << 5) | (strpos('ABCDEFGHIJKLMNOPQRSTUVWXYZ234567', substr(clean, i, 1)) - 1);
    bits := bits + 5;
    IF bits >= 8 THEN
      bits := bits - 8;
      key := key || decode(lpad(to_hex((buf >> bits) & 255), 2, '0'), 'hex');
      buf := buf & ((1 << bits) - 1);
    END IF;
  END LOOP;
  mac := extensions.hmac(decode(lpad(to_hex(p_step), 16, '0'), 'hex'), key, 'sha1');
  pos := get_byte(mac, 19) & 15;
  num := ((get_byte(mac, pos) & 127)::bigint << 24)
       | (get_byte(mac, pos + 1) << 16) | (get_byte(mac, pos + 2) << 8) | get_byte(mac, pos + 3);
  RETURN lpad((num % 1000000)::text, 6, '0');
END;
$$;

-- ---------------------------------------------------------------------------
-- Keep login_secrets in step with writes to the four login tables
-- ---------------------------------------------------------------------------

CREATE FUNCTION private.capture_password()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_kind text := TG_ARGV[0];
  v_hash text;
BEGIN
  IF COALESCE(NEW.password, '') <> '' THEN
    v_hash := extensions.crypt(
      CASE WHEN v_kind = 'superadmin' THEN btrim(NEW.password) ELSE NEW.password END,
      extensions.gen_salt('bf', 10));
  ELSIF TG_OP = 'INSERT' AND v_kind = 'resident' THEN
    -- Household logins share the flat's password; clients can no longer read it to copy it.
    SELECT s.password_hash INTO v_hash
    FROM public.resident_users r
    JOIN private.login_secrets s ON s.kind = 'resident' AND s.subject_id = r.id
    WHERE r.flat_id = (to_jsonb(NEW) ->> 'flat_id')::uuid AND s.password_hash IS NOT NULL
    ORDER BY r.created_at LIMIT 1;
  END IF;

  IF v_hash IS NOT NULL THEN
    INSERT INTO private.login_secrets AS s (kind, subject_id, password_hash)
    VALUES (v_kind, NEW.id, v_hash)
    ON CONFLICT (kind, subject_id) DO UPDATE SET password_hash = excluded.password_hash, updated_at = now();
  END IF;

  IF (SELECT plaintext_retired FROM private.login_settings) THEN
    NEW.password := '';
  END IF;
  RETURN NEW;
END;
$$;

-- 'configured' in super_admins.totp_secret means "set, kept in private.login_secrets".
CREATE FUNCTION private.capture_totp_secret()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF COALESCE(NEW.totp_secret, '') = '' THEN
    UPDATE private.login_secrets SET totp_secret = NULL, updated_at = now()
    WHERE kind = 'superadmin' AND subject_id = NEW.id;
  ELSIF NEW.totp_secret <> 'configured' THEN
    INSERT INTO private.login_secrets AS s (kind, subject_id, totp_secret)
    VALUES ('superadmin', NEW.id, NEW.totp_secret)
    ON CONFLICT (kind, subject_id) DO UPDATE SET totp_secret = excluded.totp_secret, updated_at = now();
    IF (SELECT plaintext_retired FROM private.login_settings) THEN
      NEW.totp_secret := 'configured';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION private.drop_login_secret()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  DELETE FROM private.login_secrets WHERE kind = TG_ARGV[0] AND subject_id = OLD.id;
  RETURN OLD;
END;
$$;

CREATE TRIGGER capture_password BEFORE INSERT OR UPDATE OF password ON public.admins
  FOR EACH ROW EXECUTE FUNCTION private.capture_password('admin');
CREATE TRIGGER capture_password BEFORE INSERT OR UPDATE OF password ON public.guards
  FOR EACH ROW EXECUTE FUNCTION private.capture_password('guard');
CREATE TRIGGER capture_password BEFORE INSERT OR UPDATE OF password ON public.resident_users
  FOR EACH ROW EXECUTE FUNCTION private.capture_password('resident');
CREATE TRIGGER capture_password BEFORE INSERT OR UPDATE OF password ON public.super_admins
  FOR EACH ROW EXECUTE FUNCTION private.capture_password('superadmin');
CREATE TRIGGER capture_totp_secret BEFORE INSERT OR UPDATE OF totp_secret ON public.super_admins
  FOR EACH ROW EXECUTE FUNCTION private.capture_totp_secret();

CREATE TRIGGER drop_login_secret AFTER DELETE ON public.admins
  FOR EACH ROW EXECUTE FUNCTION private.drop_login_secret('admin');
CREATE TRIGGER drop_login_secret AFTER DELETE ON public.guards
  FOR EACH ROW EXECUTE FUNCTION private.drop_login_secret('guard');
CREATE TRIGGER drop_login_secret AFTER DELETE ON public.resident_users
  FOR EACH ROW EXECUTE FUNCTION private.drop_login_secret('resident');
CREATE TRIGGER drop_login_secret AFTER DELETE ON public.super_admins
  FOR EACH ROW EXECUTE FUNCTION private.drop_login_secret('superadmin');

-- A paid signup carries the new admin's password until the society is created; not longer.
CREATE FUNCTION private.drop_signup_password()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  NEW.admin_password := NULL;
  RETURN NEW;
END;
$$;
CREATE TRIGGER drop_signup_password BEFORE INSERT OR UPDATE ON public.society_signups
  FOR EACH ROW WHEN (NEW.status = 'provisioned' AND NEW.admin_password IS NOT NULL)
  EXECUTE FUNCTION private.drop_signup_password();

-- Existing rows: a no-op write sends each one through the triggers.
UPDATE public.admins SET password = password;
UPDATE public.guards SET password = password;
UPDATE public.resident_users SET password = password;
UPDATE public.super_admins SET password = password, totp_secret = totp_secret;

-- ---------------------------------------------------------------------------
-- Functions the clients call. Each login returns {"status": ..., "row": ...}:
--   ok | invalid | locked, plus `new_household_member` for residents.
-- ---------------------------------------------------------------------------

CREATE FUNCTION public.app_login_admin(p_society_id uuid, p_admin_id text, p_password text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_key text := 'admin:' || p_society_id || ':' || upper(btrim(p_admin_id));
  v_row jsonb;
BEGIN
  IF private.login_blocked(v_key) THEN RETURN jsonb_build_object('status', 'locked'); END IF;

  SELECT to_jsonb(a) - 'password' || jsonb_build_object('society_roles',
           CASE WHEN r.id IS NULL THEN NULL ELSE jsonb_build_object(
             'permissions', r.permissions, 'slug', r.slug, 'role_name', r.role_name) END)
  INTO v_row
  FROM public.admins a
  LEFT JOIN public.society_roles r ON r.id = a.role_id
  WHERE a.society_id = p_society_id AND a.admin_id = upper(btrim(p_admin_id))
    AND private.password_matches('admin', a.id, p_password)
  LIMIT 1;

  PERFORM private.record_login(v_key, v_row IS NOT NULL);
  IF v_row IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  RETURN jsonb_build_object('status', 'ok', 'row', v_row);
END;
$$;

CREATE FUNCTION public.app_login_guard(p_society_id uuid, p_guard_id text, p_password text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_key text := 'guard:' || p_society_id || ':' || upper(btrim(p_guard_id));
  v_row jsonb;
BEGIN
  IF private.login_blocked(v_key) THEN RETURN jsonb_build_object('status', 'locked'); END IF;

  SELECT to_jsonb(g) - 'password' INTO v_row
  FROM public.guards g
  WHERE g.society_id = p_society_id AND g.guard_id = upper(btrim(p_guard_id))
    AND private.password_matches('guard', g.id, p_password)
  LIMIT 1;

  PERFORM private.record_login(v_key, v_row IS NOT NULL);
  IF v_row IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  RETURN jsonb_build_object('status', 'ok', 'row', v_row);
END;
$$;

-- With p_flat_id: log in on that flat. When the phone has no login there but the flat's shared
-- password is right, the status is `new_household_member` and the client runs onboarding.
-- Without p_flat_id: the phone's flat is looked up in the society.
CREATE FUNCTION public.app_login_resident(p_society_id uuid, p_flat_id uuid, p_phone text, p_password text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_key text := 'resident:' || COALESCE(p_flat_id::text, p_society_id || ':' || p_phone);
  v_rows jsonb;
  v_known boolean;
BEGIN
  IF private.login_blocked(v_key) THEN RETURN jsonb_build_object('status', 'locked'); END IF;

  SELECT count(*) > 0,
         jsonb_agg(to_jsonb(u) - 'password') FILTER (WHERE private.password_matches('resident', u.id, p_password))
  INTO v_known, v_rows
  FROM public.resident_users u
  JOIN public.flats f ON f.id = u.flat_id
  WHERE f.society_id = p_society_id AND (p_flat_id IS NULL OR f.id = p_flat_id) AND u.phone = p_phone;

  -- The same phone and password on several flats is ambiguous, so it is refused as before.
  IF jsonb_array_length(v_rows) = 1 THEN
    PERFORM private.record_login(v_key, true);
    RETURN jsonb_build_object('status', 'ok', 'row', v_rows -> 0);
  END IF;

  IF NOT v_known AND p_flat_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.resident_users u
    JOIN public.flats f ON f.id = u.flat_id
    WHERE f.society_id = p_society_id AND f.id = p_flat_id
      AND private.password_matches('resident', u.id, p_password)
  ) THEN
    PERFORM private.record_login(v_key, true);
    RETURN jsonb_build_object('status', 'new_household_member');
  END IF;

  PERFORM private.record_login(v_key, false);
  RETURN jsonb_build_object('status', 'invalid');
END;
$$;

CREATE FUNCTION public.app_login_superadmin(p_username text, p_password text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_key text := 'superadmin:' || upper(btrim(p_username));
  v_row jsonb;
BEGIN
  IF private.login_blocked(v_key) THEN RETURN jsonb_build_object('status', 'locked'); END IF;

  SELECT to_jsonb(s) - 'password'
         || jsonb_build_object('totp_secret', CASE WHEN COALESCE(s.totp_secret, '') <> '' THEN 'configured' END)
  INTO v_row
  FROM public.super_admins s
  WHERE s.username = upper(btrim(p_username)) AND private.password_matches('superadmin', s.id, p_password)
  LIMIT 1;

  PERFORM private.record_login(v_key, v_row IS NOT NULL);
  IF v_row IS NULL THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  RETURN jsonb_build_object('status', 'ok', 'row', v_row);
END;
$$;

-- Accepts the current code and the ones 30 seconds either side, like the old client check.
CREATE FUNCTION public.app_verify_superadmin_totp(p_id uuid, p_code text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_key text := 'totp:' || p_id;
  v_code text := regexp_replace(COALESCE(p_code, ''), '\s', '', 'g');
  v_secret text;
  v_step bigint := floor(extract(epoch FROM clock_timestamp()) / 30);
  v_ok boolean;
BEGIN
  IF private.login_blocked(v_key) THEN RETURN jsonb_build_object('status', 'locked'); END IF;
  SELECT s.totp_secret INTO v_secret FROM private.login_secrets s
  WHERE s.kind = 'superadmin' AND s.subject_id = p_id;

  v_ok := v_secret IS NOT NULL AND v_code ~ '^\d{6}$' AND v_code IN (
    private.totp_code(v_secret, v_step - 1), private.totp_code(v_secret, v_step), private.totp_code(v_secret, v_step + 1));
  PERFORM private.record_login(v_key, v_ok);
  RETURN jsonb_build_object('status', CASE WHEN v_ok THEN 'ok' ELSE 'invalid' END);
END;
$$;

CREATE FUNCTION public.app_verify_password(p_kind text, p_id uuid, p_password text)
RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_key text := 'verify:' || p_kind || ':' || p_id;
  v_ok boolean;
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('admin', 'resident') OR private.login_blocked(v_key) THEN RETURN false; END IF;
  v_ok := private.password_matches(p_kind, p_id, p_password);
  PERFORM private.record_login(v_key, v_ok);
  RETURN v_ok;
END;
$$;

-- Checks the current password and stores the new one. A resident's applies to the whole flat.
CREATE FUNCTION public.app_change_password(p_kind text, p_id uuid, p_current text, p_new text)
RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF length(COALESCE(p_new, '')) < 4 OR NOT public.app_verify_password(p_kind, p_id, p_current) THEN
    RETURN false;
  END IF;
  IF p_kind = 'admin' THEN
    UPDATE public.admins SET password = p_new WHERE id = p_id;
  ELSE
    UPDATE public.resident_users SET password = p_new, must_change_password = false
    WHERE flat_id = (SELECT flat_id FROM public.resident_users WHERE id = p_id);
  END IF;
  RETURN true;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA private FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION
  public.app_login_admin(uuid, text, text),
  public.app_login_guard(uuid, text, text),
  public.app_login_resident(uuid, uuid, text, text),
  public.app_login_superadmin(text, text),
  public.app_verify_superadmin_totp(uuid, text),
  public.app_verify_password(text, uuid, text),
  public.app_change_password(text, uuid, text, text)
TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Second step, run by hand once the updated clients are live. It cannot be undone: plain-text
-- passwords are erased, and clients that still compare them can no longer log in.
-- ---------------------------------------------------------------------------

CREATE FUNCTION private.retire_plaintext_credentials()
RETURNS void
LANGUAGE plpgsql SET search_path = ''
AS $$
DECLARE
  v_missing int;
BEGIN
  SELECT count(*) INTO v_missing FROM (
    SELECT 'admin' AS kind, id FROM public.admins WHERE password <> ''
    UNION ALL SELECT 'guard', id FROM public.guards WHERE password <> ''
    UNION ALL SELECT 'resident', id FROM public.resident_users WHERE password <> ''
    UNION ALL SELECT 'superadmin', id FROM public.super_admins WHERE password <> ''
  ) x
  WHERE NOT EXISTS (
    SELECT 1 FROM private.login_secrets s
    WHERE s.kind = x.kind AND s.subject_id = x.id AND s.password_hash IS NOT NULL);
  IF v_missing > 0 THEN
    RAISE EXCEPTION '% login(s) have no stored hash; nothing was erased', v_missing;
  END IF;

  UPDATE private.login_settings SET plaintext_retired = true;
  UPDATE public.admins SET password = '';
  UPDATE public.guards SET password = '';
  UPDATE public.resident_users SET password = '';
  UPDATE public.super_admins SET password = '',
    totp_secret = CASE WHEN COALESCE(totp_secret, '') <> '' THEN 'configured' END;
  -- Signups that are finished or were abandoned; one still being paid keeps its password.
  UPDATE public.society_signups SET admin_password = NULL
  WHERE admin_password IS NOT NULL AND (status = 'provisioned' OR created_at < now() - interval '7 days');
END;
$$;
REVOKE ALL ON FUNCTION private.retire_plaintext_credentials() FROM PUBLIC, anon, authenticated;
