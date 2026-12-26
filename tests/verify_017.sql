-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 017.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 017 PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  c uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  owner_fn regprocedure := 'app.list_mess_join_requests(uuid,text,integer,uuid)'::regprocedure;
  mine_fn regprocedure := 'app.list_my_join_requests(integer,uuid)'::regprocedure;
  fn regprocedure; p jsonb; res jsonb; page jsonb; t text; bad text[]; n int; passed int := 0;
  rq_c uuid; rq_d uuid; rq_cb uuid;
  lst text := 'SELECT app.list_mess_join_requests(%L, %L, %L, %L)';
  mine text := 'SELECT app.list_my_join_requests(%L, %L)';
BEGIN
  -- Catalog checks
  FOREACH fn IN ARRAY ARRAY[owner_fn, mine_fn] LOOP
    IF NOT (SELECT prosecdef AND provolatile = 's' AND proconfig = ARRAY['search_path=""']
              FROM pg_proc WHERE oid = fn) THEN
      RAISE EXCEPTION 'FAIL: % must be STABLE SECURITY DEFINER with an empty search_path', fn;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) g
               WHERE x.oid = fn AND g.grantee NOT IN
                     (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
       OR NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: wrong grants on %', fn;
    END IF;
    passed := passed + 2;
  END LOOP;
  IF has_function_privilege('app_backend', 'private.join_request_json(app.join_requests)', 'EXECUTE')
     OR has_function_privilege('app_backend', 'private.join_status(text,timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run a helper';
  END IF;
  IF has_any_column_privilege('app_backend', 'app.join_requests', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL: app_backend can read join_requests';
  END IF;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  passed := passed + 3;

  -- a and b own one published mess each; c and d are customers.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d);
  UPDATE app.user_profiles SET display_name = 'Cust C' WHERE user_id = c;
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V17AAA', 'A', 'published', now()), (mess_b, 'V17BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  PERFORM set_config('app.user_id', a::text, true);
  IF app.list_mess_join_requests(mess_a, NULL, 100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: not empty';
  END IF;
  p := app.create_plan(mess_a, 'Full', 'monthly_fixed', 300000, ARRAY['dinner', 'lunch'], 'key-plan-17a');
  PERFORM app.publish_plan_revision(mess_a, (p->>'id')::uuid, (p->'revision'->>'id')::uuid);
  PERFORM set_config('app.user_id', c::text, true);
  rq_c := (app.request_join('V17AAA', (p->'revision'->>'id')::uuid, 'key-join-17c')->>'id')::uuid;
  PERFORM set_config('app.user_id', d::text, true);
  rq_d := (app.request_join('V17AAA', (p->'revision'->>'id')::uuid, 'key-join-17d')->>'id')::uuid;
  PERFORM set_config('app.user_id', b::text, true);
  p := app.create_plan(mess_b, 'Lunch', 'per_tiffin', 7000, ARRAY['lunch'], 'key-plan-17b');
  PERFORM app.publish_plan_revision(mess_b, (p->>'id')::uuid, (p->'revision'->>'id')::uuid);
  PERFORM set_config('app.user_id', c::text, true);
  rq_cb := (app.request_join('V17BBB', (p->'revision'->>'id')::uuid, 'key-join-17cb')->>'id')::uuid;

  -- One transaction has one now(), so give the rows a clear order.
  RESET ROLE;
  UPDATE app.join_requests SET created_at = now() - interval '2 hours' WHERE id = rq_c;
  UPDATE app.join_requests SET created_at = now() - interval '1 hour' WHERE id = rq_d;
  SET LOCAL ROLE app_backend;

  -- Owner: own mess only, newest first, exact keys, no user id or contact detail
  PERFORM set_config('app.user_id', a::text, true);
  res := app.list_mess_join_requests(mess_a, NULL, 100, NULL);
  IF jsonb_array_length(res) <> 2 OR res->0->>'id' <> rq_d::text OR res->1->>'id' <> rq_c::text
     OR res->1->>'customerName' <> 'Cust C' OR res->1->>'status' <> 'pending'
     OR res->1->>'planName' <> 'Full' OR res->1->'pricePaise' <> '300000'::jsonb
     OR res->1->'mealSlots' <> '["lunch","dinner"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: owner list %', res;
  END IF;
  IF (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(res->1) k) <> ARRAY[
       'acceptedPricePaise', 'createdAt', 'customerName', 'decidedAt', 'expiresAt', 'id', 'mealSlots',
       'planId', 'planName', 'planRevisionId', 'planType', 'pricePaise', 'status']
     OR res::text LIKE '%' || c::text || '%' THEN
    RAISE EXCEPTION 'FAIL: owner fields %', res->1;
  END IF;
  passed := passed + 3;

  -- Paging
  page := app.list_mess_join_requests(mess_a, NULL, 1, NULL);
  IF jsonb_array_length(page) <> 1 OR page->0->>'id' <> rq_d::text
     OR app.list_mess_join_requests(mess_a, NULL, 1, rq_d)->0->>'id' <> rq_c::text
     OR app.list_mess_join_requests(mess_a, NULL, 1, rq_c) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: owner paging';
  END IF;
  passed := passed + 3;

  -- Customer: own requests in every mess, nobody else's
  PERFORM set_config('app.user_id', c::text, true);
  res := app.list_my_join_requests(100, NULL);
  IF jsonb_array_length(res) <> 2 OR res->0->>'id' <> rq_cb::text OR res->1->>'id' <> rq_c::text
     OR res->0->>'messCode' <> 'V17BBB' OR res->1->>'messName' <> 'A' OR res->0 ? 'customerName' THEN
    RAISE EXCEPTION 'FAIL: customer list %', res;
  END IF;
  IF app.list_my_join_requests(1, rq_cb)->0->>'id' <> rq_c::text THEN
    RAISE EXCEPTION 'FAIL: customer paging';
  END IF;
  PERFORM set_config('app.user_id', a::text, true);
  IF app.list_my_join_requests(100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: an owner sees requests as a customer';
  END IF;
  passed := passed + 3;

  -- Refused: "SQLSTATE|user|statement"
  bad := ARRAY[
    '28000||' || format(lst, mess_a, NULL, 10, NULL),
    '28000||' || format(mine, 10, NULL),
    format('28000|%s|', gen_random_uuid()) || format(mine, 10, NULL),
    format('P0002|%s|', b) || format(lst, mess_a, NULL, 10, NULL),
    format('P0002|%s|', c) || format(lst, mess_a, NULL, 10, NULL),
    format('P0002|%s|', a) || format(lst, mess_b, NULL, 10, NULL),
    format('P0002|%s|', a) || format(lst, NULL, NULL, 10, NULL),
    format('P0002|%s|', a) || format(lst, gen_random_uuid(), NULL, 10, NULL),
    format('22023|%s|', a) || format(lst, mess_a, 'all', 10, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, 0, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, 101, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, NULL, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, 10, rq_cb),
    format('22023|%s|', c) || format(mine, 0, NULL),
    format('22023|%s|', c) || format(mine, 10, rq_d),
    format('42501|%s|', a) || 'SELECT id FROM app.join_requests'];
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

  -- A request past its expiry reads as expired and the stored row does not change.
  RESET ROLE;
  UPDATE app.join_requests SET expires_at = now() WHERE id = rq_c;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  res := app.list_mess_join_requests(mess_a, 'expired', 100, NULL);
  page := app.list_mess_join_requests(mess_a, 'pending', 100, NULL);
  IF jsonb_array_length(res) <> 1 OR res->0->>'id' <> rq_c::text OR res->0->>'status' <> 'expired'
     OR jsonb_array_length(page) <> 1 OR page->0->>'id' <> rq_d::text THEN
    RAISE EXCEPTION 'FAIL: expiry filter % %', res, page;
  END IF;
  -- A decided request shows its decision.
  PERFORM app.approve_join_request(mess_a, rq_d, 'key-approve-17');
  res := app.list_mess_join_requests(mess_a, 'approved', 100, NULL);
  IF jsonb_array_length(res) <> 1 OR res->0->'acceptedPricePaise' <> '300000'::jsonb
     OR res->0->>'decidedAt' IS NULL THEN
    RAISE EXCEPTION 'FAIL: approved list %', res;
  END IF;
  RESET ROLE;
  SELECT count(*) INTO n FROM app.join_requests WHERE id = rq_c AND status = 'pending';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL: a read changed a row'; END IF;
  passed := passed + 4;

  -- A revoked owner reads nothing.
  UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = mess_a AND user_id = a;
  SET LOCAL ROLE app_backend;
  BEGIN
    PERFORM app.list_mess_join_requests(mess_a, NULL, 10, NULL);
    RAISE EXCEPTION 'FAIL: revoked owner';
  EXCEPTION WHEN no_data_found THEN passed := passed + 1;
  END;

  RAISE EXCEPTION 'VERIFY 017 PASSED (rolled back): % checks', passed;
END $$;
