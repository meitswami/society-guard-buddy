-- Checks 20261226190000_private_tables.sql. Everything runs in one transaction and is rolled back:
--   psql "$LOCAL_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/table_access.sql
-- Use a local or staging database that has all migrations applied, never production. auth.uid()
-- must read `request.jwt.claims`, as it does on Supabase.
BEGIN;

-- ---------------------------------------------------------------------------
-- One row per table in each of two societies. Within a society every id and every uuid link has
-- the same value (a1… or b2…), so all rows of a society belong together.
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.society(x text) RETURNS uuid LANGUAGE sql AS $$
  SELECT CASE x WHEN 'a' THEN 'a1a1a1a1-0000-4000-8000-000000000001' ELSE 'b2b2b2b2-0000-4000-8000-000000000002' END::uuid $$;

CREATE FUNCTION pg_temp.seed(x text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  t record; cols text; vals text;
  u text := quote_literal(pg_temp.society(x));
BEGIN
  FOR t IN SELECT c.oid, c.relname FROM pg_class c WHERE relnamespace = 'public'::regnamespace AND relkind = 'r'
    AND relname NOT IN ('app_runtime_config', 'platform_branding') LOOP
    SELECT string_agg(quote_ident(a.attname), ','), string_agg(CASE
        WHEN a.attname IN ('published', 'is_primary') THEN 'true'
        WHEN a.attname = 'target_type' THEN '''all'''
        WHEN a.attname = 'voter_id' OR a.attname = 'app_user_id' OR a.attname = 'submitter_resident_id' THEN u
        WHEN a.attname = 'storage_path' THEN quote_literal(pg_temp.society(x) || '/doc.pdf')
        WHEN a.attname IN ('user_type', 'submitter_kind') THEN '''resident'''
        WHEN a.attname = 'phone' AND t.relname = 'resident_users' THEN quote_literal(CASE x WHEN 'a' THEN '9000000001' ELSE '9000000002' END)
        WHEN a.attname = 'match_type' THEN '''finance_entry'''
        WHEN a.attname = 'sender_role' THEN '''guard'''
        WHEN a.attname = 'choice' THEN '''secret_ballot'''
        WHEN a.attname = 'direction' THEN '''reserve_to_operating'''
        WHEN a.attname = 'adjustment_kind' THEN '''surplus_to_pool'''
        WHEN a.attname = 'source_type' THEN '''corpus'''
        WHEN a.attname = 'entry_type' THEN '''credit'''
        WHEN a.attname = 'reminder_slot' THEN '''7pm'''
        WHEN a.attname = 'category' THEN '''other'''
        WHEN a.attname = 'proxy_holder_member_id' THEN 'gen_random_uuid()'
        WHEN a.atttypid = 'uuid'::regtype THEN u
        WHEN a.atttypid = 'text'::regtype THEN quote_literal('x' || x)
        WHEN a.atttypid IN ('date'::regtype, 'timestamptz'::regtype) THEN 'now()'
        ELSE '1' END, ',')
    INTO cols, vals
    FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = t.oid AND a.attnum > 0 AND NOT a.attisdropped AND a.attidentity = ''
      AND (a.atttypid = 'uuid'::regtype OR (a.attnotnull AND d.oid IS NULL)
           OR a.attname IN ('published', 'is_primary', 'target_type', 'voter_id', 'submitter_kind'));
    BEGIN
      EXECUTE format('INSERT INTO public.%I (%s) VALUES (%s)', t.relname, cols, vals);
    EXCEPTION WHEN check_violation THEN
      RAISE EXCEPTION 'seed %: %', t.relname, SQLERRM;
    END;
  END LOOP;
END;
$$;

SET LOCAL session_replication_role = replica;
SELECT pg_temp.seed('a'), pg_temp.seed('b');
SET LOCAL session_replication_role = origin;

-- A second flat in society A, and rows that belong to it.
INSERT INTO public.flats (id, flat_number, society_id) VALUES ('a1a1a1a1-0000-4000-8000-0000000000f2', 'A-2', pg_temp.society('a'));
INSERT INTO public.members (id, flat_id, name) VALUES ('a1a1a1a1-0000-4000-8000-0000000000e2', 'a1a1a1a1-0000-4000-8000-0000000000f2', 'Neighbour');
INSERT INTO public.member_documents (member_id, doc_kind, doc_type) VALUES ('a1a1a1a1-0000-4000-8000-0000000000e2', 'photo_id', 'pan');
INSERT INTO public.resident_users (id, name, phone, password, flat_id, flat_number) VALUES
  ('a1a1a1a1-0000-4000-8000-0000000000d2', 'Neighbour', '9000000003', 'otherpw', 'a1a1a1a1-0000-4000-8000-0000000000f2', 'A-2');
INSERT INTO public.visitor_passes (otp_code, flat_id, flat_number, created_by_type, created_by_id, created_by_name, valid_date)
  VALUES ('1', 'a1a1a1a1-0000-4000-8000-0000000000f2', 'A-2', 'resident', 'x', 'x', now());
INSERT INTO public.notifications (title, message, society_id, target_type, target_id) VALUES
  ('mine', 'm', pg_temp.society('a'), 'flat', 'zz, xa'), ('other', 'm', pg_temp.society('a'), 'flat', 'A-2'),
  ('staff', 'm', pg_temp.society('a'), 'admin', NULL);
INSERT INTO public.parking_spaces (space_number, society_id, allocated_flat_id) VALUES ('P2', pg_temp.society('a'), 'a1a1a1a1-0000-4000-8000-0000000000f2');
INSERT INTO public.visitors (name, phone, flat_number, guard_id, guard_name, society_id) VALUES
  ('Theirs', '1', 'A-2', 'XA', 'g', pg_temp.society('a')), ('Same number in B', '1', 'xa', 'XB', 'g', pg_temp.society('b'));
INSERT INTO public.meetings (title, society_id, published) VALUES ('draft', pg_temp.society('a'), false);
UPDATE public.societies SET name = 'Green Hills', login_code = 'C0DE1234' WHERE id = pg_temp.society('a');
UPDATE public.admins SET password = 'adminpw', admin_id = upper(admin_id);
UPDATE public.guards SET password = 'guardpw', guard_id = upper(guard_id);
UPDATE public.resident_users SET password = 'flatpw' WHERE id IN (pg_temp.society('a'), pg_temp.society('b'));
UPDATE public.super_admins SET username = upper(username), password = 'superpw', totp_enabled = true, totp_secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';

-- Devices are numbered; `act_as(n)` makes the following statements come from device n.
CREATE FUNCTION pg_temp.act_as(n int) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', CASE WHEN n > 0 THEN
    jsonb_build_object('sub', '00000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::text ELSE '' END, true),
    set_config('role', CASE WHEN n > 0 THEN 'authenticated' ELSE 'anon' END, true) $$;
CREATE FUNCTION pg_temp.device(n int) RETURNS uuid LANGUAGE sql AS $$
  SELECT ('00000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid $$;
CREATE FUNCTION pg_temp.seen(q text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint; BEGIN EXECUTE 'SELECT count(*) FROM public.' || q INTO n; RETURN n; END $$;
-- Rows changed by a statement; -1 when the rules reject it.
CREATE FUNCTION pg_temp.did(q text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint; BEGIN EXECUTE q; GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
EXCEPTION WHEN insufficient_privilege THEN RETURN -1; END $$;
GRANT ALL ON ALL FUNCTIONS IN SCHEMA pg_temp TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Open tables: applying the migration alone changes nothing for clients
-- ---------------------------------------------------------------------------
SELECT pg_temp.act_as(0);
DO $$ BEGIN
  ASSERT pg_temp.seen('finance_entries') = 2 AND pg_temp.seen('members') = 3, 'open tables stay readable';
  ASSERT pg_temp.did($q$UPDATE public.flats SET floor = '1'$q$) = 3, 'open tables stay writable';
  ASSERT public.app_login_admin(pg_temp.society('a'), 'xa', 'adminpw') ->> 'status' = 'ok', 'login works without a device session';
END $$;
RESET ROLE;
SELECT private.lock_tables();

-- ---------------------------------------------------------------------------
-- Nobody logged in
-- ---------------------------------------------------------------------------
DO $$
DECLARE t text; who int;
BEGIN
  FOREACH who IN ARRAY ARRAY[0, 99] LOOP
    PERFORM pg_temp.act_as(who);
    FOR t IN SELECT relname FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' LOOP
      ASSERT pg_temp.seen(t) = 0 OR t IN ('society_content_translations', 'platform_branding'), format('device %s reads %s', who, t);
      ASSERT pg_temp.did(format('DELETE FROM public.%I', t)) <= 0, format('device %s deletes from %s', who, t);
    END LOOP;
    ASSERT (SELECT count(*) FROM public.app_find_society('')) = 0 AND (SELECT count(*) FROM public.app_find_society('xa')) = 0
      AND (SELECT count(*) FROM public.app_find_society('%%%')) = 0, 'no list of societies';
    ASSERT (SELECT string_agg(name, ',') FROM public.app_find_society(' hILl')) = 'Green Hills', 'part of the name';
    ASSERT (SELECT string_agg(name, ',') FROM public.app_find_society('c0de1234')) = 'Green Hills', 'the code';
    ASSERT pg_temp.did($q$INSERT INTO public.audit_logs (event_type, user_type) VALUES ('login_failed', 'admin')$q$) = 1;
    ASSERT pg_temp.did($q$INSERT INTO public.audit_logs (event_type, user_type) VALUES ('login_success', 'admin')$q$) = -1;
    ASSERT pg_temp.did($q$SELECT * FROM private.login_secrets$q$) = -1, 'private tables';
    ASSERT pg_temp.did($q$SELECT public.app_record_verified_phone(auth.uid(), '9000000001')$q$) = -1, 'service only';
    ASSERT pg_temp.did($q$SELECT private.unlock_tables()$q$) = -1, 'service only';
  END LOOP;
  PERFORM pg_temp.act_as(0);
  ASSERT public.app_login_admin(pg_temp.society('a'), 'xa', 'adminpw') ->> 'status' = 'error', 'no identity, no login';
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Logins: 1 admin, 2 guard, 3 resident, 4 superadmin; all of society A
-- ---------------------------------------------------------------------------
DO $$
DECLARE a uuid := pg_temp.society('a'); s bigint := floor(extract(epoch FROM clock_timestamp()) / 30); r jsonb;
BEGIN
  PERFORM pg_temp.act_as(1);
  ASSERT public.app_login_admin(a, 'xa', 'wrong') ->> 'status' = 'invalid';
  ASSERT public.app_current_session() ->> 'kind' IS NULL, 'a wrong password starts no session';
  r := public.app_login_admin(a, 'xa', 'adminpw');
  ASSERT r ->> 'status' = 'ok' AND NOT (r -> 'row') ? 'password' AND (r -> 'row') ? 'society_roles', r::text;
  PERFORM pg_temp.act_as(2);
  ASSERT public.app_login_guard(a, 'xa', 'guardpw') ->> 'status' = 'ok';
  PERFORM pg_temp.act_as(3);
  ASSERT public.app_login_resident(a, 'xa', '9000000001', 'flatpw') ->> 'status' = 'ok';
  r := public.app_current_session();
  ASSERT r ->> 'kind' = 'resident' AND (r ->> 'society_id')::uuid = a AND (r ->> 'locked')::boolean, r::text;
END $$;
SELECT pg_temp.act_as(4);
DO $$ DECLARE v jsonb; BEGIN
  v := public.app_login_superadmin('xa', 'superpw');
  ASSERT v ->> 'status' = 'ok' AND v #>> '{row,totp_secret}' = 'configured', v::text;
  ASSERT public.app_current_session() ->> 'kind' IS NULL AND pg_temp.seen('societies') = 0, 'the password alone is not enough';
END $$;
RESET ROLE;
SELECT set_config('test.code', private.totp_code('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ', floor(extract(epoch FROM clock_timestamp()) / 30)::bigint), true);
SELECT pg_temp.act_as(5);
DO $$ BEGIN
  ASSERT public.app_verify_superadmin_totp(pg_temp.society('a'), current_setting('test.code')) ->> 'status' = 'invalid', 'code without password';
  PERFORM pg_temp.act_as(4);
  ASSERT public.app_verify_superadmin_totp(pg_temp.society('a'), current_setting('test.code')) ->> 'status' = 'ok';
  ASSERT pg_temp.seen('societies') >= 2 AND pg_temp.seen('finance_entries') = 2, 'superadmin sees all societies';
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Every table: a login sees and changes nothing of society B, and cannot write into it
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  t record; who int; b text := quote_literal(pg_temp.society('b')); n bigint;
  admin_sees text[] := '{}';
BEGIN
  FOR who IN 1..3 LOOP
    PERFORM pg_temp.act_as(who);
    FOR t IN SELECT c.relname, a.attname FROM pg_class c
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = CASE WHEN c.relname = 'society_maintenance_receipt_counters' THEN 'society_id' ELSE 'id' END
      WHERE relnamespace = 'public'::regnamespace AND relkind = 'r'
        AND relname NOT IN ('platform_branding', 'society_content_translations') LOOP
      ASSERT pg_temp.seen(format('%I WHERE %I = %s', t.relname, t.attname, b)) = 0, format('device %s reads %s of B', who, t.relname);
      ASSERT pg_temp.did(format('UPDATE public.%I SET %I = %I WHERE %I = %s', t.relname, t.attname, t.attname, t.attname, b)) <= 0,
        format('device %s updates %s of B', who, t.relname);
      ASSERT pg_temp.did(format('DELETE FROM public.%I WHERE %I = %s', t.relname, t.attname, b)) <= 0,
        format('device %s deletes %s of B', who, t.relname);
      IF who = 1 AND pg_temp.seen(format('%I WHERE %I = %L', t.relname, t.attname, pg_temp.society('a'))) = 1 THEN
        admin_sees := admin_sees || t.relname::text;
      END IF;
    END LOOP;
    -- Moving one's own row into B, or writing there.
    ASSERT pg_temp.did(format('UPDATE public.members SET flat_id = %s WHERE flat_id = %L', b, pg_temp.society('a'))) <= 0;
    ASSERT pg_temp.did(format('INSERT INTO public.notifications (title, message, society_id) VALUES (''x'', ''x'', %s)', b)) = -1;
    ASSERT pg_temp.did(format('INSERT INTO public.members (flat_id, name) VALUES (%s, ''x'')', b)) = -1;
    ASSERT pg_temp.did(format('INSERT INTO public.visitor_passes (otp_code, flat_id, flat_number, created_by_type, created_by_id, created_by_name, valid_date) VALUES (''1'', %s, ''x'', ''x'', ''x'', ''x'', now())', b)) = -1;
  END LOOP;
  -- The admin still sees all of society A, apart from what belongs to a person or to nobody.
  FOR t IN SELECT relname FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r'
    AND relname <> ALL (admin_sees) LOOP
    ASSERT t.relname IN ('app_runtime_config', 'platform_branding', 'society_content_translations', 'biometric_credentials',
      'notification_dismissals', 'otp_codes', 'password_reset_tokens', 'super_admins', 'superadmin_recovery_challenges',
      'society_orders', 'society_referrals', 'society_signups', 'society_wallet_ledger'), format('admin cannot read %s', t.relname);
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- What a resident may and may not do inside society A
-- ---------------------------------------------------------------------------
SELECT pg_temp.act_as(3);
DO $$
DECLARE a text := quote_literal(pg_temp.society('a')); t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['finance_entries', 'expenses', 'bank_statement_lines', 'blacklist', 'guards', 'admins',
    'audit_logs', 'guard_documents', 'society_roles', 'guard_shifts', 'super_admins'] LOOP
    ASSERT pg_temp.seen(t) = 0, 'resident reads ' || t;
  END LOOP;
  FOREACH t IN ARRAY ARRAY['flats', 'members'] LOOP ASSERT pg_temp.seen(t) = 2, 'directory ' || t; END LOOP;
  FOREACH t IN ARRAY ARRAY['resident_users', 'member_documents', 'visitor_passes', 'maintenance_payments', 'polls',
    'poll_election_ballots', 'meetings', 'society_documents', 'society_bank_accounts', 'support_tickets', 'approval_requests', 'visitors', 'parking_spaces', 'event_contributions'] LOOP
    ASSERT pg_temp.seen(t) = 1, format('resident sees %s rows of %s', pg_temp.seen(t), t);
  END LOOP;
  ASSERT pg_temp.seen('notifications') = 2, 'own flat and everybody, not other flats or staff';

  ASSERT pg_temp.did('UPDATE public.flats SET owner_name = ''New'' WHERE id = ' || a) = 1;
  ASSERT pg_temp.did('UPDATE public.flats SET floor = ''9'' WHERE id = ' || a) = -1, 'only the owner name';
  ASSERT pg_temp.did('UPDATE public.flats SET owner_name = ''x'' WHERE flat_number = ''A-2''') = 0, 'other flat';
  ASSERT pg_temp.did('UPDATE public.members SET name = ''x'' WHERE name = ''Neighbour''') = 0;
  ASSERT pg_temp.did('UPDATE public.members SET election_disqualified_until = now() WHERE flat_id = ' || a) = -1;
  ASSERT pg_temp.did('UPDATE public.notifications SET is_read = true') = 2;
  ASSERT pg_temp.did('UPDATE public.notifications SET message = ''x''') = -1, 'notices are read-only';
  ASSERT pg_temp.did('UPDATE public.poll_options SET votes_count = 500') = 0, 'vote totals';
  ASSERT pg_temp.did('UPDATE public.societies SET name = ''x''') = 0;
  ASSERT pg_temp.did('UPDATE public.maintenance_payments SET payment_status = ''verified''') = 0;
  ASSERT pg_temp.did(format('INSERT INTO public.maintenance_payments (charge_id, flat_id, flat_number, amount, due_date, payment_status) VALUES (%s, %s, ''xa'', 5, now(), ''verified'')', a, a)) = -1;
  ASSERT pg_temp.did(format('INSERT INTO public.maintenance_payments (charge_id, flat_id, flat_number, amount, due_date, payment_status) VALUES (%s, %s, ''xa'', 5, now() + interval ''60 days'', ''pending'')', a, a)) = 1;
  ASSERT pg_temp.did(format('INSERT INTO public.poll_election_ballots (poll_id, flat_id, voter_id) VALUES (%s, %s, ''someone-else'')', a, a)) = -1, 'voting for others';
  ASSERT pg_temp.did(format('INSERT INTO public.support_tickets (society_id, submitter_kind, submitter_resident_id, submitter_name, flat_number, message) VALUES (%s, ''resident'', %s, ''x'', ''xa'', ''m'')', a, a)) = 1;
  ASSERT pg_temp.did('UPDATE public.approval_requests SET status = ''approved''') = 1;
END $$;
RESET ROLE;
SET LOCAL session_replication_role = replica;
DELETE FROM public.poll_votes WHERE poll_id = pg_temp.society('a');
SET LOCAL session_replication_role = origin;
SELECT pg_temp.act_as(3);
DO $$ DECLARE a text := quote_literal(pg_temp.society('a')); BEGIN
  ASSERT pg_temp.did(format('INSERT INTO public.poll_votes (poll_id, option_id, voter_id) VALUES (%s, %s, %s)', a, a, a)) = 1;
  ASSERT (SELECT votes_count FROM public.poll_options) = 1, 'the database counts votes';
END $$;

-- Guard: the gate, not the accounts.
SELECT pg_temp.act_as(2);
DO $$ DECLARE a text := quote_literal(pg_temp.society('a')); BEGIN
  ASSERT pg_temp.seen('visitors') = 2 AND pg_temp.seen('resident_users') = 2 AND pg_temp.seen('visitor_passes') = 2;
  ASSERT pg_temp.seen('finance_entries') = 0 AND pg_temp.seen('admins') = 0 AND pg_temp.seen('member_documents') = 0
    AND pg_temp.seen('maintenance_payments') = 0 AND pg_temp.seen('poll_election_ballots') = 0;
  ASSERT pg_temp.did('UPDATE public.visitor_passes SET status = ''used''') = 2;
  ASSERT pg_temp.did('UPDATE public.guards SET name = ''x''') = 0 AND pg_temp.did('UPDATE public.resident_users SET password = ''x''') = 0;
  ASSERT pg_temp.did(format('INSERT INTO public.approval_requests (visitor_name, flat_id, flat_number, guard_id, guard_name) VALUES (''v'', %s, ''xa'', ''XA'', ''g'')', a)) = 1;
END $$;

-- ---------------------------------------------------------------------------
-- OTP, joining a flat, fingerprint, push token, password reset, logout
-- ---------------------------------------------------------------------------
RESET ROLE;
SELECT public.app_record_verified_phone(pg_temp.device(6), '+91 90000 00001'), public.app_record_verified_phone(pg_temp.device(7), '9111111111');
SELECT pg_temp.act_as(5);
DO $$
DECLARE a uuid := pg_temp.society('a'); f2 uuid := 'a1a1a1a1-0000-4000-8000-0000000000f2'; r jsonb;
BEGIN
  ASSERT public.app_my_flats() ->> 'status' = 'not_verified' AND
    public.app_login_phone('resident', NULL, a) ->> 'status' = 'not_verified', 'a phone nobody verified';
  PERFORM pg_temp.act_as(6);
  r := public.app_my_flats();
  ASSERT jsonb_array_length(r -> 'flats') = 1 AND r #>> '{flats,0,flat_id}' = a::text AND r #>> '{flats,0,society_name}' = 'Green Hills', r::text;
  ASSERT public.app_login_phone('resident', NULL, f2) ->> 'status' = 'ask_admin', 'not one of the own flats';
  r := public.app_login_phone('resident', NULL, a);
  ASSERT r ->> 'status' = 'ok' AND r #>> '{row,society_name}' = 'Green Hills', r::text;
  PERFORM pg_temp.act_as(7);
  ASSERT public.app_my_flats() = '{"status": "ask_admin"}' AND
    public.app_login_phone('resident', NULL, f2) ->> 'status' = 'ask_admin', 'a stranger with a working phone stays out';
  ASSERT public.app_join_flat('new_member', 'X', NULL, 'family') ->> 'status' = 'invalid';
  -- With the flat password the same phone may join.
  ASSERT public.app_login_resident(a, 'xa', '9111111111', 'wrong') ->> 'status' = 'invalid';
  r := public.app_login_resident(a, 'xa', '9111111111', 'flatpw');
  ASSERT r ->> 'status' = 'new_household_member' AND public.app_current_session() ->> 'kind' IS NULL, r::text;
  r := public.app_join_flat(r ->> 'step', 'New Member', 'Male', 'family');
  ASSERT r ->> 'status' = 'ok' AND public.app_current_session() ->> 'flat_id' = a::text, r::text;
  PERFORM public.app_logout();
  ASSERT pg_temp.seen('flats') = 0, 'logout';
  ASSERT public.app_login_resident(a, 'xa', '9111111111', 'flatpw') ->> 'status' = 'ok', 'the flat password works for the new login';
  -- Right password, wrong flat.
  ASSERT public.app_login_resident(a, 'a 2', '9111111111', 'flatpw') ->> 'status' = 'other_flat';
END $$;

-- The owner of a flat in both societies picks one of the two; a closed society disappears.
SELECT pg_temp.act_as(0);
RESET ROLE;
INSERT INTO public.flats (flat_number, society_id) VALUES ('A-3', pg_temp.society('a'));
UPDATE public.flats SET owner_phone = '+91-93333 33333' WHERE id IN ('a1a1a1a1-0000-4000-8000-0000000000f2', pg_temp.society('b'));
INSERT INTO public.members (id, flat_id, name, phone, relation) VALUES (gen_random_uuid(), 'a1a1a1a1-0000-4000-8000-0000000000f2', 'Owner', '9333333333', 'owner'),
  (gen_random_uuid(), pg_temp.society('b'), 'Owner', '9333333333', 'owner'), (gen_random_uuid(), pg_temp.society('b'), 'Cook', '9444444444', 'cook');
SELECT public.app_record_verified_phone(pg_temp.device(9), '9333333333'), public.app_record_verified_phone(pg_temp.device(10), '9444444444');
SELECT pg_temp.act_as(9);
DO $$ BEGIN
  ASSERT jsonb_array_length(public.app_my_flats() -> 'flats') = 2;
  ASSERT public.app_login_phone('resident', NULL, 'a1a1a1a1-0000-4000-8000-0000000000f2') ->> 'status' = 'ok';
  ASSERT public.app_login_phone('resident', NULL, pg_temp.society('b')) ->> 'status' = 'ok', 'one phone, a login on each flat';
  ASSERT public.app_current_session() ->> 'society_id' = pg_temp.society('b')::text;
  -- A flat that does not exist gets the same answers as one that does, up to the lock.
  FOR i IN 1..11 LOOP
    ASSERT public.app_login_resident(pg_temp.society('a'), 'Z-9', '9222222222', 'x') = public.app_login_resident(pg_temp.society('a'), 'A-3', '9222222222', 'x'), 'try ' || i;
  END LOOP;
  ASSERT public.app_login_resident(pg_temp.society('a'), 'Z-9', '9222222222', 'x') ->> 'status' = 'locked';
  PERFORM pg_temp.act_as(10);
  ASSERT public.app_my_flats() ->> 'status' = 'staff_no_app';
END $$;
RESET ROLE;
UPDATE public.societies SET is_active = false WHERE id = pg_temp.society('b');
SELECT pg_temp.act_as(9);
DO $$ BEGIN
  ASSERT jsonb_array_length(public.app_my_flats() -> 'flats') = 1;
  ASSERT public.app_login_admin(pg_temp.society('b'), 'xb', 'adminpw') ->> 'status' = 'invalid', 'a society that is switched off';
END $$;

SELECT pg_temp.act_as(3);
DO $$
DECLARE a uuid := pg_temp.society('a'); k text; n bigint;
BEGIN
  ASSERT public.app_register_device(pg_temp.society('b')) IS NULL, 'somebody else''s fingerprint row';
  k := public.app_register_device(a);
  ASSERT length(k) = 64;
  PERFORM public.app_register_push_token('tok-1', 'admin', 'fake', 'fake', pg_temp.society('b'));
  ASSERT (SELECT user_type || app_user_id || society_id FROM public.fcm_web_tokens WHERE token = 'tok-1') = 'resident' || a || a, 'token belongs to the caller';
  PERFORM pg_temp.act_as(8);
  ASSERT public.app_login_device('resident', 'guess') ->> 'status' = 'invalid';
  ASSERT public.app_login_device('admin', k) ->> 'status' = 'invalid';
  ASSERT public.app_login_device('resident', k) ->> 'status' = 'ok';
  PERFORM public.app_request_password_reset(a, 'resident', '9000000001');
  PERFORM public.app_request_password_reset(a, 'resident', '9999999999');
  -- A new flat password signs out the other devices and forgets their fingerprints.
  ASSERT public.app_change_password('resident', a, 'flatpw', 'newpw');
  ASSERT public.app_current_session() ->> 'kind' = 'resident';
  PERFORM pg_temp.act_as(3);
  ASSERT public.app_current_session() ->> 'kind' IS NULL AND pg_temp.seen('members') = 0;
  ASSERT public.app_login_device('resident', k) ->> 'status' = 'invalid';
  PERFORM pg_temp.act_as(1);
  ASSERT pg_temp.seen('notifications WHERE type = ''password_reset_request''') = 1, 'one request, for the real account';
  -- Deleting a login ends its session.
  ASSERT pg_temp.did('DELETE FROM public.guards WHERE guard_id = ''XA''') = 1;
  PERFORM pg_temp.act_as(2);
  ASSERT pg_temp.seen('visitors') = 0;
END $$;

-- ---------------------------------------------------------------------------
-- Files
-- ---------------------------------------------------------------------------
RESET ROLE;
INSERT INTO storage.objects (bucket_id, name) VALUES
  ('guard-documents', 'x/id.jpg'), ('society-documents', pg_temp.society('a') || '/doc.pdf'), ('society-documents', pg_temp.society('b') || '/doc.pdf');
SELECT pg_temp.act_as(0);
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM storage.objects) = 0;
  ASSERT pg_temp.did('INSERT INTO storage.objects (bucket_id, name) VALUES (''notification-media'', ''x'')') = -1;
  PERFORM pg_temp.act_as(8);
  ASSERT (SELECT count(*) FROM storage.objects) = 1, 'the published document of the own society';
  ASSERT pg_temp.did('INSERT INTO storage.objects (bucket_id, name) VALUES (''notification-media'', ''x'')') = 1;
  ASSERT pg_temp.did('INSERT INTO storage.objects (bucket_id, name) VALUES (''platform-assets'', ''x'')') = -1;
  ASSERT pg_temp.did('DELETE FROM storage.objects') = 0;
END $$;

-- ---------------------------------------------------------------------------
-- Reopening, and refusing to close with a stray open policy
-- ---------------------------------------------------------------------------
RESET ROLE;
SELECT private.unlock_tables();
CREATE POLICY "made in the dashboard" ON public.flats FOR SELECT USING (true);
DO $$ BEGIN
  PERFORM private.lock_tables();
  ASSERT false, 'closed although flats stays readable';
EXCEPTION WHEN raise_exception THEN
  ASSERT SQLERRM LIKE '%flats%', SQLERRM;
END $$;
SELECT pg_temp.act_as(0);
DO $$ BEGIN ASSERT pg_temp.seen('finance_entries') = 2, 'open again'; END $$;

ROLLBACK;
\echo 'table_access: all checks passed'
