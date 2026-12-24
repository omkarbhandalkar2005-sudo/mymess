-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 009.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 009 PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  bad text; t text; n int; passed int := 0;
BEGIN
  -- Setup runs as the table owner, which bypasses RLS.
  INSERT INTO auth.users (id) VALUES (a), (b), (c);
  INSERT INTO app.messes (id, code, name) VALUES
    (mess_a, 'T-'||mess_a, 'Test A'), (mess_b, 'T-'||mess_b, 'Test B');
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  INSERT INTO app.memberships (mess_id, customer_user_id, status, joined_at)
    VALUES (mess_a, c, 'active', now());
  INSERT INTO app.platform_admins (user_id) VALUES (b);

  -- Role attributes and privileges
  SELECT count(*) INTO n FROM pg_roles WHERE rolname = 'app_backend'
    AND NOT (rolsuper OR rolbypassrls OR rolcreatedb OR rolcreaterole OR rolinherit);
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL: role attributes'; END IF;
  SELECT count(*) INTO n FROM pg_auth_members
    WHERE member = (SELECT oid FROM pg_roles WHERE rolname = 'app_backend');
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: app_backend is a member of another role'; END IF;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  SELECT count(*) INTO n FROM information_schema.column_privileges
    WHERE grantee = 'app_backend' AND privilege_type IN ('UPDATE','INSERT')
      AND NOT (table_name = 'user_profiles' AND column_name = 'display_name'
               AND privilege_type = 'UPDATE');
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: unexpected column write grants'; END IF;

  -- Allow SET ROLE for this transaction only (rolled back with everything else).
  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  -- Unset context, then empty context: 0 rows and no error
  FOR i IN 1..2 LOOP
    SELECT (SELECT count(*) FROM app.user_profiles) + (SELECT count(*) FROM app.mess_staff)
         + (SELECT count(*) FROM app.memberships) + (SELECT count(*) FROM app.messes)
         + (SELECT count(*) FROM app.platform_admins) INTO n;
    IF n <> 0 THEN RAISE EXCEPTION 'FAIL: rows visible without context (%)', n; END IF;
    PERFORM set_config('app.user_id', '', true);
  END LOOP;

  -- Owner A: own rows only
  PERFORM set_config('app.user_id', a::text, true);
  IF (SELECT count(*) FROM app.user_profiles) <> 1
     OR (SELECT count(*) FROM app.user_profiles WHERE user_id = a) <> 1
     OR (SELECT count(*) FROM app.mess_staff) <> 1
     OR (SELECT count(*) FROM app.messes) <> 1
     OR (SELECT count(*) FROM app.messes WHERE id = mess_a) <> 1
     OR (SELECT count(*) FROM app.memberships) <> 0
     OR (SELECT count(*) FROM app.platform_admins) <> 0 THEN
    RAISE EXCEPTION 'FAIL: owner A visibility';
  END IF;

  UPDATE app.user_profiles SET display_name = 'A' WHERE user_id = a;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL: cannot update own name'; END IF;
  UPDATE app.user_profiles SET display_name = 'hacked' WHERE user_id = b;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: updated another user'; END IF;

  -- Customer C sees their membership and that mess only
  PERFORM set_config('app.user_id', c::text, true);
  IF (SELECT count(*) FROM app.memberships) <> 1 OR (SELECT count(*) FROM app.mess_staff) <> 0
     OR (SELECT count(*) FROM app.messes) <> 1
     OR (SELECT count(*) FROM app.messes WHERE id = mess_a) <> 1 THEN
    RAISE EXCEPTION 'FAIL: customer visibility';
  END IF;

  -- Every statement must be rejected for lack of privilege
  PERFORM set_config('app.user_id', a::text, true);
  FOREACH bad IN ARRAY ARRAY[
    format('UPDATE app.user_profiles SET user_id = %L WHERE user_id = %L', gen_random_uuid(), a),
    format('UPDATE app.user_profiles SET created_at = now() WHERE user_id = %L', a),
    format('INSERT INTO app.user_profiles (user_id) VALUES (%L)', a),
    format('DELETE FROM app.user_profiles WHERE user_id = %L', a),
    'TRUNCATE app.user_profiles',
    'UPDATE app.messes SET name = ''x''',
    'SELECT 1 FROM app.ledger_entries',
    'CREATE TABLE app.x (i int)',
    'CREATE TABLE public.x (i int)',
    'CREATE SCHEMA x',
    'ALTER TABLE app.messes ADD COLUMN x int',
    'DROP TABLE app.messes',
    'ALTER TABLE app.user_profiles DISABLE ROW LEVEL SECURITY'
  ] LOOP
    BEGIN
      EXECUTE bad;
      RAISE EXCEPTION 'FAIL: was allowed: %', bad USING ERRCODE = 'P0004';
    EXCEPTION WHEN insufficient_privilege THEN passed := passed + 1;
    END;
  END LOOP;

  RESET ROLE;
  IF (SELECT display_name FROM app.user_profiles WHERE user_id = b) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: user B was changed';
  END IF;

  RAISE EXCEPTION 'VERIFY 009 PASSED (rolled back): % forbidden statements rejected', passed;
END $$;
