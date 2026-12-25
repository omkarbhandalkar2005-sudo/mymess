-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 011.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 011 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block; see the backend test of Task 2 Part 2.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  fn regprocedure := 'app.create_mess(text,text)'::regprocedure;
  first jsonb; again jsonb; other jsonb; taken text; t text; bad text[];
  n int; passed int := 0;
BEGIN
  -- Catalog checks
  IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
    RAISE EXCEPTION 'FAIL: create_mess must be SECURITY DEFINER with an empty search_path';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) x
             WHERE p.oid = fn AND x.grantee NOT IN
                   (p.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend'))) THEN
    RAISE EXCEPTION 'FAIL: create_mess is granted to someone else';
  END IF;
  IF NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend cannot execute create_mess';
  END IF;
  FOREACH t IN ARRAY ARRAY['anon','authenticated','app_backend'] LOOP
    IF has_function_privilege(t, 'private.new_mess_code()', 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: % can execute new_mess_code', t;
    END IF;
  END LOOP;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;

  INSERT INTO auth.users (id) VALUES (a), (b);
  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  -- No context, then a context without a profile
  FOREACH t IN ARRAY ARRAY['', gen_random_uuid()::text] LOOP
    PERFORM set_config('app.user_id', t, true);
    BEGIN
      PERFORM app.create_mess('X', 'key-nouser');
      RAISE EXCEPTION 'FAIL: created without a known user';
    EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
    END;
  END LOOP;

  PERFORM set_config('app.user_id', a::text, true);
  first := app.create_mess('  Mess One  ', 'key-a-0001');
  IF first->>'code' !~ '^[A-HJ-NP-Z2-9]{6}$' OR first->>'status' <> 'draft'
     OR first->>'name' <> 'Mess One' THEN
    RAISE EXCEPTION 'FAIL: bad response %', first;
  END IF;
  again := app.create_mess('Mess One', 'key-a-0001');
  IF again <> first THEN RAISE EXCEPTION 'FAIL: replay differs'; END IF;

  -- Each entry is "expected SQLSTATE|statement".
  bad := ARRAY[
    'MM001|SELECT app.create_mess(''Another'', ''key-a-0001'')',
    '22023|SELECT app.create_mess(''   '', ''key-a-bad1'')',
    format('22023|SELECT app.create_mess(%L, ''key-a-bad2'')', repeat('x', 121)),
    '22023|SELECT app.create_mess(NULL, ''key-a-bad3'')',
    '22023|SELECT app.create_mess(''X'', ''short'')',
    '22023|SELECT app.create_mess(''X'', NULL)',
    '42501|INSERT INTO app.messes (code, name) VALUES (''ZZZZZZ'', ''x'')',
    format('42501|INSERT INTO app.mess_staff (mess_id, user_id) VALUES (%L, %L)', first->>'id', a),
    format('42501|INSERT INTO app.owner_mess_limits (owner_user_id, max_active_messes) VALUES (%L, 99)', a)
  ];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN
        RAISE EXCEPTION 'FAIL: wrong error [%] % for %', SQLSTATE, SQLERRM, t;
      END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- The same key belongs to each user separately, and each user sees only their own mess.
  PERFORM set_config('app.user_id', b::text, true);
  other := app.create_mess('Mess B', 'key-a-0001');
  IF other->>'id' = first->>'id' THEN RAISE EXCEPTION 'FAIL: key is shared between users'; END IF;
  IF (SELECT count(*) FROM app.messes) <> 1 OR (SELECT count(*) FROM app.mess_staff) <> 1 THEN
    RAISE EXCEPTION 'FAIL: B sees another tenant';
  END IF;

  -- Limit of 5
  PERFORM set_config('app.user_id', a::text, true);
  FOR i IN 2..5 LOOP PERFORM app.create_mess('Mess ' || i, 'key-a-000' || i); END LOOP;
  IF (SELECT count(*) FROM app.messes) <> 5 THEN RAISE EXCEPTION 'FAIL: A does not see exactly 5'; END IF;
  BEGIN
    PERFORM app.create_mess('Mess 6', 'key-a-0006');
    RAISE EXCEPTION 'FAIL: sixth mess was created';
  EXCEPTION WHEN check_violation THEN
    IF strpos(SQLERRM, 'mess limit') = 0 THEN RAISE; END IF;
    passed := passed + 1;
  END;
  IF app.create_mess('Mess One', 'key-a-0001') <> first THEN
    RAISE EXCEPTION 'FAIL: replay at the limit';
  END IF;

  RESET ROLE;
  -- The failed call left nothing behind, and replays wrote nothing.
  SELECT (SELECT count(*) FROM app.mess_staff WHERE user_id = a) * 1000
       + (SELECT count(*) FROM app.idempotency_records WHERE actor_user_id = a) * 100
       + (SELECT count(*) FROM app.audit_events WHERE actor_user_id = a) * 10
       + (SELECT count(*) FROM app.messes WHERE name = 'Mess 6'
            AND NOT EXISTS (SELECT 1 FROM app.mess_staff s WHERE s.mess_id = messes.id))
    INTO n;
  IF n <> 5550 THEN RAISE EXCEPTION 'FAIL: unexpected rows after limit and replays (%)', n; END IF;

  -- An archived mess frees its slot.
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = (first->>'id')::uuid;
  SET LOCAL ROLE app_backend;
  PERFORM app.create_mess('Mess 6', 'key-a-0006');
  passed := passed + 1;
  RESET ROLE;

  -- Code collisions, with a replaced generator (rolled back with everything else).
  taken := other->>'code';
  CREATE SEQUENCE private.verify_calls;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION private.new_mess_code() RETURNS text
    LANGUAGE sql VOLATILE SET search_path = '' AS
    $g$ SELECT CASE WHEN pg_catalog.nextval('private.verify_calls') < 5 THEN %L ELSE 'QQQQQQ' END $g$ $f$, taken);
  PERFORM set_config('app.user_id', b::text, true);
  SET LOCAL ROLE app_backend;
  IF app.create_mess('Retry', 'key-b-retry')->>'code' <> 'QQQQQQ' THEN
    RAISE EXCEPTION 'FAIL: fifth attempt did not succeed';
  END IF;
  BEGIN
    PERFORM app.create_mess('Exhausted', 'key-b-exhaust');  -- QQQQQQ is now taken as well
    RAISE EXCEPTION 'FAIL: duplicate code was accepted';
  EXCEPTION WHEN unique_violation THEN passed := passed + 1;
  END;
  RESET ROLE;
  IF EXISTS (SELECT 1 FROM app.idempotency_records WHERE idempotency_key = 'key-b-exhaust') THEN
    RAISE EXCEPTION 'FAIL: a failed call kept its idempotency key';
  END IF;

  RAISE EXCEPTION 'VERIFY 011 PASSED (rolled back): % checks', passed;
END $$;
