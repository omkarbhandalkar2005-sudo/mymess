-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 012.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 012 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_a2 uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  fns regprocedure[] := ARRAY[
    'app.create_plan(uuid,text,text,bigint,text[],text)'::regprocedure,
    'app.publish_plan_revision(uuid,uuid,uuid)'::regprocedure];
  fn regprocedure; t text; bad text[]; call text;
  p1 jsonb; p2 jsonb; p3 jsonb; other jsonb; pub jsonb;
  plan1 uuid; rev1 uuid; plan2 uuid; rev2 uuid; plan3 uuid; rev3 uuid;
  newer uuid := gen_random_uuid(); empty_rev uuid := gen_random_uuid();
  n int; passed int := 0;
BEGIN
  -- Catalog checks
  IF (SELECT array_agg(format('%s|%s|%s', id, code, sort_order) ORDER BY id) FROM app.meal_slots)
     IS DISTINCT FROM ARRAY['1|breakfast|1', '2|lunch|2', '3|dinner|3'] THEN
    RAISE EXCEPTION 'FAIL: meal_slots differ from the mapping used by the backend';
  END IF;
  FOREACH fn IN ARRAY fns LOOP
    IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
      RAISE EXCEPTION 'FAIL: % must be SECURITY DEFINER with an empty search_path', fn;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) x
               WHERE p.oid = fn AND x.grantee NOT IN
                     (p.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend'))) THEN
      RAISE EXCEPTION 'FAIL: % is granted to someone else', fn;
    END IF;
    IF NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: app_backend cannot execute %', fn;
    END IF;
  END LOOP;
  FOREACH t IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
    IF has_function_privilege(t, 'private.require_active_owner(uuid)', 'EXECUTE')
       OR has_function_privilege(t, 'private.require_open_mess(uuid)', 'EXECUTE')
       OR has_function_privilege(t, 'private.plan_revision_json(uuid,uuid)', 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: % can execute a private helper', t;
    END IF;
  END LOOP;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  FOREACH t IN ARRAY ARRAY['plans', 'plan_revisions', 'plan_meal_slots'] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('app.' || t)::regclass)
       OR NOT has_table_privilege('app_backend', 'app.' || t, 'SELECT') THEN
      RAISE EXCEPTION 'FAIL: RLS or SELECT grant missing on %', t;
    END IF;
  END LOOP;

  INSERT INTO auth.users (id) VALUES (a), (b);
  INSERT INTO app.messes (id, code, name) VALUES
    (mess_a, 'V12AAA', 'A'), (mess_a2, 'V12AA2', 'A2'), (mess_b, 'V12BBB', 'B');
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_a2, a), (mess_b, b);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  PERFORM set_config('app.user_id', '', true);
  BEGIN
    PERFORM app.create_plan(mess_a, 'P', 'monthly_fixed', 1, ARRAY['lunch'], 'key-nouser');
    RAISE EXCEPTION 'FAIL: created without a user';
  EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
  END;

  PERFORM set_config('app.user_id', a::text, true);
  p1 := app.create_plan(mess_a, '  Full  ', 'monthly_fixed', 300000, ARRAY['dinner', 'lunch'], 'key-plan-1');
  plan1 := (p1->>'id')::uuid; rev1 := (p1->'revision'->>'id')::uuid;
  IF p1->>'name' <> 'Full' OR p1->'revision'->>'revisionNo' <> '1'
     OR p1->'revision'->>'pricePaise' <> '300000'
     OR p1->'revision'->'mealSlots' <> '["lunch","dinner"]'::jsonb
     OR p1->'revision'->>'publishedAt' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: bad response %', p1;
  END IF;
  -- Replay, with the slots in another order
  IF app.create_plan(mess_a, 'Full', 'monthly_fixed', 300000, ARRAY['lunch', 'dinner'], 'key-plan-1') <> p1 THEN
    RAISE EXCEPTION 'FAIL: replay differs';
  END IF;
  -- Both ends of the price range, and per_tiffin
  p2 := app.create_plan(mess_a, 'Max', 'per_tiffin', 10000000, ARRAY['breakfast'], 'key-plan-2');
  p3 := app.create_plan(mess_a, 'Min', 'per_tiffin', 1, ARRAY['lunch'], 'key-plan-3');
  plan2 := (p2->>'id')::uuid; rev2 := (p2->'revision'->>'id')::uuid;
  plan3 := (p3->>'id')::uuid; rev3 := (p3->'revision'->>'id')::uuid;
  -- The same key in another mess is a new request
  other := app.create_plan(mess_a2, 'Full', 'monthly_fixed', 300000, ARRAY['lunch', 'dinner'], 'key-plan-1');
  IF other->>'id' = p1->>'id' THEN RAISE EXCEPTION 'FAIL: key is shared between messes'; END IF;

  call := 'SELECT app.create_plan(%L, %L, %L, %s, %s, %L)';
  bad := ARRAY[
    'MM001|' || format(call, mess_a, 'Full', 'monthly_fixed', 300001, 'ARRAY[''lunch'',''dinner'']', 'key-plan-1'),
    '22023|' || format(call, mess_a, '  ', 'monthly_fixed', 1, 'ARRAY[''lunch'']', 'key-bad-01'),
    '22023|' || format(call, mess_a, repeat('x', 121), 'monthly_fixed', 1, 'ARRAY[''lunch'']', 'key-bad-02'),
    '22023|' || format(call, mess_a, 'P', 'weekly', 1, 'ARRAY[''lunch'']', 'key-bad-03'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 0, 'ARRAY[''lunch'']', 'key-bad-04'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', -1, 'ARRAY[''lunch'']', 'key-bad-05'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 10000001, 'ARRAY[''lunch'']', 'key-bad-06'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 'NULL', 'ARRAY[''lunch'']', 'key-bad-07'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'ARRAY[]::text[]', 'key-bad-08'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'NULL', 'key-bad-09'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'ARRAY[''lunch'',''lunch'']', 'key-bad-10'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'ARRAY[''brunch'']', 'key-bad-11'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'ARRAY[''lunch'',NULL]', 'key-bad-12'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'ARRAY[ARRAY[''lunch'']]', 'key-bad-13'),
    '22023|' || format(call, mess_a, 'P', 'per_tiffin', 1, 'ARRAY[''lunch'']', 'short'),
    -- Another tenant and a mess that does not exist give the same answer
    'P0002|' || format(call, mess_b, 'P', 'per_tiffin', 1, 'ARRAY[''lunch'']', 'key-bad-14'),
    'P0002|' || format(call, gen_random_uuid(), 'P', 'per_tiffin', 1, 'ARRAY[''lunch'']', 'key-bad-15'),
    'P0002|' || format('SELECT app.publish_plan_revision(%L, %L, %L)', mess_b, plan1, rev1),
    'P0002|' || format('SELECT app.publish_plan_revision(%L, %L, %L)', mess_a2, plan1, rev1),
    'P0002|' || format('SELECT app.publish_plan_revision(%L, %L, %L)', mess_a, plan2, rev1),
    '42501|' || format('INSERT INTO app.plans (mess_id, name) VALUES (%L, ''x'')', mess_a),
    '42501|' || format('UPDATE app.plan_revisions SET published_at = now() WHERE id = %L', rev1),
    '42501|' || format('DELETE FROM app.plan_meal_slots WHERE plan_revision_id = %L', rev1)
  ];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE substr(t, 7);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> left(t, 5) THEN
        RAISE EXCEPTION 'FAIL: wrong error [%] % for %', SQLSTATE, SQLERRM, t;
      END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- RLS: A sees 4 plans, B and an empty context see nothing
  IF (SELECT count(*) FROM app.plans) <> 4 OR (SELECT count(*) FROM app.plan_revisions) <> 4
     OR (SELECT count(*) FROM app.plan_meal_slots) <> 6 THEN
    RAISE EXCEPTION 'FAIL: owner A visibility';
  END IF;
  FOREACH t IN ARRAY ARRAY[b::text, ''] LOOP
    PERFORM set_config('app.user_id', t, true);
    IF (SELECT count(*) FROM app.plans) + (SELECT count(*) FROM app.plan_revisions)
       + (SELECT count(*) FROM app.plan_meal_slots) <> 0 THEN
      RAISE EXCEPTION 'FAIL: another tenant sees plans';
    END IF;
    passed := passed + 1;
  END LOOP;

  -- Publish, then publish again
  PERFORM set_config('app.user_id', a::text, true);
  pub := app.publish_plan_revision(mess_a, plan1, rev1);
  IF pub->>'publishedAt' IS NULL OR app.publish_plan_revision(mess_a, plan1, rev1) <> pub THEN
    RAISE EXCEPTION 'FAIL: publish or repeated publish';
  END IF;

  RESET ROLE;
  -- Published rows stay immutable even for the table owner
  bad := ARRAY[
    format('UPDATE app.plan_revisions SET monthly_fee_paise = 1 WHERE id = %L', rev1),
    format('INSERT INTO app.plan_meal_slots VALUES (%L, %L, 1)', rev1, mess_a),
    format('DELETE FROM app.plan_meal_slots WHERE plan_revision_id = %L', rev1)];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE t;
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN restrict_violation THEN passed := passed + 1;
    END;
  END LOOP;
  -- Fixtures for Task 3b cases: a newer revision, and one without slots
  -- Legacy two-draft fixture for this test only; the DROP is rolled back with everything else (014).
  DROP INDEX IF EXISTS app.ux_plan_revisions_one_draft;
  INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type, per_tiffin_fee_paise)
    VALUES (newer, plan2, mess_a, 2, 'per_tiffin', 7000), (empty_rev, plan3, mess_a, 2, 'per_tiffin', 7000);
  INSERT INTO app.plan_meal_slots VALUES (newer, mess_a, 1);

  SET LOCAL ROLE app_backend;
  PERFORM app.publish_plan_revision(mess_a, plan2, newer);
  BEGIN
    PERFORM app.publish_plan_revision(mess_a, plan2, rev2);
    RAISE EXCEPTION 'FAIL: published an older draft';
  EXCEPTION WHEN SQLSTATE 'MM003' THEN passed := passed + 1;
  END;
  BEGIN
    PERFORM app.publish_plan_revision(mess_a, plan3, empty_rev);
    RAISE EXCEPTION 'FAIL: published without meal slots';
  EXCEPTION WHEN check_violation THEN passed := passed + 1;
  END;

  -- Archived mess: no new writes, but replays still answer
  RESET ROLE;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  BEGIN
    PERFORM app.create_plan(mess_a, 'P', 'per_tiffin', 1, ARRAY['lunch'], 'key-arch-1');
    RAISE EXCEPTION 'FAIL: created in an archived mess';
  EXCEPTION WHEN SQLSTATE 'MM002' THEN passed := passed + 1;
  END;
  BEGIN
    PERFORM app.publish_plan_revision(mess_a, plan3, rev3);
    RAISE EXCEPTION 'FAIL: published in an archived mess';
  EXCEPTION WHEN SQLSTATE 'MM002' THEN passed := passed + 1;
  END;
  IF app.create_plan(mess_a, 'Full', 'monthly_fixed', 300000, ARRAY['lunch', 'dinner'], 'key-plan-1') <> p1
     OR app.publish_plan_revision(mess_a, plan1, rev1) <> pub THEN
    RAISE EXCEPTION 'FAIL: replay in an archived mess';
  END IF;

  -- A revoked owner gets nothing, not even a replay
  RESET ROLE;
  UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = mess_a AND user_id = a;
  SET LOCAL ROLE app_backend;
  BEGIN
    PERFORM app.create_plan(mess_a, 'Full', 'monthly_fixed', 300000, ARRAY['lunch', 'dinner'], 'key-plan-1');
    RAISE EXCEPTION 'FAIL: revoked owner got a replay';
  EXCEPTION WHEN no_data_found THEN passed := passed + 1;
  END;
  IF (SELECT count(*) FROM app.plans WHERE mess_id = mess_a) <> 0 THEN
    RAISE EXCEPTION 'FAIL: revoked owner still sees plans';
  END IF;

  -- Failed calls and replays wrote nothing
  RESET ROLE;
  SELECT (SELECT count(*) FROM app.plans WHERE mess_id = mess_a) * 10000
       + (SELECT count(*) FROM app.idempotency_records WHERE mess_id = mess_a) * 100
       + (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a) INTO n;
  IF n <> 30305 THEN RAISE EXCEPTION 'FAIL: unexpected rows (%)', n; END IF;

  RAISE EXCEPTION 'VERIFY 012 PASSED (rolled back): % checks', passed;
END $$;
