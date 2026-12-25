-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 015.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 015 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  c uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  mess_d uuid := gen_random_uuid(); mess_x uuid := gen_random_uuid();
  fns regprocedure[] := ARRAY[
    'app.request_join(text,uuid,text)'::regprocedure,
    'app.approve_join_request(uuid,uuid,text)'::regprocedure,
    'app.reject_join_request(uuid,uuid,text)'::regprocedure];
  fn regprocedure; t text; bad text[];
  p jsonb; req jsonb; res jsonb; res2 jsonb; rq uuid; rq2 uuid; mem uuid; bill record; tiny record;
  -- plans of mess A: monthly (lunch), per-tiffin (dinner), overlap (lunch+dinner), tiny (breakfast)
  pm uuid; rm uuid; pt uuid; rt uuid; po uuid; ro uuid; py uuid; ry uuid;
  rb uuid; rd uuid; rx uuid; r_draft uuid; r_new uuid; r_newer uuid;
  n int; passed int := 0;
  join_call text := 'SELECT app.request_join(%L, %L, %L)';
  ok_call text := 'SELECT app.approve_join_request(%L, %L, %L)';
  no_call text := 'SELECT app.reject_join_request(%L, %L, %L)';
BEGIN
  -- Catalog checks
  FOREACH fn IN ARRAY fns LOOP
    IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
      RAISE EXCEPTION 'FAIL: % must be SECURITY DEFINER with an empty search_path', fn;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) g
               WHERE x.oid = fn AND g.grantee NOT IN
                     (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
       OR NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: wrong grants on %', fn;
    END IF;
    passed := passed + 1;
  END LOOP;
  FOREACH t IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
    IF has_function_privilege(t, 'private.monthly_prorata(bigint,timestamptz)', 'EXECUTE')
       OR has_function_privilege(t, 'private.revision_slot_ids(uuid,uuid)', 'EXECUTE')
       OR has_function_privilege(t, 'private.slots_taken(uuid,uuid,smallint[])', 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: % can execute a private helper', t;
    END IF;
  END LOOP;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  passed := passed + 1;

  -- Pro-rata: "fee|instant|period|days|total|amount"
  FOREACH t IN ARRAY ARRAY[
    '310000|2026-12-01 12:00+05:30|2026-12-01|31|31|310000',
    '310000|2026-12-31 12:00+05:30|2026-12-01|1|31|10000',
    '300000|2026-12-22 12:00+05:30|2026-12-01|10|31|96774',
    '310000|2026-12-31 18:29:59+00|2026-12-01|1|31|10000',   -- 23:59:59 IST
    '310000|2026-12-31 18:30:00+00|2027-01-01|31|31|310000', -- 00:00 IST, next year
    '280000|2027-02-15 12:00+05:30|2027-02-01|14|28|140000',
    '290000|2028-02-29 12:00+05:30|2028-02-01|1|29|10000',
    '15|2027-04-30 12:00+05:30|2027-04-01|1|30|1',           -- 0.5 goes up
    '75|2027-04-30 12:00+05:30|2027-04-01|1|30|3',           -- 2.5 goes up, not to even
    '1|2026-12-31 12:00+05:30|2026-12-01|1|31|0'] LOOP
    SELECT * INTO bill FROM private.monthly_prorata(split_part(t, '|', 1)::bigint, split_part(t, '|', 2)::timestamptz);
    IF format('%s|%s|%s|%s', bill.billing_period, bill.days_billed, bill.total_days, bill.amount_paise)
       <> format('%s|%s|%s|%s', split_part(t, '|', 3), split_part(t, '|', 4), split_part(t, '|', 5), split_part(t, '|', 6)) THEN
      RAISE EXCEPTION 'FAIL: pro-rata % gave %', t, bill;
    END IF;
    passed := passed + 1;
  END LOOP;

  -- Setup. a owns A, D (draft) and X (archived); b owns B; c and d are customers.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d);
  INSERT INTO app.messes (id, code, name, status, published_at, archived_at) VALUES
    (mess_a, 'V15AAA', 'A', 'published', now(), NULL),
    (mess_b, 'V15BBB', 'B', 'published', now(), NULL),
    (mess_d, 'V15DDD', 'D', 'draft', NULL, NULL),
    (mess_x, 'V15XXX', 'X', 'archived', now(), now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b), (mess_d, a), (mess_x, a);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  -- now() is fixed for the transaction, so these match what approval computes.
  SELECT * INTO bill FROM private.monthly_prorata(310000, now());
  SELECT * INTO tiny FROM private.monthly_prorata(1, now());
  SET LOCAL ROLE app_backend;

  PERFORM set_config('app.user_id', a::text, true);
  p := app.create_plan(mess_a, 'Monthly', 'monthly_fixed', 310000, ARRAY['lunch'], 'key-pm-15');
  pm := (p->>'id')::uuid; rm := (p->'revision'->>'id')::uuid;
  p := app.create_plan(mess_a, 'Tiffin', 'per_tiffin', 6000, ARRAY['dinner'], 'key-pt-15');
  pt := (p->>'id')::uuid; rt := (p->'revision'->>'id')::uuid;
  p := app.create_plan(mess_a, 'Both', 'monthly_fixed', 500000, ARRAY['lunch', 'dinner'], 'key-po-15');
  po := (p->>'id')::uuid; ro := (p->'revision'->>'id')::uuid;
  p := app.create_plan(mess_a, 'Tiny', 'monthly_fixed', 1, ARRAY['breakfast'], 'key-py-15');
  py := (p->>'id')::uuid; ry := (p->'revision'->>'id')::uuid;
  PERFORM app.publish_plan_revision(mess_a, pm, rm);
  PERFORM app.publish_plan_revision(mess_a, pt, rt);
  PERFORM app.publish_plan_revision(mess_a, po, ro);
  PERFORM app.publish_plan_revision(mess_a, py, ry);
  r_draft := (app.create_plan_revision(mess_a, pm, 'monthly_fixed', 310000, ARRAY['lunch'], 'key-dr-15')->>'id')::uuid;
  p := app.create_plan(mess_d, 'D', 'per_tiffin', 6000, ARRAY['lunch'], 'key-d-15');
  rd := (p->'revision'->>'id')::uuid;
  PERFORM app.publish_plan_revision(mess_d, (p->>'id')::uuid, rd);
  PERFORM set_config('app.user_id', b::text, true);
  p := app.create_plan(mess_b, 'B', 'per_tiffin', 6000, ARRAY['lunch'], 'key-b-15');
  rb := (p->'revision'->>'id')::uuid;
  PERFORM app.publish_plan_revision(mess_b, (p->>'id')::uuid, rb);

  -- Refused join requests: "SQLSTATE|user|statement"
  bad := ARRAY[
    '28000||' || format(join_call, 'V15AAA', rm, 'key-bad-01'),
    format('22023|%s|', c) || format(join_call, 'V15AAA', rm, 'short'),
    format('22023|%s|', c) || format(join_call, '  ', rm, 'key-bad-02'),
    format('22023|%s|', c) || format(join_call, 'V15AAA', NULL, 'key-bad-03'),
    format('P0002|%s|', c) || format(join_call, 'NOPE99', rm, 'key-bad-04'),
    format('P0002|%s|', c) || format(join_call, 'V15DDD', rd, 'key-bad-05'),
    format('P0002|%s|', c) || format(join_call, 'V15XXX', rm, 'key-bad-06'),
    format('P0002|%s|', c) || format(join_call, 'V15AAA', rb, 'key-bad-07'),
    format('P0002|%s|', c) || format(join_call, 'V15AAA', r_draft, 'key-bad-08'),
    format('MM007|%s|', a) || format(join_call, 'V15AAA', rm, 'key-bad-09')];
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

  -- Request, replay, key reuse, duplicate
  PERFORM set_config('app.user_id', c::text, true);
  req := app.request_join(' v15aaa ', rm, 'key-join-01');
  rq := (req->>'id')::uuid;
  IF req->>'status' <> 'pending' OR req->>'pricePaise' <> '310000' OR req->>'messId' <> mess_a::text
     OR (req->>'expiresAt')::timestamptz <> now() + interval '7 days' THEN
    RAISE EXCEPTION 'FAIL: bad request %', req;
  END IF;
  IF app.request_join('V15AAA', rm, 'key-join-01') <> req THEN RAISE EXCEPTION 'FAIL: replay differs'; END IF;
  -- A second plan with overlapping slots may be requested; only one can be approved.
  rq2 := (app.request_join('V15AAA', ro, 'key-join-02')->>'id')::uuid;
  passed := passed + 2;

  -- Nobody but the owner of that mess can decide
  bad := ARRAY[
    format('MM001|%s|', c) || format(join_call, 'V15AAA', rt, 'key-join-01'),
    format('MM010|%s|', c) || format(join_call, 'V15AAA', rm, 'key-join-03'),
    format('P0002|%s|', c) || format(ok_call, mess_a, rq, 'key-bad-10'),
    format('P0002|%s|', c) || format(no_call, mess_a, rq, 'key-bad-11'),
    format('P0002|%s|', b) || format(ok_call, mess_a, rq, 'key-bad-12'),
    format('P0002|%s|', b) || format(ok_call, mess_b, rq, 'key-bad-13'),
    format('P0002|%s|', b) || format(no_call, mess_b, rq, 'key-bad-14'),
    '28000||' || format(ok_call, mess_a, rq, 'key-bad-15'),
    format('22023|%s|', a) || format(ok_call, mess_a, rq, 'short'),
    format('22023|%s|', a) || format(no_call, mess_a, NULL, 'key-bad-16')];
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

  -- Monthly-Fixed approval, replay
  PERFORM set_config('app.user_id', a::text, true);
  res := app.approve_join_request(mess_a, rq, 'key-ok-01');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;  -- runs the charge_details check
  mem := (res->>'membershipId')::uuid;
  IF res->>'status' <> 'approved' OR res->>'pricePaise' <> '310000'
     OR (res->'charge'->>'amountPaise')::bigint <> bill.amount_paise
     OR (res->'charge'->>'daysBilled')::int <> bill.days_billed
     OR (res->'charge'->>'billingPeriod')::date <> bill.billing_period THEN
    RAISE EXCEPTION 'FAIL: bad approval % (expected %)', res, bill;
  END IF;
  IF app.approve_join_request(mess_a, rq, 'key-ok-01') <> res THEN RAISE EXCEPTION 'FAIL: approve replay differs'; END IF;
  RESET ROLE;
  IF NOT EXISTS (SELECT 1 FROM app.ledger_entries e JOIN app.charge_details x ON x.ledger_entry_id = e.id
        WHERE e.membership_id = mem AND e.mess_id = mess_a AND e.amount_paise = bill.amount_paise
          AND e.created_by_user_id = a AND x.monthly_fee_paise = 310000
          AND x.days_billed = bill.days_billed AND x.total_days_in_month = bill.total_days)
     OR NOT EXISTS (SELECT 1 FROM app.memberships WHERE id = mem AND customer_user_id = c
          AND status = 'active' AND joined_at = now())
     OR NOT EXISTS (SELECT 1 FROM app.join_requests WHERE id = rq AND status = 'approved'
          AND membership_id = mem AND accepted_price_paise = 310000 AND decided_at = now())
     OR (SELECT array_agg(meal_slot_id) FROM app.plan_subscription_slots
          WHERE membership_id = mem AND is_active) <> ARRAY[2]::smallint[] THEN
    RAISE EXCEPTION 'FAIL: approval rows';
  END IF;
  passed := passed + 3;
  SET LOCAL ROLE app_backend;

  -- Decided requests, key reuse, overlap at approval and at request
  bad := ARRAY[
    format('MM011|%s|', a) || format(ok_call, mess_a, rq, 'key-ok-02'),
    format('MM011|%s|', a) || format(no_call, mess_a, rq, 'key-no-01'),
    format('MM001|%s|', a) || format(ok_call, mess_a, rq2, 'key-ok-01'),
    format('MM009|%s|', a) || format(ok_call, mess_a, rq2, 'key-ok-03'),
    format('MM009|%s|', c) || format(join_call, 'V15AAA', rm, 'key-join-04')];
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

  -- Reject, replay; then the customer may ask again
  PERFORM set_config('app.user_id', a::text, true);
  res := app.reject_join_request(mess_a, rq2, 'key-no-02');
  IF res->>'status' <> 'rejected' OR app.reject_join_request(mess_a, rq2, 'key-no-02') <> res THEN
    RAISE EXCEPTION 'FAIL: reject %', res;
  END IF;
  passed := passed + 1;

  -- Per-Tiffin on other slots: same membership, no charge
  PERFORM set_config('app.user_id', c::text, true);
  rq := (app.request_join('V15AAA', rt, 'key-join-05')->>'id')::uuid;
  PERFORM set_config('app.user_id', a::text, true);
  res := app.approve_join_request(mess_a, rq, 'key-ok-04');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF res->>'membershipId' <> mem::text OR res->>'charge' IS NOT NULL OR res->>'pricePaise' <> '6000' THEN
    RAISE EXCEPTION 'FAIL: per-tiffin approval %', res;
  END IF;
  passed := passed + 1;

  -- A share of 0 paise posts no ledger row (depends on the day of the month)
  PERFORM set_config('app.user_id', c::text, true);
  rq := (app.request_join('V15AAA', ry, 'key-join-06')->>'id')::uuid;
  PERFORM set_config('app.user_id', a::text, true);
  res := app.approve_join_request(mess_a, rq, 'key-ok-05');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF COALESCE((res->'charge'->>'amountPaise')::bigint, 0) <> tiny.amount_paise THEN
    RAISE EXCEPTION 'FAIL: tiny fee %', res;
  END IF;
  passed := passed + 1;

  -- Customer d: draft again, archived, deactivated plan, expired request
  PERFORM set_config('app.user_id', d::text, true);
  rq := (app.request_join('V15AAA', rm, 'key-join-d1')->>'id')::uuid;
  FOREACH t IN ARRAY ARRAY[
    format('MM006|UPDATE app.messes SET status = ''draft'' WHERE id = %L', mess_a),
    format('MM002|UPDATE app.messes SET status = ''archived'', archived_at = now() WHERE id = %L', mess_a),
    format('MM008|UPDATE app.plans SET is_active = false WHERE id = %L', pm),
    format('MM012|UPDATE app.join_requests SET expires_at = now() WHERE id = %L', rq)] LOOP
    BEGIN
      RESET ROLE;
      EXECUTE substr(t, 7);
      SET LOCAL ROLE app_backend;
      PERFORM set_config('app.user_id', a::text, true);
      PERFORM app.approve_join_request(mess_a, rq, 'key-state-01');
      RAISE EXCEPTION 'FAIL: approved after %', t;
    EXCEPTION WHEN OTHERS THEN  -- also rolls back the change made above
      IF SQLSTATE <> left(t, 5) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- An expired request does not block a new one
  RESET ROLE;
  UPDATE app.join_requests SET expires_at = now() WHERE id = rq;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', d::text, true);
  rq2 := (app.request_join('V15AAA', rm, 'key-join-d2')->>'id')::uuid;
  RESET ROLE;
  IF rq2 = rq OR (SELECT status FROM app.join_requests WHERE id = rq) <> 'expired' THEN
    RAISE EXCEPTION 'FAIL: expired request was not closed';
  END IF;
  passed := passed + 1;
  SET LOCAL ROLE app_backend;

  -- Price increase after the request: refused, and the old revision cannot be requested
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.update_plan_revision(mess_a, pm, r_draft, 'monthly_fixed', 320000, ARRAY['lunch']);
  r_new := r_draft;
  PERFORM app.publish_plan_revision(mess_a, pm, r_new);
  bad := ARRAY[
    format('MM008|%s|', a) || format(ok_call, mess_a, rq2, 'key-ok-06'),
    format('MM008|%s|', c) || format(join_call, 'V15AAA', rm, 'key-join-07')];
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

  -- Changed meal slots are refused even at a lower price
  PERFORM set_config('app.user_id', a::text, true);
  r_newer := (app.create_plan_revision(mess_a, pm, 'monthly_fixed', 100, ARRAY['breakfast'], 'key-rv-15a')->>'id')::uuid;
  PERFORM app.publish_plan_revision(mess_a, pm, r_newer);
  BEGIN
    PERFORM app.approve_join_request(mess_a, rq2, 'key-ok-07');
    RAISE EXCEPTION 'FAIL: approved with other slots';
  EXCEPTION WHEN SQLSTATE 'MM008' THEN passed := passed + 1;
  END;

  -- Price decrease with the same type and slots: the lower current price applies
  r_newer := (app.create_plan_revision(mess_a, pm, 'monthly_fixed', 279000, ARRAY['lunch'], 'key-rv-15b')->>'id')::uuid;
  PERFORM app.publish_plan_revision(mess_a, pm, r_newer);
  res := app.approve_join_request(mess_a, rq2, 'key-ok-07');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  RESET ROLE;
  SELECT * INTO bill FROM private.monthly_prorata(279000, now());
  IF res->>'planRevisionId' <> r_newer::text OR res->>'pricePaise' <> '279000'
     OR (res->'charge'->>'amountPaise')::bigint <> bill.amount_paise
     OR NOT EXISTS (SELECT 1 FROM app.join_requests WHERE id = rq2 AND requested_price_paise = 310000
                     AND accepted_price_paise = 279000) THEN
    RAISE EXCEPTION 'FAIL: price decrease %', res;
  END IF;
  passed := passed + 1;

  -- The frozen charge of the first join did not move with the new prices
  IF NOT EXISTS (SELECT 1 FROM app.charge_details x JOIN app.memberships m ON m.id = x.membership_id
                  WHERE m.mess_id = mess_a AND m.customer_user_id = c AND x.monthly_fee_paise = 310000) THEN
    RAISE EXCEPTION 'FAIL: old charge changed';
  END IF;
  passed := passed + 1;

  -- Refused calls left nothing behind
  SELECT count(*) INTO n FROM app.join_requests WHERE mess_id IN (mess_a, mess_b, mess_d, mess_x);
  IF n <> 6
     OR (SELECT count(*) FROM app.memberships WHERE mess_id = mess_a) <> 2
     OR (SELECT count(*) FROM app.plan_subscriptions WHERE mess_id = mess_a) <> 4
     OR (SELECT count(*) FROM app.idempotency_records WHERE operation = 'join.request'
          AND actor_user_id IN (a, c, d)) <> 6
     OR (SELECT count(*) FROM app.idempotency_records WHERE mess_id = mess_a AND operation = 'join.approve') <> 4
     OR (SELECT count(*) FROM app.idempotency_records WHERE mess_id = mess_a AND operation = 'join.reject') <> 1
     OR (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND action LIKE 'join.%') <> 12 THEN
    RAISE EXCEPTION 'FAIL: unexpected rows';
  END IF;
  passed := passed + 1;

  RAISE EXCEPTION 'VERIFY 015 PASSED (rolled back): % checks', passed;
END $$;
