-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 027.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 027 PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); e uuid := gen_random_uuid(); f uuid := gen_random_uuid();
  g uuid := gen_random_uuid(); h uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  m_c uuid := gen_random_uuid(); m_d uuid := gen_random_uuid(); m_e uuid := gen_random_uuid();
  m_g uuid := gen_random_uuid(); m_h uuid := gen_random_uuid(); m_b uuid := gen_random_uuid();
  x_a uuid := gen_random_uuid(); x_b uuid := gen_random_uuid();
  plan uuid := gen_random_uuid(); rev uuid := gen_random_uuid(); sub uuid := gen_random_uuid();
  -- c: k1 3000, k2 2000. d: kd 1000. e: ke 4000. b's member: kb 900.
  k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid(); kd uuid := gen_random_uuid();
  ke uuid := gen_random_uuid(); kb uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  fns regprocedure[] := ARRAY['app.get_member_balance(uuid,uuid)'::regprocedure,
    'app.list_mess_dues(uuid,text,text,integer,uuid)'::regprocedure,
    'app.list_ledger(uuid,uuid,date,date,integer,uuid)'::regprocedure,
    'app.list_payments(uuid,uuid,integer,uuid)'::regprocedure];
  fn regprocedure; t text; who text; bad text[]; missing text[] := '{}';
  r jsonb; res jsonb; page jsonb; booking uuid; p1 uuid; p2 uuid; pb uuid; n int; passed int := 0;
  cursor_id uuid; seen jsonb; who_id uuid;
  money_keys text[] := ARRAY['balancePaise','chargesPaise','creditPaise','membershipId',
    'paymentsPaise','pendingRefundPaise','refundedPaise','status','unpaidChargesPaise'];
  entry_keys text[] := ARRAY['amountPaise','billingPeriod','correctsLedgerEntryId','createdAt',
    'entryType','extraName','ledgerEntryId','mealSlot','membershipId','note','postedDate','quantity',
    'reversalLedgerEntryId','reversedAt','reversesLedgerEntryId','serviceDate','unitPricePaise'];
  pay_keys text[] := ARRAY['amountPaise','createdAt','membershipId','method','note','paymentId',
    'receivedDate','source','voidedAt'];
  bal text := 'SELECT app.get_member_balance(%L, %L)';
  due text := 'SELECT app.list_mess_dues(%L, %L, %L, %L, %L)';
  led text := 'SELECT app.list_ledger(%L, %L, %L, %L, %L, %L)';
  pay text := 'SELECT app.list_payments(%L, %L, %L, %L)';
  -- "charges payments balance unpaid credit" of one balance row.
  fig text := 'SELECT concat_ws('' '', j->>''chargesPaise'', j->>''paymentsPaise'',
    j->>''balancePaise'', j->>''unpaidChargesPaise'', j->>''creditPaise'') FROM (SELECT %L::jsonb AS j) q';
BEGIN
  -- Catalog and grants
  FOREACH fn IN ARRAY fns LOOP
    IF NOT (SELECT prosecdef AND provolatile = 's' AND proconfig = ARRAY['search_path=""']
              FROM pg_proc WHERE oid = fn) THEN
      RAISE EXCEPTION 'FAIL: % must be STABLE SECURITY DEFINER with an empty search_path', fn;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) q
               WHERE x.oid = fn AND q.grantee NOT IN
                     (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
       OR NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL: wrong grants on %', fn;
    END IF;
    passed := passed + 1;
  END LOOP;
  FOREACH t IN ARRAY ARRAY['app.payments', 'app.payment_voids', 'app.payment_allocations',
      'app.allocation_reversals', 'app.payment_refunds', 'app.ledger_entries'] LOOP
    FOREACH who IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
      IF has_table_privilege(who, t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
         OR has_any_column_privilege(who, t, 'SELECT, INSERT, UPDATE') THEN
        RAISE EXCEPTION 'FAIL: % has a privilege on %', who, t;
      END IF;
    END LOOP;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = t::regclass) THEN
      RAISE EXCEPTION 'FAIL: RLS is off on %', t;
    END IF;
    passed := passed + 1;
  END LOOP;
  IF has_function_privilege('app_backend', 'private.money_scope(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('app_backend', 'private.member_money_json(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run a helper';
  END IF;
  IF to_regclass('app.ix_ledger_mess_newest') IS NULL OR to_regclass('app.ix_payments_mess_newest') IS NULL THEN
    RAISE EXCEPTION 'FAIL: index missing';
  END IF;
  passed := passed + 2;

  -- a owns mess A, b owns mess B. In A: c, d, e, h (no money) and g (pending). f is in B only.
  INSERT INTO auth.users (id, email) VALUES (a, NULL), (b, NULL), (c, 'v27-c@example.invalid'),
    (d, NULL), (e, NULL), (f, NULL), (g, NULL), (h, NULL);
  UPDATE app.user_profiles SET display_name = 'Cust C' WHERE user_id = c;
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V27AAA', 'A', 'published', now()), (mess_b, 'V27BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  -- Membership age fixes the dues order: h, g, e, d, c (newest first).
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at, created_at) VALUES
    (m_c, mess_a, c, 'active', now() - interval '40 days', now() - interval '40 days'),
    (m_d, mess_a, d, 'active', now() - interval '30 days', now() - interval '30 days'),
    (m_e, mess_a, e, 'active', now() - interval '20 days', now() - interval '20 days'),
    (m_g, mess_a, g, 'pending', NULL, now() - interval '10 days'),
    (m_h, mess_a, h, 'active', now() - interval '5 days', now() - interval '5 days'),
    (m_b, mess_b, f, 'active', now() - interval '30 days', now() - interval '30 days');
  INSERT INTO app.extras (id, mess_id, name, price_paise) VALUES
    (x_a, mess_a, 'Curd', 1000), (x_b, mess_b, 'Curd', 900);
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise, extra_id,
    quantity, unit_price_paise, ist_service_date, reason, created_by_user_id, created_at) VALUES
    (k1, mess_a, m_c, 'extra_charge', 3000, x_a, 3, 1000, today - 9, 'note one', a, now() - interval '9 days'),
    (k2, mess_a, m_c, 'extra_charge', 2000, x_a, 2, 1000, today - 5, NULL, a, now() - interval '5 days'),
    (kd, mess_a, m_d, 'extra_charge', 1000, x_a, 1, 1000, today - 3, NULL, a, now() - interval '3 days'),
    (ke, mess_a, m_e, 'extra_charge', 4000, x_a, 4, 1000, today - 2, NULL, a, now() - interval '2 days'),
    (kb, mess_b, m_b, 'extra_charge', 900, x_b, 1, 900, today, NULL, b, now());
  INSERT INTO app.plans (id, mess_id, name) VALUES (plan, mess_a, 'PT');
  INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type, per_tiffin_fee_paise)
    VALUES (rev, plan, mess_a, 1, 'per_tiffin', 7000);
  INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id) VALUES (rev, mess_a, 2);
  UPDATE app.plan_revisions SET published_at = now() WHERE id = rev;
  INSERT INTO app.plan_subscriptions (id, mess_id, membership_id, plan_id, plan_revision_id, status,
    started_at) VALUES (sub, mess_a, m_c, plan, rev, 'active', now() - interval '30 days');
  INSERT INTO app.plan_subscription_slots (mess_id, membership_id, plan_subscription_id,
    plan_revision_id, meal_slot_id) VALUES (mess_a, m_c, sub, rev, 2);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);

  -- Charges only: everything is due.
  r := app.get_member_balance(mess_a, m_c);
  EXECUTE format(fig, r) INTO t;
  IF t <> '5000 0 5000 5000 0' OR r->>'status' <> 'active'
     OR (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(r) k) <> money_keys THEN
    RAISE EXCEPTION 'FAIL: balance of charges %', r;
  END IF;
  passed := passed + 1;

  -- FIFO: 4000 covers k1 and 1000 of k2.
  p1 := (app.record_manual_payment(mess_a, m_c, 4000, 'upi', today, 'ref 1', 'v27-pay-01')->>'paymentId')::uuid;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  EXECUTE format(fig, app.get_member_balance(mess_a, m_c)) INTO t;
  IF t <> '5000 4000 1000 1000 0' THEN RAISE EXCEPTION 'FAIL: part paid %', t; END IF;
  -- Advance: balance negative, credit left over.
  p2 := (app.record_manual_payment(mess_a, m_c, 20000, 'cash', today, NULL, 'v27-pay-02')->>'paymentId')::uuid;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  EXECUTE format(fig, app.get_member_balance(mess_a, m_c)) INTO t;
  IF t <> '5000 24000 -19000 0 19000' THEN RAISE EXCEPTION 'FAIL: advance %', t; END IF;
  passed := passed + 2;

  -- A future booking is charged at approval, so it counts at once; cancelling takes it back.
  PERFORM set_config('app.user_id', c::text, true);
  booking := (app.request_booking(mess_a, sub, today + 2, 'lunch', 'v27-book-01')->>'id')::uuid;
  EXECUTE format(fig, app.get_member_balance(mess_a, NULL)) INTO t;
  IF t <> '5000 24000 -19000 0 19000' THEN RAISE EXCEPTION 'FAIL: pending booking counted %', t; END IF;
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.approve_booking(mess_a, booking, 'v27-book-02');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  EXECUTE format(fig, app.get_member_balance(mess_a, m_c)) INTO t;
  IF t <> '12000 24000 -12000 0 12000' THEN RAISE EXCEPTION 'FAIL: future booking %', t; END IF;
  PERFORM app.cancel_booking(mess_a, booking, 'v27-book-03');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  EXECUTE format(fig, app.get_member_balance(mess_a, m_c)) INTO t;
  IF t <> '5000 24000 -19000 0 19000' THEN RAISE EXCEPTION 'FAIL: cancelled booking %', t; END IF;
  passed := passed + 3;

  -- A reversed charge and a voided payment.
  PERFORM app.reverse_extra_charge(mess_a, k1, 'secret reversal', 'v27-rev-01');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  EXECUTE format(fig, app.get_member_balance(mess_a, m_c)) INTO t;
  IF t <> '2000 24000 -22000 0 22000' THEN RAISE EXCEPTION 'FAIL: after reversal %', t; END IF;
  PERFORM app.void_payment(mess_a, p2, 'secret void', 'v27-void-01');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  EXECUTE format(fig, app.get_member_balance(mess_a, m_c)) INTO t;
  IF t <> '2000 4000 -2000 0 2000' THEN RAISE EXCEPTION 'FAIL: after void %', t; END IF;
  passed := passed + 2;

  -- Refunds: a pending one reserves credit, a succeeded one raises the balance.
  RESET ROLE;
  INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id, amount_paise)
    VALUES (mess_a, m_c, p1, 500);
  r := app.get_member_balance(mess_a, m_c);
  IF r->>'balancePaise' <> '-2000' OR r->>'creditPaise' <> '1500' OR r->>'pendingRefundPaise' <> '500'
     OR r->>'refundedPaise' <> '0' THEN
    RAISE EXCEPTION 'FAIL: pending refund %', r;
  END IF;
  UPDATE app.payment_refunds SET status = 'succeeded' WHERE payment_id = p1;
  r := app.get_member_balance(mess_a, m_c);
  IF r->>'balancePaise' <> '-1500' OR r->>'creditPaise' <> '1500' OR r->>'pendingRefundPaise' <> '0'
     OR r->>'refundedPaise' <> '500' THEN
    RAISE EXCEPTION 'FAIL: succeeded refund %', r;
  END IF;
  passed := passed + 2;

  -- A member who left stays in the dues list. e pays nothing, h has nothing.
  UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = m_e;
  SET LOCAL ROLE app_backend;
  res := app.list_mess_dues(mess_a, NULL, NULL, 100, NULL);
  IF (SELECT array_agg(x->>'membershipId' ORDER BY ord) FROM jsonb_array_elements(res) WITH ORDINALITY q(x, ord))
       <> ARRAY[m_h, m_e, m_d, m_c]::text[]
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
                 WHERE (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(x) k)
                         <> (SELECT array_agg(k ORDER BY k COLLATE "C")
                               FROM unnest(money_keys || 'displayName'::text) k))
     OR res->3->>'displayName' <> 'Cust C' OR res->1->>'status' <> 'left' THEN
    RAISE EXCEPTION 'FAIL: dues list %', res;
  END IF;
  IF res->0->>'balancePaise' <> '0' OR res->1->>'balancePaise' <> '4000'
     OR res->2->>'balancePaise' <> '1000' OR res->3->>'balancePaise' <> '-1500' THEN
    RAISE EXCEPTION 'FAIL: dues figures %', res;
  END IF;
  -- Identity on every row.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(res) x WHERE (x->>'balancePaise')::bigint <>
       (x->>'unpaidChargesPaise')::bigint - (x->>'creditPaise')::bigint - (x->>'pendingRefundPaise')::bigint) THEN
    RAISE EXCEPTION 'FAIL: balance identity';
  END IF;
  IF jsonb_array_length(app.list_mess_dues(mess_a, NULL, 'due', 100, NULL)) <> 2
     OR jsonb_array_length(app.list_mess_dues(mess_a, NULL, 'advance', 100, NULL)) <> 1
     OR jsonb_array_length(app.list_mess_dues(mess_a, 'left', NULL, 100, NULL)) <> 1
     OR jsonb_array_length(app.list_mess_dues(mess_a, 'active', 'due', 100, NULL)) <> 1
     OR app.list_mess_dues(mess_a, 'closed', NULL, 100, NULL) <> '[]'::jsonb
     -- The limit counts matching rows, and a cursor need not match the filter.
     OR app.list_mess_dues(mess_a, NULL, 'due', 1, NULL)->0->>'membershipId' <> m_e::text
     OR app.list_mess_dues(mess_a, NULL, 'due', 1, m_e)->0->>'membershipId' <> m_d::text
     OR app.list_mess_dues(mess_a, NULL, 'advance', 1, m_h)->0->>'membershipId' <> m_c::text THEN
    RAISE EXCEPTION 'FAIL: dues filters';
  END IF;
  passed := passed + 11;

  -- Ledger: all entries with reversals; amounts add up to chargesPaise.
  res := app.list_ledger(mess_a, m_c, NULL, NULL, 100, NULL);
  -- k1, k2, the tiffin charge and the reversals of the tiffin and of k1.
  IF jsonb_array_length(res) <> 5
     OR (SELECT sum((x->>'amountPaise')::bigint) FROM jsonb_array_elements(res) x) <> 2000
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
                 WHERE (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(x) k)
                         <> (SELECT array_agg(k ORDER BY k COLLATE "C")
                               FROM unnest(entry_keys || 'displayName'::text) k)) THEN
    RAISE EXCEPTION 'FAIL: ledger rows %', res;
  END IF;
  r := res->4;  -- k1 is the oldest
  IF r->>'ledgerEntryId' <> k1::text OR r->>'amountPaise' <> '3000' OR r->>'reversedAt' IS NULL
     OR r->>'reversalLedgerEntryId' IS NULL OR r->>'note' <> 'note one' OR r->>'extraName' <> 'Curd'
     OR r->>'postedDate' <> to_char(today - 9, 'YYYY-MM-DD')
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
                     WHERE x->>'ledgerEntryId' = r->>'reversalLedgerEntryId'
                       AND x->>'reversesLedgerEntryId' = k1::text AND x->>'note' IS NULL)
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
                     WHERE x->>'entryType' = 'tiffin_charge' AND x->>'mealSlot' = 'lunch'
                       AND x->>'serviceDate' = to_char(today + 2, 'YYYY-MM-DD')
                       AND x->>'reversedAt' IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL: ledger detail %', res;
  END IF;
  IF jsonb_array_length(app.list_ledger(mess_a, NULL, NULL, NULL, 100, NULL)) <> 7
     OR jsonb_array_length(app.list_ledger(mess_a, NULL, today - 5, today - 3, 100, NULL)) <> 2
     OR jsonb_array_length(app.list_ledger(mess_a, m_c, today, NULL, 100, NULL)) <> 3
     OR jsonb_array_length(app.list_ledger(mess_a, m_c, NULL, today - 6, 100, NULL)) <> 1
     OR app.list_ledger(mess_a, m_h, NULL, NULL, 100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: ledger filters';
  END IF;
  passed := passed + 10;

  -- Payments: voided ones included; no reason, no user ids.
  res := app.list_payments(mess_a, m_c, 100, NULL);
  IF jsonb_array_length(res) <> 2
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
                 WHERE (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(x) k)
                         <> (SELECT array_agg(k ORDER BY k COLLATE "C")
                               FROM unnest(pay_keys || 'displayName'::text) k)
                    OR (x->>'paymentId' = p2::text) <> (x->>'voidedAt' IS NOT NULL)
                    OR x->>'source' <> 'manual') THEN
    RAISE EXCEPTION 'FAIL: payment rows %', res;
  END IF;
  res := app.list_mess_dues(mess_a, NULL, NULL, 100, NULL) || app.list_ledger(mess_a, NULL, NULL, NULL, 100, NULL)
         || app.list_payments(mess_a, NULL, 100, NULL);
  IF res::text ~ 'secret|example\.invalid'
     OR position(c::text IN res::text) > 0 OR position(a::text IN res::text) > 0 THEN
    RAISE EXCEPTION 'FAIL: private data in a payload';
  END IF;
  passed := passed + 4;

  -- Paging: pages of 2 give the full list, once, in order.
  FOREACH t IN ARRAY ARRAY['ledger', 'payments', 'dues'] LOOP
    seen := '[]'; cursor_id := NULL;
    LOOP
      page := CASE t WHEN 'ledger' THEN app.list_ledger(mess_a, NULL, NULL, NULL, 2, cursor_id)
                     WHEN 'payments' THEN app.list_payments(mess_a, NULL, 1, cursor_id)
                     ELSE app.list_mess_dues(mess_a, NULL, NULL, 2, cursor_id) END;
      EXIT WHEN page = '[]'::jsonb;
      seen := seen || page;
      cursor_id := (page->-1->>CASE t WHEN 'ledger' THEN 'ledgerEntryId'
                                      WHEN 'payments' THEN 'paymentId' ELSE 'membershipId' END)::uuid;
      IF jsonb_array_length(seen) > 20 THEN RAISE EXCEPTION 'FAIL: % paging repeats', t; END IF;
    END LOOP;
    IF seen <> (CASE t WHEN 'ledger' THEN app.list_ledger(mess_a, NULL, NULL, NULL, 100, NULL)
                      WHEN 'payments' THEN app.list_payments(mess_a, NULL, 100, NULL)
                      ELSE app.list_mess_dues(mess_a, NULL, NULL, 100, NULL) END) THEN
      RAISE EXCEPTION 'FAIL: % paging %', t, seen;
    END IF;
    passed := passed + 1;
  END LOOP;

  -- The customer: own rows only, no displayName, with or without their membership id.
  PERFORM set_config('app.user_id', c::text, true);
  res := app.list_ledger(mess_a, NULL, NULL, NULL, 100, NULL);
  page := app.list_payments(mess_a, NULL, 100, NULL);
  IF res <> app.list_ledger(mess_a, m_c, NULL, NULL, 100, NULL)
     OR page <> app.list_payments(mess_a, m_c, 100, NULL)
     OR jsonb_array_length(res) <> 5 OR jsonb_array_length(page) <> 2
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(res || page) x
                 WHERE x->>'membershipId' <> m_c::text OR x ? 'displayName')
     OR app.get_member_balance(mess_a, NULL) <> app.get_member_balance(mess_a, m_c) THEN
    RAISE EXCEPTION 'FAIL: customer reads';
  END IF;
  passed := passed + 4;

  -- Bad input: "SQLSTATE|user|statement"
  bad := ARRAY[
    '22023|' || a || '|' || format(bal, mess_a, NULL),
    '22023|' || a || '|' || format(due, mess_a, NULL, NULL, 0, NULL),
    '22023|' || a || '|' || format(due, mess_a, NULL, NULL, 101, NULL),
    '22023|' || a || '|' || format(due, mess_a, NULL, NULL, NULL, NULL),
    '22023|' || a || '|' || format(due, mess_a, 'pending', NULL, 10, NULL),
    '22023|' || a || '|' || format(due, mess_a, NULL, 'all', 10, NULL),
    '22023|' || a || '|' || format(due, mess_a, NULL, NULL, 10, m_g),
    '22023|' || a || '|' || format(due, mess_a, NULL, NULL, 10, m_b),
    '22023|' || a || '|' || format(led, mess_a, NULL, NULL, NULL, 0, NULL),
    '22023|' || a || '|' || format(led, mess_a, NULL, NULL, NULL, 101, NULL),
    '22023|' || a || '|' || format(led, mess_a, NULL, today, today - 1, 10, NULL),
    '22023|' || a || '|' || format(led, mess_a, NULL, 'infinity', NULL, 10, NULL),
    '22023|' || a || '|' || format(led, mess_a, NULL, NULL, NULL, 10, kb),
    '22023|' || a || '|' || format(led, mess_a, m_d, NULL, NULL, 10, k1),
    '22023|' || c || '|' || format(led, mess_a, NULL, NULL, NULL, 10, kd),
    '22023|' || a || '|' || format(pay, mess_a, NULL, 0, NULL),
    '22023|' || a || '|' || format(pay, mess_a, NULL, NULL, NULL),
    '22023|' || a || '|' || format(pay, mess_a, m_d, 10, p1),
    '22023|' || a || '|' || format(pay, mess_a, NULL, 10, gen_random_uuid()),
    '42501|' || a || '|SELECT * FROM app.ledger_entries',
    '42501|' || a || '|SELECT * FROM app.payments'];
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

  -- One not-found answer: "user|statement". b = other owner, f = other mess's member,
  -- g = pending, e = left.
  bad := '{}';
  FOREACH who_id IN ARRAY ARRAY[b, f, g, e, gen_random_uuid()] LOOP
    bad := bad || ARRAY[
      who_id::text || '|' || format(bal, mess_a, NULL),
      who_id::text || '|' || format(bal, mess_a, m_c),
      who_id::text || '|' || format(due, mess_a, NULL, NULL, 10, NULL),
      who_id::text || '|' || format(led, mess_a, NULL, NULL, NULL, 10, NULL),
      who_id::text || '|' || format(pay, mess_a, NULL, 10, NULL)];
  END LOOP;
  bad := bad || ARRAY[
    c::text || '|' || format(due, mess_a, NULL, NULL, 10, NULL),  -- the dues list is for owners
    c::text || '|' || format(bal, mess_a, m_d),
    c::text || '|' || format(led, mess_a, m_d, NULL, NULL, 10, NULL),
    c::text || '|' || format(pay, mess_a, m_d, 10, NULL),
    c::text || '|' || format(bal, mess_b, NULL),
    a::text || '|' || format(bal, mess_a, m_b),
    a::text || '|' || format(bal, mess_a, m_g),
    a::text || '|' || format(bal, mess_a, gen_random_uuid()),
    a::text || '|' || format(bal, mess_b, m_b),
    a::text || '|' || format(due, mess_b, NULL, NULL, 10, NULL),
    a::text || '|' || format(led, mess_a, m_b, NULL, NULL, 10, NULL),
    a::text || '|' || format(led, mess_b, NULL, NULL, NULL, 10, NULL),
    a::text || '|' || format(pay, mess_a, m_g, 10, NULL),
    a::text || '|' || format(pay, gen_random_uuid(), NULL, 10, NULL)];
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
  PERFORM set_config('app.user_id', '', true);
  FOREACH t IN ARRAY ARRAY[format(bal, mess_a, m_c), format(due, mess_a, NULL, NULL, 10, NULL),
      format(led, mess_a, NULL, NULL, NULL, 10, NULL), format(pay, mess_a, NULL, 10, NULL)] LOOP
    BEGIN
      EXECUTE t;
      RAISE EXCEPTION 'FAIL: no user';
    EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
    END;
  END LOOP;
  passed := passed + 1;

  -- Tenant B sees only its own.
  PERFORM set_config('app.user_id', b::text, true);
  IF jsonb_array_length(app.list_mess_dues(mess_b, NULL, NULL, 100, NULL)) <> 1
     OR app.get_member_balance(mess_b, m_b)->>'balancePaise' <> '900'
     OR jsonb_array_length(app.list_ledger(mess_b, NULL, NULL, NULL, 100, NULL)) <> 1
     OR app.list_payments(mess_b, NULL, 100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: tenant B';
  END IF;
  passed := passed + 4;

  -- Archived mess: the owner (also for the left member) and the active member still read.
  RESET ROLE;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  IF app.get_member_balance(mess_a, m_e)->>'balancePaise' <> '4000'
     OR app.get_member_balance(mess_a, m_e)->>'status' <> 'left'
     OR jsonb_array_length(app.list_ledger(mess_a, m_e, NULL, NULL, 100, NULL)) <> 1
     OR app.list_payments(mess_a, m_e, 100, NULL) <> '[]'::jsonb
     OR jsonb_array_length(app.list_mess_dues(mess_a, NULL, NULL, 100, NULL)) <> 4 THEN
    RAISE EXCEPTION 'FAIL: archived owner reads';
  END IF;
  PERFORM set_config('app.user_id', c::text, true);
  IF jsonb_array_length(app.list_ledger(mess_a, NULL, NULL, NULL, 100, NULL)) <> 5 THEN
    RAISE EXCEPTION 'FAIL: archived member read';
  END IF;
  passed := passed + 6;

  RAISE EXCEPTION 'VERIFY 027 PASSED (rolled back): % checks', passed;
END $$;
