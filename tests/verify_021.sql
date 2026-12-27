-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 021.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 021 PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  c uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  list_fn regprocedure := 'app.list_mess_members(uuid,text,integer,uuid)'::regprocedure;
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  p jsonb; res jsonb; sub jsonb; t text; bad text[]; missing text[] := '{}'; passed int := 0;
  rq_c uuid; rq_d uuid; rq_cb uuid; m_c uuid; m_d uuid; m_cb uuid;
  lst text := 'SELECT app.list_mess_members(%L, %L, %L, %L)';
BEGIN
  -- Catalog checks
  IF NOT (SELECT prosecdef AND provolatile = 's' AND proconfig = ARRAY['search_path=""']
            FROM pg_proc WHERE oid = list_fn) THEN
    RAISE EXCEPTION 'FAIL: must be STABLE SECURITY DEFINER with an empty search_path';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) g
             WHERE x.oid = list_fn AND g.grantee NOT IN
                   (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
     OR NOT has_function_privilege('app_backend', list_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: wrong grants on %', list_fn;
  END IF;
  IF has_function_privilege('app_backend', 'private.member_subscriptions_json(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run the helper';
  END IF;
  IF has_any_column_privilege('app_backend', 'app.plan_subscriptions', 'SELECT')
     OR has_any_column_privilege('app_backend', 'app.plan_subscription_slots', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL: app_backend can read subscriptions';
  END IF;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  passed := passed + 5;

  -- a and b own one published mess each; c joins both, d joins A.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d);
  UPDATE app.user_profiles SET display_name = 'Cust C' WHERE user_id = c;
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V21AAA', 'A', 'published', now()), (mess_b, 'V21BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  PERFORM set_config('app.user_id', a::text, true);
  IF app.list_mess_members(mess_a, NULL, 100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: not empty';
  END IF;
  p := app.create_plan(mess_a, 'Full', 'per_tiffin', 7000, ARRAY['dinner', 'lunch'], 'key-plan-21a');
  PERFORM app.publish_plan_revision(mess_a, (p->>'id')::uuid, (p->'revision'->>'id')::uuid);
  PERFORM set_config('app.user_id', c::text, true);
  rq_c := (app.request_join('V21AAA', (p->'revision'->>'id')::uuid, 'key-join-21c')->>'id')::uuid;
  PERFORM set_config('app.user_id', d::text, true);
  rq_d := (app.request_join('V21AAA', (p->'revision'->>'id')::uuid, 'key-join-21d')->>'id')::uuid;
  PERFORM set_config('app.user_id', a::text, true);
  m_c := (app.approve_join_request(mess_a, rq_c, 'key-approve-21c')->>'membershipId')::uuid;
  m_d := (app.approve_join_request(mess_a, rq_d, 'key-approve-21d')->>'membershipId')::uuid;
  PERFORM set_config('app.user_id', b::text, true);
  p := app.create_plan(mess_b, 'Lunch', 'monthly_fixed', 300000, ARRAY['lunch'], 'key-plan-21b');
  PERFORM app.publish_plan_revision(mess_b, (p->>'id')::uuid, (p->'revision'->>'id')::uuid);
  PERFORM set_config('app.user_id', c::text, true);
  rq_cb := (app.request_join('V21BBB', (p->'revision'->>'id')::uuid, 'key-join-21cb')->>'id')::uuid;
  PERFORM set_config('app.user_id', b::text, true);
  m_cb := (app.approve_join_request(mess_b, rq_cb, 'key-approve-21cb')->>'membershipId')::uuid;

  -- One transaction has one now(), so give the rows a clear order.
  RESET ROLE;
  UPDATE app.memberships SET created_at = now() - interval '1 hour' WHERE id = m_c;
  SET LOCAL ROLE app_backend;

  -- Owner: own mess only, newest first, exact keys, no user id
  PERFORM set_config('app.user_id', a::text, true);
  res := app.list_mess_members(mess_a, NULL, 100, NULL);
  IF jsonb_array_length(res) <> 2 OR res->0->>'membershipId' <> m_d::text
     OR res->1->>'membershipId' <> m_c::text OR res->1->>'displayName' <> 'Cust C'
     OR res->1->>'status' <> 'active' OR res->1->>'joinedAt' IS NULL THEN
    RAISE EXCEPTION 'FAIL: owner list %', res;
  END IF;
  sub := res->1->'subscriptions'->0;
  IF jsonb_array_length(res->1->'subscriptions') <> 1 OR sub->>'planName' <> 'Full'
     OR sub->>'planType' <> 'per_tiffin' OR sub->'mealSlots' <> '["lunch","dinner"]'::jsonb
     OR sub->>'status' <> 'active' OR sub->>'startDate' <> to_char(today, 'YYYY-MM-DD')
     OR sub->>'endDate' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: subscription %', sub;
  END IF;
  IF (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(res->1) k)
       <> ARRAY['displayName', 'joinedAt', 'membershipId', 'status', 'subscriptions']
     OR (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(sub) k) <> ARRAY[
       'endDate', 'mealSlots', 'planId', 'planName', 'planRevisionId', 'planType', 'startDate',
       'status', 'subscriptionId']
     OR res::text LIKE '%' || c::text || '%' OR res::text LIKE '%' || d::text || '%' THEN
    RAISE EXCEPTION 'FAIL: owner fields %', res->1;
  END IF;
  -- The listed subscription id is accepted by the tiffin write.
  PERFORM app.record_tiffin(mess_a, (sub->>'subscriptionId')::uuid, today, 'lunch', false, 'v21-key-tiffin');
  passed := passed + 4;

  -- Paging and status filter
  IF jsonb_array_length(app.list_mess_members(mess_a, NULL, 1, NULL)) <> 1
     OR app.list_mess_members(mess_a, NULL, 1, m_d)->0->>'membershipId' <> m_c::text
     OR app.list_mess_members(mess_a, NULL, 1, m_c) <> '[]'::jsonb
     OR jsonb_array_length(app.list_mess_members(mess_a, 'active', 100, NULL)) <> 2
     OR app.list_mess_members(mess_a, 'left', 100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: paging or filter';
  END IF;
  passed := passed + 5;

  -- Refused: "SQLSTATE|user|statement"
  bad := ARRAY[
    '28000||' || format(lst, mess_a, NULL, 10, NULL),
    format('P0002|%s|', b) || format(lst, mess_a, NULL, 10, NULL),
    format('P0002|%s|', c) || format(lst, mess_a, NULL, 10, NULL),
    format('P0002|%s|', gen_random_uuid()) || format(lst, mess_a, NULL, 10, NULL),
    format('P0002|%s|', a) || format(lst, mess_b, NULL, 10, NULL),
    format('P0002|%s|', a) || format(lst, NULL, NULL, 10, NULL),
    format('P0002|%s|', a) || format(lst, gen_random_uuid(), NULL, 10, NULL),
    format('P0002|%s|', c) || format(lst, mess_a, 'all', 0, NULL),
    format('22023|%s|', a) || format(lst, mess_a, 'all', 10, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, 0, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, 101, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, NULL, NULL),
    format('22023|%s|', a) || format(lst, mess_a, NULL, 10, m_cb),
    format('42501|%s|', a) || 'SELECT id FROM app.plan_subscriptions'];
  FOREACH t IN ARRAY bad LOOP
    PERFORM set_config('app.user_id', split_part(t, '|', 2), true);
    BEGIN
      EXECUTE split_part(t, '|', 3);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      IF SQLSTATE = 'P0002' THEN missing := missing || SQLERRM; END IF;
      passed := passed + 1;
    END;
  END LOOP;
  IF (SELECT count(DISTINCT m) FROM unnest(missing) m) <> 1 THEN
    RAISE EXCEPTION 'FAIL: different not-found messages %', missing;
  END IF;

  -- An ended subscription is not listed; its member still is.
  RESET ROLE;
  UPDATE app.plan_subscription_slots SET is_active = false, released_at = now() WHERE membership_id = m_c
    AND mess_id = mess_a;
  UPDATE app.plan_subscriptions SET status = 'ended', ended_at = now() WHERE membership_id = m_c
    AND mess_id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  res := app.list_mess_members(mess_a, NULL, 100, NULL);
  IF res->1->>'membershipId' <> m_c::text OR res->1->'subscriptions' <> '[]'::jsonb
     OR jsonb_array_length(res->0->'subscriptions') <> 1 THEN
    RAISE EXCEPTION 'FAIL: ended subscription %', res;
  END IF;
  passed := passed + 1;

  -- An archived mess can still be read; a revoked owner reads nothing.
  RESET ROLE;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  IF jsonb_array_length(app.list_mess_members(mess_a, NULL, 100, NULL)) <> 2 THEN
    RAISE EXCEPTION 'FAIL: archived read';
  END IF;
  passed := passed + 1;
  RESET ROLE;
  UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = mess_a AND user_id = a;
  SET LOCAL ROLE app_backend;
  BEGIN
    PERFORM app.list_mess_members(mess_a, NULL, 10, NULL);
    RAISE EXCEPTION 'FAIL: revoked owner';
  EXCEPTION WHEN no_data_found THEN passed := passed + 1;
  END;

  RAISE EXCEPTION 'VERIFY 021 PASSED (rolled back): % checks', passed;
END $$;
