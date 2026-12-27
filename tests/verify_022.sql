-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 022.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 022 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); e uuid := gen_random_uuid(); f uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  m_c uuid := gen_random_uuid(); m_d uuid := gen_random_uuid(); m_e uuid := gen_random_uuid();
  plan_pt uuid := gen_random_uuid(); rev_pt uuid := gen_random_uuid();
  plan_mf uuid := gen_random_uuid(); rev_mf uuid := gen_random_uuid();
  s_pt uuid := gen_random_uuid(); s_mf uuid := gen_random_uuid();
  s_d uuid := gen_random_uuid(); s_end uuid := gen_random_uuid();
  b_past uuid := gen_random_uuid(); b_old uuid := gen_random_uuid(); pay uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  -- Dates from today + 2 have an open window at any time of day.
  d2 date; d3 date; d4 date; d5 date;
  fns regprocedure[] := ARRAY['app.request_booking(uuid,uuid,date,text,text)'::regprocedure,
    'app.approve_booking(uuid,uuid,text)'::regprocedure, 'app.reject_booking(uuid,uuid,text)'::regprocedure,
    'app.cancel_booking(uuid,uuid,text)'::regprocedure,
    'app.list_mess_bookings(uuid,text,date,date,integer,uuid)'::regprocedure,
    'app.list_my_bookings(uuid,integer,uuid)'::regprocedure];
  fn regprocedure; t text; who text; bad text[]; missing text[] := '{}';
  r jsonb; again jsonb; res jsonb; list jsonb; n int; total bigint; passed int := 0;
  b1 uuid; b2 uuid; b3 uuid; bm uuid; e1 uuid; l1 uuid;
  req text := 'SELECT app.request_booking(%L, %L, %L, %L, %L)';
  apr text := 'SELECT app.approve_booking(%L, %L, %L)';
  rej text := 'SELECT app.reject_booking(%L, %L, %L)';
  can text := 'SELECT app.cancel_booking(%L, %L, %L)';
  olist text := 'SELECT app.list_mess_bookings(%L, %L, %L, %L, %L, %L)';
  mlist text := 'SELECT app.list_my_bookings(%L, %L, %L)';
BEGIN
  d2 := today + 2; d3 := today + 3; d4 := today + 4; d5 := today + 5;

  -- Catalog and grants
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
  FOREACH t IN ARRAY ARRAY['app.bookings', 'app.tiffin_cancellations'] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = t::regclass) THEN
      RAISE EXCEPTION 'FAIL: RLS is off on %', t;
    END IF;
    FOREACH who IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
      IF has_table_privilege(who, t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
         OR has_any_column_privilege(who, t, 'SELECT, INSERT, UPDATE') THEN
        RAISE EXCEPTION 'FAIL: % has a privilege on %', who, t;
      END IF;
    END LOOP;
    passed := passed + 2;
  END LOOP;
  IF has_function_privilege('app_backend', 'private.booking_window_open(date,smallint,timestamptz)', 'EXECUTE')
     OR has_function_privilege('app_backend', 'private.booking_json(app.bookings)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run a helper';
  END IF;
  passed := passed + 1;

  -- Cut-off boundaries, at exact instants. Columns: date, slot id, instant (IST), open.
  FOR r IN SELECT to_jsonb(v) FROM (VALUES
      ('2030-03-10'::date, 1, '2030-03-09 20:59:59.999+05:30'::timestamptz, true),
      ('2030-03-10', 1, '2030-03-09 21:00:00+05:30', false),
      ('2030-03-10', 2, '2030-03-10 09:59:59.999+05:30', true),
      ('2030-03-10', 2, '2030-03-10 10:00:00+05:30', false),
      ('2030-03-10', 3, '2030-03-10 16:59:59.999+05:30', true),
      ('2030-03-10', 3, '2030-03-10 17:00:00+05:30', false),
      -- 7 days ahead counts IST dates: 00:00 IST starts a new day, although UTC is still behind.
      ('2030-03-17', 2, '2030-03-10 00:00:00+05:30', true),
      ('2030-03-18', 2, '2030-03-10 23:59:59+05:30', false),
      ('2030-03-18', 2, '2030-03-11 00:00:00+05:30', true)) v(day, slot, at, open) LOOP
    IF private.booking_window_open((r->>'day')::date, (r->>'slot')::smallint, (r->>'at')::timestamptz)
       <> (r->>'open')::boolean THEN
      RAISE EXCEPTION 'FAIL: cut-off %', r;
    END IF;
    passed := passed + 1;
  END LOOP;

  -- a owns mess A, b owns mess B. In A: c (per_tiffin lunch, monthly dinner), d (per_tiffin lunch),
  -- e (ended subscription). f is a stranger.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d), (e), (f);
  UPDATE app.user_profiles SET display_name = 'Cust C' WHERE user_id = c;
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V22AAA', 'A', 'published', now()), (mess_b, 'V22BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at) VALUES
    (m_c, mess_a, c, 'active', now()), (m_d, mess_a, d, 'active', now()), (m_e, mess_a, e, 'active', now());
  INSERT INTO app.plans (id, mess_id, name) VALUES (plan_pt, mess_a, 'PT'), (plan_mf, mess_a, 'MF');
  INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type,
    monthly_fee_paise, per_tiffin_fee_paise) VALUES
    (rev_pt, plan_pt, mess_a, 1, 'per_tiffin', NULL, 7000),
    (rev_mf, plan_mf, mess_a, 1, 'monthly_fixed', 300000, NULL);
  INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id)
    VALUES (rev_pt, mess_a, 2), (rev_mf, mess_a, 3);
  UPDATE app.plan_revisions SET published_at = now() WHERE id IN (rev_pt, rev_mf);
  INSERT INTO app.plan_subscriptions (id, mess_id, membership_id, plan_id, plan_revision_id, status,
    started_at, ended_at) VALUES
    (s_pt, mess_a, m_c, plan_pt, rev_pt, 'active', now() - interval '30 days', NULL),
    (s_mf, mess_a, m_c, plan_mf, rev_mf, 'active', now() - interval '30 days', NULL),
    (s_d, mess_a, m_d, plan_pt, rev_pt, 'active', now() - interval '30 days', NULL),
    (s_end, mess_a, m_e, plan_pt, rev_pt, 'ended', now() - interval '30 days', now());
  INSERT INTO app.plan_subscription_slots (mess_id, membership_id, plan_subscription_id,
    plan_revision_id, meal_slot_id) VALUES
    (mess_a, m_c, s_pt, rev_pt, 2), (mess_a, m_c, s_mf, rev_mf, 3), (mess_a, m_d, s_d, rev_pt, 2);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  -- Request and replay
  PERFORM set_config('app.user_id', c::text, true);
  r := app.request_booking(mess_a, s_pt, d2, 'lunch', 'v22-req-01');
  b1 := (r->>'id')::uuid;
  IF r->>'status' <> 'pending' OR r->'tiffinEntryId' <> 'null'::jsonb
     OR app.request_booking(mess_a, s_pt, d2, 'lunch', 'v22-req-01') <> r THEN
    RAISE EXCEPTION 'FAIL: request %', r;
  END IF;
  bm := (app.request_booking(mess_a, s_mf, d2, 'dinner', 'v22-req-02')->>'id')::uuid;
  b2 := (app.request_booking(mess_a, s_pt, today + 7, 'lunch', 'v22-req-03')->>'id')::uuid;
  passed := passed + 3;

  -- Refused requests: "SQLSTATE|statement"
  bad := ARRAY[
    'MM001|' || format(req, mess_a, s_pt, d3, 'lunch', 'v22-req-01'),
    'MM021|' || format(req, mess_a, s_pt, d2, 'lunch', 'v22-bad-01'),
    'MM019|' || format(req, mess_a, s_pt, d3, 'dinner', 'v22-bad-02'),
    'MM020|' || format(req, mess_a, s_pt, today + 8, 'lunch', 'v22-bad-03'),
    'MM020|' || format(req, mess_a, s_pt, today - 1, 'lunch', 'v22-bad-04'),
    '22023|' || format(req, mess_a, s_pt, d3, 'brunch', 'v22-bad-05'),
    '22023|' || format(req, mess_a, s_pt, NULL, 'lunch', 'v22-bad-06'),
    '22023|' || format(req, mess_a, s_pt, 'infinity', 'lunch', 'v22-bad-07'),
    '22023|' || format(req, mess_a, s_pt, d3, 'lunch', 'short'),
    'MM022|' || format(can, mess_a, b1, 'v22-bad-08'),
    '22023|' || format(mlist, mess_a, 0, NULL),
    '22023|' || format(mlist, mess_a, 10, gen_random_uuid()),
    '42501|SELECT * FROM app.bookings',
    '42501|SELECT * FROM app.tiffin_cancellations'];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- Per-tiffin approve (a future date), replay, then customer cancel
  PERFORM set_config('app.user_id', a::text, true);
  r := app.approve_booking(mess_a, b1, 'v22-apr-01');
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  e1 := (r->>'tiffinEntryId')::uuid;
  l1 := (r->'charge'->>'ledgerEntryId')::uuid;
  IF r->>'status' <> 'approved' OR (r->'charge'->>'amountPaise')::int <> 7000
     OR app.approve_booking(mess_a, b1, 'v22-apr-01') <> r THEN
    RAISE EXCEPTION 'FAIL: approve %', r;
  END IF;
  r := app.approve_booking(mess_a, bm, 'v22-apr-02');
  IF r->'charge' <> 'null'::jsonb OR r->>'status' <> 'approved' THEN
    RAISE EXCEPTION 'FAIL: monthly approve %', r;
  END IF;
  FOREACH t IN ARRAY ARRAY[
    'MM022|' || format(apr, mess_a, b1, 'v22-bad-10'),
    'MM022|' || format(rej, mess_a, b1, 'v22-bad-11'),
    'MM001|' || format(apr, mess_a, b2, 'v22-apr-01')] LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  PERFORM set_config('app.user_id', c::text, true);
  res := app.cancel_booking(mess_a, b1, 'v22-can-01');
  IF res->>'status' <> 'cancelled' OR (res->'reversal'->>'amountPaise')::int <> -7000
     OR app.cancel_booking(mess_a, b1, 'v22-can-01') <> res THEN
    RAISE EXCEPTION 'FAIL: cancel %', res;
  END IF;
  r := app.cancel_booking(mess_a, bm, 'v22-can-02');
  IF r->'reversal' <> 'null'::jsonb OR r->>'status' <> 'cancelled' THEN
    RAISE EXCEPTION 'FAIL: monthly cancel %', r;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(
       app.list_tiffin_entries(mess_a, NULL, NULL, NULL, 100, NULL)) x
       WHERE x->>'id' = e1::text AND x->>'cancelledAt' IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL: cancelled entry is not marked';
  END IF;
  passed := passed + 4;

  -- Re-book the same date and slot, twice, so that the chain has two links.
  FOR n IN 1..2 LOOP
    PERFORM set_config('app.user_id', c::text, true);
    b3 := (app.request_booking(mess_a, s_pt, d2, 'lunch', 'v22-again-' || n)->>'id')::uuid;
    PERFORM set_config('app.user_id', a::text, true);
    r := app.approve_booking(mess_a, b3, 'v22-reapr-' || n);
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
    IF n = 1 THEN
      RESET ROLE;
      IF (SELECT replaces_ledger_entry_id FROM app.ledger_entries
           WHERE id = (r->'charge'->>'ledgerEntryId')::uuid) IS DISTINCT FROM l1
         OR (SELECT replaces_tiffin_entry_id FROM app.tiffin_entries
              WHERE id = (r->>'tiffinEntryId')::uuid) IS DISTINCT FROM e1 THEN
        RAISE EXCEPTION 'FAIL: replacement links';
      END IF;
      SET LOCAL ROLE app_backend;
      PERFORM app.cancel_booking(mess_a, b3, 'v22-recan-1');  -- the owner cancels
    END IF;
  END LOOP;
  RESET ROLE;
  SELECT sum(amount_paise), count(*) FILTER (WHERE entry_type = 'tiffin_charge'
           AND replaces_ledger_entry_id IS NOT NULL) INTO total, n
    FROM app.ledger_entries WHERE membership_id = m_c;
  IF total <> 7000 OR n <> 2 THEN RAISE EXCEPTION 'FAIL: balance % replacements %', total, n; END IF;
  passed := passed + 3;

  -- Cancelling a paid charge returns the money to the payment's credit.
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id)
    VALUES (pay, mess_a, m_c, 7000, 'manual', a);
  INSERT INTO app.payment_allocations (mess_id, membership_id, payment_id, ledger_entry_id, amount_paise)
    VALUES (mess_a, m_c, pay, (SELECT ledger_entry_id FROM app.tiffin_entries t
      JOIN app.bookings k ON k.tiffin_entry_id = t.id WHERE k.id = b3), 7000);
  SET LOCAL ROLE app_backend;
  PERFORM app.cancel_booking(mess_a, b3, 'v22-paid-01');
  RESET ROLE;
  IF private.payment_credit(pay) <> 7000 THEN RAISE EXCEPTION 'FAIL: credit %', private.payment_credit(pay); END IF;
  passed := passed + 1;

  -- A tiffin the owner recorded directly: no new booking, and a pending one links to it.
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', d::text, true);
  b3 := (app.request_booking(mess_a, s_d, d3, 'lunch', 'v22-d-01')->>'id')::uuid;
  RESET ROLE;
  -- Past bookings cannot be requested, so these are inserted directly.
  INSERT INTO app.bookings (id, mess_id, membership_id, plan_subscription_id, plan_revision_id,
    service_date, meal_slot_id) VALUES
    (b_past, mess_a, m_d, s_d, rev_pt, today - 1, 2), (b_old, mess_a, m_d, s_d, rev_pt, today - 8, 2);
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  r := app.record_tiffin(mess_a, s_d, today - 1, 'lunch', false, 'v22-direct-01');
  again := app.approve_booking(mess_a, b_past, 'v22-apr-past');
  IF again->>'tiffinEntryId' <> r->>'id' OR again->'charge' <> r->'charge' THEN
    RAISE EXCEPTION 'FAIL: link %', again;
  END IF;
  PERFORM set_config('app.user_id', d::text, true);
  BEGIN
    PERFORM app.cancel_booking(mess_a, b_past, 'v22-late-01');
    RAISE EXCEPTION 'FAIL: customer cancelled after the cut-off';
  EXCEPTION WHEN sqlstate 'MM020' THEN passed := passed + 1;
  END;
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.cancel_booking(mess_a, b_past, 'v22-late-02');
  -- After a cancellation the owner can record the same date and slot directly again.
  r := app.record_tiffin(mess_a, s_d, today - 1, 'lunch', false, 'v22-direct-02');
  IF (r->'charge'->>'amountPaise')::int <> 7000 THEN RAISE EXCEPTION 'FAIL: re-record %', r; END IF;
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  passed := passed + 3;
  FOREACH t IN ARRAY ARRAY[
    'MM014|' || format(apr, mess_a, b_old, 'v22-bad-20'),
    -- A pending booking does not open the future to a direct record.
    'MM014|' || format('SELECT app.record_tiffin(%L, %L, %L, %L, false, %L)', mess_a, s_d, d3, 'lunch', 'v22-bad-21')] LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- Reject, replay, and a rejected slot can be requested again.
  r := app.reject_booking(mess_a, b3, 'v22-rej-01');
  IF r->>'status' <> 'rejected' OR app.reject_booking(mess_a, b3, 'v22-rej-01') <> r THEN
    RAISE EXCEPTION 'FAIL: reject %', r;
  END IF;
  PERFORM set_config('app.user_id', d::text, true);
  PERFORM app.request_booking(mess_a, s_d, d3, 'lunch', 'v22-d-02');
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.record_tiffin(mess_a, s_d, today, 'lunch', false, 'v22-direct-03');
  PERFORM set_config('app.user_id', d::text, true);
  -- MM015 while the lunch window of today is open, MM020 after 10:00 IST.
  BEGIN
    PERFORM app.request_booking(mess_a, s_d, today, 'lunch', 'v22-d-04');
    RAISE EXCEPTION 'FAIL: booked a recorded tiffin';
  EXCEPTION WHEN sqlstate 'MM015' OR sqlstate 'MM020' THEN passed := passed + 1;
  END;
  BEGIN
    PERFORM app.request_booking(mess_a, s_d, today - 1, 'lunch', 'v22-d-03');
    RAISE EXCEPTION 'FAIL: past date';
  EXCEPTION WHEN sqlstate 'MM020' THEN passed := passed + 1;
  END;
  passed := passed + 2;

  -- Lists
  PERFORM set_config('app.user_id', a::text, true);
  list := app.list_mess_bookings(mess_a, NULL, NULL, NULL, 100, NULL);
  SELECT count(*) INTO n FROM jsonb_array_elements(list) x
   WHERE x ?| ARRAY['phone', 'email', 'userId', 'customerUserId'] OR NOT x ? 'displayName';
  IF jsonb_array_length(list) <> 9 OR n <> 0 OR list->0->>'serviceDate' <> to_char(today + 7, 'YYYY-MM-DD')
     OR list::text LIKE '%' || c::text || '%' THEN
    RAISE EXCEPTION 'FAIL: owner list %', list;
  END IF;
  IF app.list_mess_bookings(mess_a, NULL, NULL, NULL, 2, (list->1->>'id')::uuid)
       <> jsonb_build_array(list->2, list->3)
     OR jsonb_array_length(app.list_mess_bookings(mess_a, 'cancelled', NULL, NULL, 100, NULL)) <> 5
     OR jsonb_array_length(app.list_mess_bookings(mess_a, NULL, today - 8, today - 1, 100, NULL)) <> 2 THEN
    RAISE EXCEPTION 'FAIL: owner filters or paging';
  END IF;
  PERFORM set_config('app.user_id', c::text, true);
  list := app.list_my_bookings(mess_a, 100, NULL);
  IF jsonb_array_length(list) <> 5 OR list->0 ? 'displayName'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(list) x WHERE x->>'membershipId' <> m_c::text)
     OR app.list_my_bookings(mess_a, 2, (list->0->>'id')::uuid) <> jsonb_build_array(list->1, list->2) THEN
    RAISE EXCEPTION 'FAIL: own list %', list;
  END IF;
  passed := passed + 3;

  -- Every "not yours" answer is the same P0002: "user|statement".
  bad := ARRAY[
    b::text || '|' || format(req, mess_a, s_pt, d4, 'lunch', 'v22-nf-01'),
    a::text || '|' || format(req, mess_a, s_pt, d4, 'lunch', 'v22-nf-02'),
    f::text || '|' || format(req, mess_a, s_pt, d4, 'brunch', 'x'),
    d::text || '|' || format(req, mess_a, s_pt, d4, 'lunch', 'v22-nf-03'),
    c::text || '|' || format(req, mess_b, s_pt, d4, 'lunch', 'v22-nf-04'),
    b::text || '|' || format(apr, mess_a, b2, 'v22-nf-05'),
    b::text || '|' || format(apr, mess_b, b2, 'v22-nf-06'),
    c::text || '|' || format(apr, mess_a, b2, 'v22-nf-07'),
    a::text || '|' || format(apr, mess_a, gen_random_uuid(), 'v22-nf-08'),
    b::text || '|' || format(rej, mess_b, b2, 'v22-nf-09'),
    c::text || '|' || format(rej, mess_a, b2, 'v22-nf-10'),
    d::text || '|' || format(can, mess_a, b2, 'v22-nf-11'),
    b::text || '|' || format(can, mess_b, b2, 'v22-nf-12'),
    f::text || '|' || format(can, mess_a, gen_random_uuid(), 'x'),
    a::text || '|' || format(can, mess_a, gen_random_uuid(), 'v22-nf-13'),
    b::text || '|' || format(olist, mess_a, NULL, NULL, NULL, 10, NULL),
    c::text || '|' || format(olist, mess_a, NULL, NULL, NULL, 0, NULL),
    a::text || '|' || format(mlist, mess_a, 10, NULL),
    c::text || '|' || format(mlist, mess_b, 10, NULL)];
  FOREACH t IN ARRAY bad LOOP
    PERFORM set_config('app.user_id', split_part(t, '|', 1), true);
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN no_data_found THEN
      missing := missing || SQLERRM;
      passed := passed + 1;
    END;
  END LOOP;
  IF (SELECT count(DISTINCT m) FROM unnest(missing) m) <> 1 THEN
    RAISE EXCEPTION 'FAIL: different not-found messages %', missing;
  END IF;

  -- The guards hold even for the table owner.
  RESET ROLE;
  FOREACH t IN ARRAY ARRAY[
    format('UPDATE app.bookings SET status = %L WHERE id = %L', 'pending', b1),
    format('UPDATE app.bookings SET service_date = service_date + 1 WHERE id = %L', b2),
    format('DELETE FROM app.bookings WHERE id = %L', b2),
    format('DELETE FROM app.tiffin_cancellations WHERE mess_id = %L', mess_a),
    format('INSERT INTO app.bookings (mess_id, membership_id, plan_subscription_id, plan_revision_id,
      service_date, meal_slot_id, status, decided_at, decided_by_user_id)
      VALUES (%L, %L, %L, %L, %L, 2, %L, now(), %L)', mess_a, m_c, s_pt, rev_pt, d5, 'rejected', a)] LOOP
    BEGIN
      EXECUTE t;
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN restrict_violation THEN
      passed := passed + 1;
    END;
  END LOOP;

  -- Ended subscription, then an archived mess: no request or approval; reject and cancel still work.
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', e::text, true);
  BEGIN
    PERFORM app.request_booking(mess_a, s_end, d4, 'lunch', 'v22-end-01');
    RAISE EXCEPTION 'FAIL: ended subscription';
  EXCEPTION WHEN sqlstate 'MM018' THEN passed := passed + 1;
  END;
  PERFORM set_config('app.user_id', c::text, true);
  b1 := (app.request_booking(mess_a, s_pt, d4, 'lunch', 'v22-arc-01')->>'id')::uuid;
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.approve_booking(mess_a, b1, 'v22-arc-02');
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  RESET ROLE;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  FOREACH t IN ARRAY ARRAY[
    a::text || '|' || format(apr, mess_a, b2, 'v22-arc-03'),
    c::text || '|' || format(req, mess_a, s_pt, d5, 'lunch', 'v22-arc-04')] LOOP
    PERFORM set_config('app.user_id', split_part(t, '|', 1), true);
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN sqlstate 'MM002' THEN passed := passed + 1;
    END;
  END LOOP;
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.reject_booking(mess_a, b2, 'v22-arc-05');
  PERFORM app.cancel_booking(mess_a, b1, 'v22-arc-06');
  SET CONSTRAINTS ALL IMMEDIATE;
  passed := passed + 2;

  RAISE EXCEPTION 'VERIFY 022 PASSED (rolled back): % checks', passed;
END $$;
