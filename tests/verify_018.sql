-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 018.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 018 PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  a uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_empty uuid := gen_random_uuid();
  mess_draft uuid := gen_random_uuid(); mess_old uuid := gen_random_uuid();
  fn regprocedure := 'app.lookup_mess(text)'::regprocedure;
  full_plan jsonb; tiffin jsonb; draft_only jsonb; closed jsonb; rev2 jsonb; res jsonb; req jsonb;
  t text; msg text; missing text[] := '{}'; bad text[]; passed int := 0;
  look text := 'SELECT app.lookup_mess(%L)';
BEGIN
  -- Catalog checks
  IF NOT (SELECT prosecdef AND provolatile = 's' AND proconfig = ARRAY['search_path=""']
            FROM pg_proc WHERE oid = fn) THEN
    RAISE EXCEPTION 'FAIL: must be STABLE SECURITY DEFINER with an empty search_path';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) g
             WHERE x.oid = fn AND g.grantee NOT IN
                   (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
     OR NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: wrong grants';
  END IF;
  IF has_any_column_privilege('app_backend', 'app.meal_slots', 'SELECT')
     OR has_any_column_privilege('app_backend', 'app.join_requests', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL: a table read grant was added';
  END IF;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  passed := passed + 4;

  -- a owns every mess here; c is a customer.
  INSERT INTO auth.users (id) VALUES (a), (c);
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V18AAA', 'Lookup mess', 'published', now()),
    (mess_empty, 'V18EEE', 'Empty mess', 'published', now()),
    (mess_old, 'V18ZZZ', 'Old mess', 'published', now());
  INSERT INTO app.messes (id, code, name) VALUES (mess_draft, 'V18DDD', 'Draft mess');
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_draft, a), (mess_old, a);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);

  -- Full: revision 1 and 2 published, revision 3 a draft. Lookup must show revision 2.
  full_plan := app.create_plan(mess_a, 'Full', 'monthly_fixed', 300000, ARRAY['dinner', 'lunch'], 'key-plan-18a');
  PERFORM app.publish_plan_revision(mess_a, (full_plan->>'id')::uuid, (full_plan->'revision'->>'id')::uuid);
  rev2 := app.create_plan_revision(mess_a, (full_plan->>'id')::uuid, 'monthly_fixed', 320000,
                                   ARRAY['lunch', 'dinner'], 'key-rev-18b');
  PERFORM app.publish_plan_revision(mess_a, (full_plan->>'id')::uuid, (rev2->>'id')::uuid);
  PERFORM app.create_plan_revision(mess_a, (full_plan->>'id')::uuid, 'monthly_fixed', 999900,
                                   ARRAY['breakfast'], 'key-rev-18c');
  tiffin := app.create_plan(mess_a, 'Tiffin', 'per_tiffin', 7000, ARRAY['breakfast'], 'key-plan-18d');
  PERFORM app.publish_plan_revision(mess_a, (tiffin->>'id')::uuid, (tiffin->'revision'->>'id')::uuid);
  -- Never published, so never listed.
  draft_only := app.create_plan(mess_a, 'Secret draft', 'per_tiffin', 1, ARRAY['lunch'], 'key-plan-18e');
  -- Published, then switched off.
  closed := app.create_plan(mess_a, 'Closed', 'per_tiffin', 2, ARRAY['lunch'], 'key-plan-18f');
  PERFORM app.publish_plan_revision(mess_a, (closed->>'id')::uuid, (closed->'revision'->>'id')::uuid);

  RESET ROLE;
  UPDATE app.plans SET is_active = false WHERE id = (closed->>'id')::uuid;
  -- One transaction has one now(), so give the plans a clear order.
  UPDATE app.plans SET created_at = now() - interval '1 hour' WHERE id = (full_plan->>'id')::uuid;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_old;
  SET LOCAL ROLE app_backend;

  -- A customer gets exactly these fields: no owner, no draft, no old or inactive entry.
  PERFORM set_config('app.user_id', c::text, true);
  res := app.lookup_mess('V18AAA');
  IF res <> jsonb_build_object('id', mess_a, 'code', 'V18AAA', 'name', 'Lookup mess', 'plans', jsonb_build_array(
       jsonb_build_object('id', full_plan->>'id', 'name', 'Full', 'planRevisionId', rev2->>'id',
         'planType', 'monthly_fixed', 'pricePaise', 320000, 'mealSlots', jsonb_build_array('lunch', 'dinner')),
       jsonb_build_object('id', tiffin->>'id', 'name', 'Tiffin', 'planRevisionId', tiffin->'revision'->>'id',
         'planType', 'per_tiffin', 'pricePaise', 7000, 'mealSlots', jsonb_build_array('breakfast')))) THEN
    RAISE EXCEPTION 'FAIL: lookup %', res;
  END IF;
  IF app.lookup_mess('  v18aaa ') <> res THEN RAISE EXCEPTION 'FAIL: code is not normalised'; END IF;
  IF app.lookup_mess('V18EEE') <> jsonb_build_object('id', mess_empty, 'code', 'V18EEE', 'name', 'Empty mess',
       'plans', '[]'::jsonb) THEN
    RAISE EXCEPTION 'FAIL: mess without plans';
  END IF;
  -- The returned revision id is the one request_join accepts.
  req := app.request_join(res->>'code', (res->'plans'->0->>'planRevisionId')::uuid, 'key-join-18g');
  IF req->>'status' <> 'pending' OR req->'pricePaise' <> '320000'::jsonb THEN
    RAISE EXCEPTION 'FAIL: join with the looked up revision %', req;
  END IF;
  -- The owner can look up their own mess too.
  PERFORM set_config('app.user_id', a::text, true);
  IF app.lookup_mess('V18AAA') <> res THEN RAISE EXCEPTION 'FAIL: owner lookup'; END IF;
  passed := passed + 5;

  -- Unknown, draft and archived give one answer, to the owner as well.
  FOREACH t IN ARRAY ARRAY['V18NOPE', 'V18DDD', 'V18ZZZ'] LOOP
    FOREACH msg IN ARRAY ARRAY[a::text, c::text] LOOP
      PERFORM set_config('app.user_id', msg, true);
      BEGIN
        PERFORM app.lookup_mess(t);
        RAISE EXCEPTION 'FAIL: % was found', t;
      EXCEPTION WHEN no_data_found THEN
        missing := missing || SQLERRM;
        passed := passed + 1;
      END;
    END LOOP;
  END LOOP;
  IF (SELECT count(DISTINCT m) FROM unnest(missing) m) <> 1 THEN
    RAISE EXCEPTION 'FAIL: different not-found messages %', missing;
  END IF;
  passed := passed + 1;

  -- Refused: "SQLSTATE|user|statement"
  bad := ARRAY[
    '28000||' || format(look, 'V18AAA'),
    format('28000|%s|', gen_random_uuid()) || format(look, 'V18AAA'),
    format('22023|%s|', c) || format(look, NULL),
    format('22023|%s|', c) || format(look, '   '),
    format('22023|%s|', c) || format(look, repeat('A', 41)),
    format('42501|%s|', c) || 'SELECT id FROM app.meal_slots'];
  FOREACH t IN ARRAY bad LOOP
    PERFORM set_config('app.user_id', split_part(t, '|', 2), true);
    BEGIN
      EXECUTE split_part(t, '|', 3);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  RAISE EXCEPTION 'VERIFY 018 PASSED (rolled back): % checks', passed;
END $$;
