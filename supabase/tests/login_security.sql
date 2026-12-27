-- Checks 20261226150000_server_side_login.sql. Everything runs in one transaction and is rolled back:
--   psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/login_security.sql
-- Use a local or staging database that has all migrations applied, never production.
BEGIN;

INSERT INTO public.societies (id, name) VALUES
  ('00000000-0000-4000-8000-0000000000a1', 'Test A'), ('00000000-0000-4000-8000-0000000000a2', 'Test B');
INSERT INTO public.flats (id, flat_number, society_id) VALUES
  ('00000000-0000-4000-8000-0000000000f1', 'T-101', '00000000-0000-4000-8000-0000000000a1'),
  ('00000000-0000-4000-8000-0000000000f2', 'T-102', '00000000-0000-4000-8000-0000000000a1');
INSERT INTO public.admins (id, admin_id, name, password, society_id) VALUES
  ('00000000-0000-4000-8000-000000000001', 'TADM', 'Adm', 'p#a&s s', '00000000-0000-4000-8000-0000000000a1');
INSERT INTO public.guards (id, guard_id, name, password, society_id, auth_mode) VALUES
  ('00000000-0000-4000-8000-000000000002', 'TG1', 'Guard', 'guardpw', '00000000-0000-4000-8000-0000000000a1', 'password'),
  ('00000000-0000-4000-8000-000000000003', 'TG2', 'Otp', 'OTP_AUTH', '00000000-0000-4000-8000-0000000000a1', 'otp');
INSERT INTO public.resident_users (id, name, phone, password, flat_id, flat_number) VALUES
  ('00000000-0000-4000-8000-000000000004', 'Res', '9000000001', 'flatpw', '00000000-0000-4000-8000-0000000000f1', 'T-101');
INSERT INTO public.super_admins (id, username, name, password, totp_enabled, totp_secret) VALUES
  ('00000000-0000-4000-8000-000000000005', 'TSUPER', 'Sup', 'Sup#1', true, 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ');

-- A device session, which joining a flat needs.
SELECT set_config('request.jwt.claims', '{"sub": "00000000-0000-4000-8000-0000000000d1"}', true);

CREATE FUNCTION pg_temp.check_logins() RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  a uuid := '00000000-0000-4000-8000-0000000000a1';
  b uuid := '00000000-0000-4000-8000-0000000000a2';
  r jsonb;
BEGIN
  r := public.app_login_admin(a, ' tadm', 'p#a&s s');
  ASSERT r ->> 'status' = 'ok' AND r -> 'row' ->> 'name' = 'Adm' AND NOT (r -> 'row') ? 'password', r::text;
  ASSERT public.app_login_admin(a, 'TADM', 'nope') ->> 'status' = 'invalid';
  ASSERT public.app_login_admin(b, 'TADM', 'p#a&s s') ->> 'status' = 'invalid', 'wrong society';
  ASSERT public.app_login_admin(a, 'TADM', '') ->> 'status' = 'invalid';
  ASSERT public.app_login_admin(a, 'TADM', NULL) ->> 'status' = 'invalid';
  ASSERT public.app_login_guard(a, 'tg1', 'guardpw') ->> 'status' = 'ok';
  ASSERT public.app_login_guard(a, 'TG2', 'OTP_AUTH') ->> 'status' = 'invalid', 'OTP placeholder';
  ASSERT public.app_login_resident(a, 'T-101', '9000000001', 'flatpw') ->> 'status' = 'ok';
  ASSERT public.app_login_resident(a, 't 101', '9000000001', 'flatpw') ->> 'status' = 'ok';
  ASSERT public.app_login_resident(a, NULL, '9000000001', 'x') ->> 'status' = 'invalid';
  ASSERT public.app_login_resident(b, 'T-101', '9000000001', 'flatpw') ->> 'status' = 'invalid';
  ASSERT public.app_login_resident(a, 'T-101', '9000000001', 'x') ->> 'status' = 'invalid';
  ASSERT public.app_login_resident(a, 'T-101', '9000000009', 'flatpw') ->> 'status' = 'new_household_member';
  ASSERT public.app_login_resident(a, 'T-101', '9000000009', 'x') ->> 'status' = 'invalid';
  ASSERT public.app_login_resident(a, 'T-999', '9000000009', 'flatpw') ->> 'status' = 'invalid';
  r := public.app_login_superadmin('tsuper', 'Sup#1');
  ASSERT r ->> 'status' = 'ok' AND r -> 'row' ->> 'totp_secret' = 'configured' AND NOT (r -> 'row') ? 'password', r::text;
END $$;

SELECT pg_temp.check_logins();

DO $$
BEGIN
  -- RFC 6238 test vectors
  ASSERT private.totp_code('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ', 1) = '287082';
  ASSERT private.totp_code('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ', 37037036) = '081804';
END $$;

SELECT private.retire_plaintext_credentials();
SELECT pg_temp.check_logins();

DO $$
DECLARE
  a uuid := '00000000-0000-4000-8000-0000000000a1';
  sup uuid := '00000000-0000-4000-8000-000000000005';
  code text := private.totp_code('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ', floor(extract(epoch FROM clock_timestamp()) / 30)::bigint);
BEGIN
  ASSERT (SELECT count(*) FROM public.admins WHERE password <> '') = 0
     AND (SELECT count(*) FROM public.guards WHERE password <> '') = 0
     AND (SELECT count(*) FROM public.resident_users WHERE password <> '') = 0
     AND (SELECT count(*) FROM public.super_admins WHERE password <> '' OR totp_secret <> 'configured') = 0, 'erased';
  ASSERT public.app_verify_superadmin_totp(sup, code) ->> 'status' = 'ok';

  -- A new flatmate inherits the flat's password; resets and new accounts are hashed on write.
  INSERT INTO public.resident_users (name, phone, password, flat_id, flat_number) VALUES ('Mate', '9000000002', '', '00000000-0000-4000-8000-0000000000f1', 'T-101');
  ASSERT public.app_login_resident(a, 'T-101', '9000000002', 'flatpw') ->> 'status' = 'ok';
  UPDATE public.guards SET password = 'reset1' WHERE guard_id = 'TG1';
  ASSERT (SELECT password FROM public.guards WHERE guard_id = 'TG1' AND society_id = a) = '';
  ASSERT public.app_login_guard(a, 'TG1', 'reset1') ->> 'status' = 'ok';
  ASSERT public.app_login_guard(a, 'TG1', 'guardpw') ->> 'status' = 'invalid';

  -- Changing a password needs the current one, and covers the whole flat.
  ASSERT NOT public.app_change_password('resident', '00000000-0000-4000-8000-000000000004', 'bad', 'newflat');
  ASSERT public.app_change_password('resident', '00000000-0000-4000-8000-000000000004', 'flatpw', 'newflat');
  ASSERT public.app_login_resident(a, 'T-101', '9000000002', 'newflat') ->> 'status' = 'ok';
  ASSERT public.app_change_password('admin', '00000000-0000-4000-8000-000000000001', 'p#a&s s', 'newadm');
  ASSERT public.app_verify_password('admin', '00000000-0000-4000-8000-000000000001', ' newadm ');
  ASSERT NOT public.app_verify_password('guard', '00000000-0000-4000-8000-000000000002', 'reset1');

  -- Turning the authenticator off clears the stored secret.
  UPDATE public.super_admins SET totp_enabled = false, totp_secret = NULL WHERE id = sup;
  ASSERT public.app_verify_superadmin_totp(sup, code) ->> 'status' = 'invalid';

  -- Ten wrong attempts lock the account, for the right password too.
  FOR i IN 1..10 LOOP PERFORM public.app_login_guard(a, 'TG1', 'bad' || i); END LOOP;
  ASSERT public.app_login_guard(a, 'TG1', 'reset1') ->> 'status' = 'locked';

  DELETE FROM public.guards WHERE guard_id = 'TG1' AND society_id = a;
  ASSERT NOT EXISTS (SELECT 1 FROM private.login_secrets WHERE subject_id = '00000000-0000-4000-8000-000000000002');
END $$;

-- A signup keeps the new admin's password only until the society exists.
DO $$
DECLARE s uuid;
BEGIN
  INSERT INTO public.society_signups (society_name, status, admin_password) VALUES ('S', 'paid', 'pw') RETURNING id INTO s;
  ASSERT (SELECT admin_password FROM public.society_signups WHERE id = s) = 'pw';
  UPDATE public.society_signups SET status = 'provisioned' WHERE id = s;
  ASSERT (SELECT admin_password IS NULL FROM public.society_signups WHERE id = s);
END $$;

-- The API role can log in, but cannot reach the hashes or the erase function.
SET LOCAL ROLE anon;
DO $$
BEGIN
  ASSERT public.app_login_admin('00000000-0000-4000-8000-0000000000a1', 'TADM', 'newadm') ->> 'status' = 'ok';
  UPDATE public.resident_users SET password = 'viaapi' WHERE phone = '9000000002';
  BEGIN
    PERFORM * FROM private.login_secrets;
    RAISE EXCEPTION 'anon can read private.login_secrets';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM private.retire_plaintext_credentials();
    RAISE EXCEPTION 'anon can erase credentials';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;

ROLLBACK;
\echo 'login security checks passed'
