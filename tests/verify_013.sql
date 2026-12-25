-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 013.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 013 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_a2 uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  fns regprocedure[] := ARRAY[
    'app.update_plan_revision(uuid,uuid,uuid,text,bigint,text[])'::regprocedure,
    'app.create_plan_revision(uuid,uuid,text,bigint,text[],text)'::regprocedure];
  fn regprocedure; t text; bad text[]; new_call text; edit_call text;
  p1 jsonb; p2 jsonb; pb jsonb; edited jsonb; r2 jsonb; r3 jsonb; pub jsonb;
  plan1 uuid; rev1 uuid; plan2 uuid; rev2 uuid; plan_b uuid; rev_b uuid;
  n int; passed int := 0;
BEGIN
  -- Catalog checks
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
    IF has_function_privilege(t, 'private.plan_slot_ids(text,bigint,text[])', 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: % can execute a private helper', t;
    END IF;
  END LOOP;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;

  INSERT INTO auth.users (id) VALUES (a), (b);
  INSERT INTO app.messes (id, code, name) VALUES
    (mess_a, 'V13AAA', 'A'), (mess_a2, 'V13AA2', 'A2'), (mess_b, 'V13BBB', 'B');
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_a2, a), (mess_b, b);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  PERFORM set_config('app.user_id', b::text, true);
  pb := app.create_plan(mess_b, 'B', 'per_tiffin', 5000, ARRAY['lunch'], 'key-plan-b');
  plan_b := (pb->>'id')::uuid; rev_b := (pb->'revision'->>'id')::uuid;
  PERFORM set_config('app.user_id', a::text, true);
  p1 := app.create_plan(mess_a, 'One', 'monthly_fixed', 300000, ARRAY['lunch', 'dinner'], 'key-plan-1');
  p2 := app.create_plan(mess_a, 'Two', 'per_tiffin', 6000, ARRAY['lunch'], 'key-plan-2');
  plan1 := (p1->>'id')::uuid; rev1 := (p1->'revision'->>'id')::uuid;
  plan2 := (p2->>'id')::uuid; rev2 := (p2->'revision'->>'id')::uuid;

  -- No user
  PERFORM set_config('app.user_id', '', true);
  BEGIN
    PERFORM app.update_plan_revision(mess_a, plan1, rev1, 'per_tiffin', 1, ARRAY['lunch']);
    RAISE EXCEPTION 'FAIL: edited without a user';
  EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
  END;
  BEGIN
    PERFORM app.create_plan_revision(mess_a, plan1, 'per_tiffin', 1, ARRAY['lunch'], 'key-nouser');
    RAISE EXCEPTION 'FAIL: created without a user';
  EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
  END;
  PERFORM set_config('app.user_id', a::text, true);

  -- Edit a draft: type, price and slots, then the same edit again
  edited := app.update_plan_revision(mess_a, plan1, rev1, 'per_tiffin', 10000000, ARRAY['dinner', 'breakfast']);
  IF edited->>'id' <> rev1::text OR edited->>'revisionNo' <> '1' OR edited->>'planType' <> 'per_tiffin'
     OR edited->>'pricePaise' <> '10000000'
     OR edited->'mealSlots' <> '["breakfast","dinner"]'::jsonb OR edited->>'publishedAt' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: bad edit response %', edited;
  END IF;
  IF app.update_plan_revision(mess_a, plan1, rev1, 'per_tiffin', 10000000, ARRAY['breakfast', 'dinner']) <> edited THEN
    RAISE EXCEPTION 'FAIL: repeated edit differs';
  END IF;
  edited := app.update_plan_revision(mess_a, plan1, rev1, 'monthly_fixed', 1, ARRAY['breakfast', 'lunch', 'dinner']);
  IF edited->>'pricePaise' <> '1' OR jsonb_array_length(edited->'mealSlots') <> 3 THEN
    RAISE EXCEPTION 'FAIL: second edit %', edited;
  END IF;

  -- New revision, replay with the slots in another order, then another key.
  -- 014 allows one draft per plan, so publish the current draft before each new one.
  PERFORM app.publish_plan_revision(mess_a, plan1, rev1);
  r2 := app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['dinner', 'lunch'], 'key-rev-01');
  IF r2->>'revisionNo' <> '2' OR r2->>'pricePaise' <> '320000' OR r2->>'publishedAt' IS NOT NULL
     OR r2->'mealSlots' <> '["lunch","dinner"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: bad new revision %', r2;
  END IF;
  IF app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['lunch', 'dinner'], 'key-rev-01') <> r2 THEN
    RAISE EXCEPTION 'FAIL: replay differs';
  END IF;
  PERFORM app.publish_plan_revision(mess_a, plan1, (r2->>'id')::uuid);
  r3 := app.create_plan_revision(mess_a, plan1, 'per_tiffin', 7000, ARRAY['lunch'], 'key-rev-02');
  IF r3->>'revisionNo' <> '3' THEN RAISE EXCEPTION 'FAIL: revision number %', r3; END IF;

  new_call := 'SELECT app.create_plan_revision(%L, %L, %L, %s, %s, %L)';
  edit_call := 'SELECT app.update_plan_revision(%L, %L, %L, %L, %s, %s)';
  bad := ARRAY[
    'MM001|' || format(new_call, mess_a, plan1, 'monthly_fixed', 320001, 'ARRAY[''lunch'',''dinner'']', 'key-rev-01'),
    'MM001|' || format(new_call, mess_a, plan2, 'monthly_fixed', 320000, 'ARRAY[''lunch'',''dinner'']', 'key-rev-01'),
    '22023|' || format(new_call, mess_a, plan1, 'weekly', 1, 'ARRAY[''lunch'']', 'key-bad-01'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 0, 'ARRAY[''lunch'']', 'key-bad-02'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 10000001, 'ARRAY[''lunch'']', 'key-bad-03'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 'NULL', 'ARRAY[''lunch'']', 'key-bad-04'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 1, 'ARRAY[]::text[]', 'key-bad-05'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 1, 'ARRAY[''lunch'',''lunch'']', 'key-bad-06'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 1, 'ARRAY[''brunch'']', 'key-bad-07'),
    '22023|' || format(new_call, mess_a, plan1, 'per_tiffin', 1, 'ARRAY[''lunch'']', 'short'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'weekly', 1, 'ARRAY[''lunch'']'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'per_tiffin', 0, 'ARRAY[''lunch'']'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'per_tiffin', 10000001, 'ARRAY[''lunch'']'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'per_tiffin', 1, 'NULL'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'per_tiffin', 1, 'ARRAY[''lunch'',NULL]'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'per_tiffin', 1, 'ARRAY[''lunch'',''lunch'']'),
    '22023|' || format(edit_call, mess_a, plan1, rev1, 'per_tiffin', 1, 'ARRAY[ARRAY[''lunch'']]'),
    -- Another tenant, and wrong mess / plan / revision combinations
    'P0002|' || format(new_call, mess_b, plan_b, 'per_tiffin', 1, 'ARRAY[''lunch'']', 'key-bad-08'),
    'P0002|' || format(new_call, mess_a, plan_b, 'per_tiffin', 1, 'ARRAY[''lunch'']', 'key-bad-09'),
    'P0002|' || format(new_call, mess_a2, plan1, 'per_tiffin', 1, 'ARRAY[''lunch'']', 'key-bad-10'),
    'P0002|' || format(edit_call, mess_b, plan_b, rev_b, 'per_tiffin', 1, 'ARRAY[''lunch'']'),
    'P0002|' || format(edit_call, mess_a, plan_b, rev_b, 'per_tiffin', 1, 'ARRAY[''lunch'']'),
    'P0002|' || format(edit_call, mess_a, plan1, rev_b, 'per_tiffin', 1, 'ARRAY[''lunch'']'),
    'P0002|' || format(edit_call, mess_a, plan1, rev2, 'per_tiffin', 1, 'ARRAY[''lunch'']'),
    'P0002|' || format(edit_call, mess_a2, plan1, rev1, 'per_tiffin', 1, 'ARRAY[''lunch'']'),
    '42501|' || format('UPDATE app.plan_revisions SET per_tiffin_fee_paise = 1 WHERE id = %L', rev1),
    '42501|' || format('INSERT INTO app.plan_meal_slots VALUES (%L, %L, 1)', rev2, mess_a),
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

  -- RLS: A sees 2 plans and 4 revisions; B sees only its own
  IF (SELECT count(*) FROM app.plans) <> 2 OR (SELECT count(*) FROM app.plan_revisions) <> 4 THEN
    RAISE EXCEPTION 'FAIL: owner A visibility';
  END IF;
  PERFORM set_config('app.user_id', b::text, true);
  IF (SELECT count(*) FROM app.plan_revisions) <> 1 OR (SELECT count(*) FROM app.plan_meal_slots) <> 1 THEN
    RAISE EXCEPTION 'FAIL: another tenant sees revisions';
  END IF;
  passed := passed + 1;
  PERFORM set_config('app.user_id', a::text, true);

  -- Published revisions are immutable
  pub := app.publish_plan_revision(mess_a, plan1, rev1);
  BEGIN
    PERFORM app.update_plan_revision(mess_a, plan1, rev1, 'per_tiffin', 2, ARRAY['lunch']);
    RAISE EXCEPTION 'FAIL: edited a published revision';
  EXCEPTION WHEN SQLSTATE 'MM004' THEN passed := passed + 1;
  END;
  -- Even an edit that changes nothing is refused
  BEGIN
    PERFORM app.update_plan_revision(mess_a, plan1, rev1, 'monthly_fixed', 1, ARRAY['breakfast', 'lunch', 'dinner']);
    RAISE EXCEPTION 'FAIL: same-value edit of a published revision';
  EXCEPTION WHEN SQLSTATE 'MM004' THEN passed := passed + 1;
  END;
  RESET ROLE;
  BEGIN
    UPDATE app.plan_revisions SET monthly_fee_paise = 2 WHERE id = rev1;
    RAISE EXCEPTION 'FAIL: table owner changed a published revision';
  EXCEPTION WHEN restrict_violation THEN passed := passed + 1;
  END;
  IF (SELECT monthly_fee_paise FROM app.plan_revisions WHERE id = rev1) <> 1 THEN
    RAISE EXCEPTION 'FAIL: published price changed';
  END IF;

  -- Archived mess: no new writes, but a replay still answers
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  BEGIN
    PERFORM app.create_plan_revision(mess_a, plan1, 'per_tiffin', 1, ARRAY['lunch'], 'key-arch-1');
    RAISE EXCEPTION 'FAIL: created in an archived mess';
  EXCEPTION WHEN SQLSTATE 'MM002' THEN passed := passed + 1;
  END;
  BEGIN
    PERFORM app.update_plan_revision(mess_a, plan2, rev2, 'per_tiffin', 1, ARRAY['lunch']);
    RAISE EXCEPTION 'FAIL: edited in an archived mess';
  EXCEPTION WHEN SQLSTATE 'MM002' THEN passed := passed + 1;
  END;
  IF app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['lunch', 'dinner'], 'key-rev-01') <> r2 THEN
    RAISE EXCEPTION 'FAIL: replay in an archived mess';
  END IF;
  passed := passed + 1;

  -- A revoked owner gets nothing, not even a replay
  RESET ROLE;
  UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = mess_a AND user_id = a;
  SET LOCAL ROLE app_backend;
  BEGIN
    PERFORM app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['lunch', 'dinner'], 'key-rev-01');
    RAISE EXCEPTION 'FAIL: revoked owner got a replay';
  EXCEPTION WHEN no_data_found THEN passed := passed + 1;
  END;

  -- Audit events: two real edits and two new revisions; replays and failures wrote nothing
  RESET ROLE;
  IF (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND actor_user_id = a
        AND action = 'plan.revision_updated' AND entity_type = 'plan_revision' AND entity_id = rev1) <> 2
     OR (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND actor_user_id = a
        AND action = 'plan.revision_created' AND entity_type = 'plan_revision'
        AND entity_id IN ((r2->>'id')::uuid, (r3->>'id')::uuid)) <> 2 THEN
    RAISE EXCEPTION 'FAIL: audit events';
  END IF;
  passed := passed + 1;
  SELECT (SELECT count(*) FROM app.plan_revisions WHERE mess_id = mess_a) * 10000
       + (SELECT count(*) FROM app.idempotency_records WHERE mess_id = mess_a) * 100
       + (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a) INTO n;
  -- 4 revisions; 2 plan keys + 2 revision keys; 2 created plans, 2 edits, 2 revisions, 2 publishes
  IF n <> 40408 THEN RAISE EXCEPTION 'FAIL: unexpected rows (%)', n; END IF;

  RAISE EXCEPTION 'VERIFY 013 PASSED (rolled back): % checks', passed;
END $$;
