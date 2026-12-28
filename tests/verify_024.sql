-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 025.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 024 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); e uuid := gen_random_uuid(); f uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  m_c uuid := gen_random_uuid(); m_d uuid := gen_random_uuid(); m_e uuid := gen_random_uuid();
  m_b uuid := gen_random_uuid(); x_a uuid := gen_random_uuid(); x_b uuid := gen_random_uuid();
  plan uuid := gen_random_uuid(); rev uuid := gen_random_uuid(); sub uuid := gen_random_uuid();
  -- k1 paid by two payments, k2 partly paid, k3 unpaid (d), k5 unpaid (e, who then leaves).
  k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid(); k3 uuid := gen_random_uuid();
  k5 uuid := gen_random_uuid(); kb uuid := gen_random_uuid(); k4 uuid;
  pay1 uuid := gen_random_uuid(); pay2 uuid := gen_random_uuid();
  al1 uuid := gen_random_uuid(); al2 uuid := gen_random_uuid(); al3 uuid := gen_random_uuid();
  al4 uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  fns regprocedure[] := ARRAY['app.list_extra_charges(uuid,uuid,date,date,integer,uuid)'::regprocedure,
    'app.reverse_extra_charge(uuid,uuid,text,text)'::regprocedure];
  fn regprocedure; t text; who text; bad text[]; missing text[] := '{}';
  r jsonb; again jsonb; res jsonb; page jsonb; tiffin uuid; n int; total bigint; passed int := 0;
  cursor_id uuid; seen text[] := '{}';
  keys text[] := ARRAY['amountPaise','createdAt','displayName','extraId','extraName','ledgerEntryId',
    'membershipId','note','quantity','reversalLedgerEntryId','reversedAt','serviceDate','unitPricePaise'];
  lst text := 'SELECT app.list_extra_charges(%L, %L, %L, %L, %L, %L)';
  rvs text := 'SELECT app.reverse_extra_charge(%L, %L, %L, %L)';
BEGIN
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
  FOREACH t IN ARRAY ARRAY['app.extras', 'app.ledger_entries', 'app.payments',
      'app.payment_allocations', 'app.allocation_reversals', 'app.audit_events',
      'app.idempotency_records'] LOOP
    FOREACH who IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
      IF has_table_privilege(who, t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
         OR has_any_column_privilege(who, t, 'SELECT, INSERT, UPDATE') THEN
        RAISE EXCEPTION 'FAIL: % has a privilege on %', who, t;
      END IF;
    END LOOP;
    passed := passed + 1;
  END LOOP;
  IF has_function_privilege('app_backend', 'private.extra_charge_json(app.ledger_entries)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run a helper';
  END IF;
  IF to_regclass('app.ix_ledger_extra_charges') IS NULL THEN
    RAISE EXCEPTION 'FAIL: index missing';
  END IF;
  passed := passed + 2;

  -- a owns mess A, b owns mess B. In A: c, d and e are members. f is a member of B only.
  INSERT INTO auth.users (id, email) VALUES (a, NULL), (b, NULL), (c, 'v24-c@example.invalid'),
    (d, NULL), (e, NULL), (f, NULL);
  UPDATE app.user_profiles SET display_name = 'Cust C' WHERE user_id = c;
  UPDATE app.user_profiles SET display_name = 'Cust D' WHERE user_id = d;
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V24AAA', 'A', 'published', now()), (mess_b, 'V24BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at) VALUES
    (m_c, mess_a, c, 'active', now() - interval '30 days'),
    (m_d, mess_a, d, 'active', now() - interval '30 days'),
    (m_e, mess_a, e, 'active', now() - interval '30 days'),
    (m_b, mess_b, f, 'active', now() - interval '30 days');
  INSERT INTO app.extras (id, mess_id, name, price_paise) VALUES
    (x_a, mess_a, 'Curd', 1000), (x_b, mess_b, 'Curd', 1000);
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise, extra_id,
    quantity, unit_price_paise, ist_service_date, reason, created_by_user_id, created_at) VALUES
    (k1, mess_a, m_c, 'extra_charge', 3000, x_a, 3, 1000, today - 3, 'note one', a, now() - interval '4 hours'),
    (k2, mess_a, m_c, 'extra_charge', 2000, x_a, 2, 1000, today - 1, NULL, a, now() - interval '3 hours'),
    (k3, mess_a, m_d, 'extra_charge', 1000, x_a, 1, 1000, today, NULL, a, now() - interval '2 hours'),
    (k5, mess_a, m_e, 'extra_charge', 4000, x_a, 4, 1000, today - 2, NULL, a, now() - interval '1 hour'),
    (kb, mess_b, m_b, 'extra_charge', 1000, x_b, 1, 1000, today, NULL, b, now());
  -- A per_tiffin subscription for c, so that there is a tiffin_charge (the wrong entry type).
  INSERT INTO app.plans (id, mess_id, name) VALUES (plan, mess_a, 'PT');
  INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type, per_tiffin_fee_paise)
    VALUES (rev, plan, mess_a, 1, 'per_tiffin', 7000);
  INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id) VALUES (rev, mess_a, 2);
  UPDATE app.plan_revisions SET published_at = now() WHERE id = rev;
  INSERT INTO app.plan_subscriptions (id, mess_id, membership_id, plan_id, plan_revision_id, status,
    started_at) VALUES (sub, mess_a, m_c, plan, rev, 'active', now() - interval '30 days');
  INSERT INTO app.plan_subscription_slots (mess_id, membership_id, plan_subscription_id,
    plan_revision_id, meal_slot_id) VALUES (mess_a, m_c, sub, rev, 2);

  -- k1: 2000 from pay1 and 1000 from pay2, of which 400 was taken back and allocated again.
  -- k2: 500 from pay2.
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id) VALUES
    (pay1, mess_a, m_c, 2000, 'manual', a), (pay2, mess_a, m_c, 5000, 'manual', a);
  INSERT INTO app.payment_allocations (id, mess_id, membership_id, payment_id, ledger_entry_id,
    amount_paise) VALUES (al1, mess_a, m_c, pay1, k1, 2000), (al2, mess_a, m_c, pay2, k1, 1000);
  INSERT INTO app.allocation_reversals (mess_id, membership_id, allocation_id, amount_paise, reason,
    created_by_user_id) VALUES (mess_a, m_c, al2, 400, 'earlier', a);
  INSERT INTO app.payment_allocations (id, mess_id, membership_id, payment_id, ledger_entry_id,
    amount_paise) VALUES (al3, mess_a, m_c, pay2, k1, 400), (al4, mess_a, m_c, pay2, k2, 500);
  IF private.payment_credit(pay1) <> 0 OR private.payment_credit(pay2) <> 3500 THEN
    RAISE EXCEPTION 'FAIL: fixture credit';
  END IF;

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  k4 := (app.record_extra_charge(mess_a, m_c, x_a, 1, NULL, NULL, 'v24-chg-01')->>'ledgerEntryId')::uuid;
  tiffin := (app.record_tiffin(mess_a, sub, today, 'lunch', false, 'v24-tif-01')
             ->'charge'->>'ledgerEntryId')::uuid;
  IF tiffin IS NULL THEN RAISE EXCEPTION 'FAIL: no tiffin charge'; END IF;

  -- Owner list: whole mess, newest first, extra charges only, no PII.
  res := app.list_extra_charges(mess_a, NULL, NULL, NULL, 100, NULL);
  IF (SELECT array_agg(x->>'ledgerEntryId' ORDER BY ord) FROM jsonb_array_elements(res) WITH ORDINALITY q(x, ord))
     <> ARRAY[k4, k5, k3, k2, k1]::text[] THEN
    RAISE EXCEPTION 'FAIL: owner list %', res;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
              WHERE (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(x) k) <> keys
                 OR x->>'reversedAt' IS NOT NULL OR x->>'reversalLedgerEntryId' IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL: row shape %', res;
  END IF;
  IF position('example.invalid' IN res::text) > 0 OR position(c::text IN res::text) > 0
     OR position(a::text IN res::text) > 0 THEN
    RAISE EXCEPTION 'FAIL: PII in the list';
  END IF;
  r := res->4;
  IF r->>'displayName' <> 'Cust C' OR r->>'note' <> 'note one' OR r->>'extraName' <> 'Curd'
     OR (r->>'amountPaise')::int <> 3000 OR (r->>'quantity')::int <> 3
     OR r->>'serviceDate' <> to_char(today - 3, 'YYYY-MM-DD') THEN
    RAISE EXCEPTION 'FAIL: row %', r;
  END IF;
  passed := passed + 4;

  -- Filters
  IF jsonb_array_length(app.list_extra_charges(mess_a, m_c, NULL, NULL, 100, NULL)) <> 3
     OR jsonb_array_length(app.list_extra_charges(mess_a, m_d, NULL, NULL, 100, NULL)) <> 1
     OR jsonb_array_length(app.list_extra_charges(mess_a, NULL, today - 2, today - 1, 100, NULL)) <> 2
     OR jsonb_array_length(app.list_extra_charges(mess_a, NULL, today, NULL, 100, NULL)) <> 2
     OR jsonb_array_length(app.list_extra_charges(mess_a, NULL, NULL, today - 3, 100, NULL)) <> 1
     OR app.list_extra_charges(mess_a, m_d, today - 3, today - 1, 100, NULL) <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL: filters';
  END IF;
  passed := passed + 6;

  -- Paging: pages of 2 give every row once, in order.
  LOOP
    page := app.list_extra_charges(mess_a, NULL, NULL, NULL, 2, cursor_id);
    EXIT WHEN page = '[]'::jsonb;
    seen := seen || ARRAY(SELECT x->>'ledgerEntryId'
                            FROM jsonb_array_elements(page) WITH ORDINALITY q(x, ord) ORDER BY ord);
    cursor_id := seen[cardinality(seen)]::uuid;
    IF cardinality(seen) > 5 THEN RAISE EXCEPTION 'FAIL: paging repeats %', seen; END IF;
  END LOOP;
  IF seen <> ARRAY[k4, k5, k3, k2, k1]::text[] THEN RAISE EXCEPTION 'FAIL: paging %', seen; END IF;
  passed := passed + 1;

  -- Customer list: own rows only, with or without their own membership id.
  PERFORM set_config('app.user_id', c::text, true);
  res := app.list_extra_charges(mess_a, NULL, NULL, NULL, 100, NULL);
  IF jsonb_array_length(res) <> 3
     OR res <> app.list_extra_charges(mess_a, m_c, NULL, NULL, 100, NULL)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(res) x WHERE x->>'membershipId' <> m_c::text)
     OR jsonb_array_length(app.list_extra_charges(mess_a, NULL, NULL, NULL, 1, k4)) <> 1 THEN
    RAISE EXCEPTION 'FAIL: customer list %', res;
  END IF;
  passed := passed + 3;

  -- Refused before any reversal: "SQLSTATE|user|statement"
  bad := ARRAY[
    '22023|' || c || '|' || format(lst, mess_a, NULL, NULL, NULL, 10, k3),  -- another member's row
    '22023|' || a || '|' || format(lst, mess_a, NULL, NULL, NULL, 10, kb),
    '22023|' || a || '|' || format(lst, mess_a, NULL, NULL, NULL, 10, tiffin),
    '22023|' || a || '|' || format(lst, mess_a, NULL, NULL, NULL, 10, gen_random_uuid()),
    '22023|' || a || '|' || format(lst, mess_a, NULL, NULL, NULL, 0, NULL),
    '22023|' || a || '|' || format(lst, mess_a, NULL, NULL, NULL, 101, NULL),
    '22023|' || a || '|' || format(lst, mess_a, NULL, NULL, NULL, NULL, NULL),
    '22023|' || a || '|' || format(lst, mess_a, NULL, today, today - 1, 10, NULL),
    '22023|' || a || '|' || format(rvs, mess_a, k1, NULL, 'v24-bad-01'),
    '22023|' || a || '|' || format(rvs, mess_a, k1, '   ', 'v24-bad-02'),
    '22023|' || a || '|' || format(rvs, mess_a, k1, repeat('r', 201), 'v24-bad-03'),
    '22023|' || a || '|' || format(rvs, mess_a, k1, E'a\nb', 'v24-bad-04'),
    '22023|' || a || '|' || format(rvs, mess_a, k1, 'wrong', 'short'),
    '22023|' || a || '|' || format(rvs, mess_a, NULL, 'wrong', 'v24-bad-05'),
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

  -- One not-found answer: "user|statement"
  bad := ARRAY[
    b::text || '|' || format(lst, mess_a, NULL, NULL, NULL, 10, NULL),
    f::text || '|' || format(lst, mess_a, NULL, NULL, NULL, 10, NULL),
    f::text || '|' || format(lst, mess_a, m_c, NULL, NULL, 0, NULL),
    c::text || '|' || format(lst, mess_b, NULL, NULL, NULL, 10, NULL),
    c::text || '|' || format(lst, mess_a, m_d, NULL, NULL, 10, NULL),
    c::text || '|' || format(lst, mess_a, m_b, NULL, NULL, 10, NULL),
    c::text || '|' || format(lst, mess_a, gen_random_uuid(), NULL, NULL, 10, NULL),
    a::text || '|' || format(lst, mess_a, m_b, NULL, NULL, 10, NULL),
    a::text || '|' || format(lst, mess_a, gen_random_uuid(), NULL, NULL, 10, NULL),
    a::text || '|' || format(lst, gen_random_uuid(), NULL, NULL, NULL, 10, NULL),
    c::text || '|' || format(rvs, mess_a, k1, 'wrong', 'v24-nf-01'),  -- not even their own
    b::text || '|' || format(rvs, mess_a, k1, 'wrong', 'v24-nf-02'),
    f::text || '|' || format(rvs, mess_a, k1, 'wrong', 'v24-nf-03'),
    b::text || '|' || format(rvs, mess_b, k1, 'wrong', 'v24-nf-04'),
    a::text || '|' || format(rvs, mess_a, kb, 'wrong', 'v24-nf-05'),
    a::text || '|' || format(rvs, mess_b, kb, 'wrong', 'v24-nf-06'),
    a::text || '|' || format(rvs, mess_a, gen_random_uuid(), 'wrong', 'v24-nf-07'),
    a::text || '|' || format(rvs, gen_random_uuid(), k1, 'wrong', 'v24-nf-08'),
    a::text || '|' || format(rvs, mess_a, tiffin, 'wrong', 'v24-nf-09')];  -- tiffin_charge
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
  PERFORM set_config('app.user_id', '', true);
  FOREACH t IN ARRAY ARRAY[format(lst, mess_a, NULL, NULL, NULL, 10, NULL),
                           format(rvs, mess_a, k1, 'wrong', 'v24-nou-01')] LOOP
    BEGIN
      EXECUTE t;
      RAISE EXCEPTION 'FAIL: no user';
    EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
    END;
  END LOOP;

  -- Unpaid charge, and a key that a refused call did not use up.
  PERFORM set_config('app.user_id', a::text, true);
  r := app.reverse_extra_charge(mess_a, k4, '  wrong member ', 'v24-nf-07');
  IF (r->'reversal'->>'amountPaise')::int <> -1000 OR r->>'ledgerEntryId' <> k4::text
     OR r->>'reversedAt' IS NULL
     OR r->>'reversalLedgerEntryId' <> r->'reversal'->>'ledgerEntryId' OR r ? 'displayName' THEN
    RAISE EXCEPTION 'FAIL: unpaid reversal %', r;
  END IF;
  passed := passed + 1;

  -- Paid charge, replay, key conflicts, second reversal
  r := app.reverse_extra_charge(mess_a, k1, 'charged twice', 'v24-rev-01');
  again := app.reverse_extra_charge(mess_a, k1, ' charged twice', 'v24-rev-01');
  IF (r->'reversal'->>'amountPaise')::int <> -3000 OR again <> r THEN
    RAISE EXCEPTION 'FAIL: paid reversal or replay % %', r, again;
  END IF;
  passed := passed + 2;
  bad := ARRAY[
    'MM001|' || format(rvs, mess_a, k1, 'another reason', 'v24-rev-01'),
    'MM001|' || format(rvs, mess_a, k2, 'charged twice', 'v24-rev-01'),
    'MM026|' || format(rvs, mess_a, k1, 'charged twice', 'v24-rev-02'),
    'MM026|' || format(rvs, mess_a, k4, 'again', 'v24-rev-03'),
    'P0002|' || format(rvs, mess_a, r->'reversal'->>'ledgerEntryId', 'undo', 'v24-rev-04')];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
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
  passed := passed + 1;

  -- Both lists show the reversal; the others stay live.
  res := app.list_extra_charges(mess_a, m_c, NULL, NULL, 100, NULL);
  PERFORM set_config('app.user_id', c::text, true);
  IF res <> app.list_extra_charges(mess_a, NULL, NULL, NULL, 100, NULL)
     OR jsonb_array_length(res) <> 3
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(res) x
                 WHERE (x->>'ledgerEntryId' = k2::text) <> (x->>'reversedAt' IS NULL)
                    OR (x->>'reversedAt' IS NULL) <> (x->>'reversalLedgerEntryId' IS NULL))
     OR (res->2->>'reversalLedgerEntryId') <> r->'reversal'->>'ledgerEntryId'
     OR (res->2->>'amountPaise')::int <> 3000 THEN
    RAISE EXCEPTION 'FAIL: reversed rows %', res;
  END IF;
  passed := passed + 2;

  -- Money and audit, seen as the table owner
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE;
  -- 025: the returned money (6500) has moved on to c's unpaid charges: k2 first, then the tiffin.
  IF private.payment_credit(pay1) <> 0 OR private.payment_credit(pay2) <> 0 THEN
    RAISE EXCEPTION 'FAIL: credit % %', private.payment_credit(pay1), private.payment_credit(pay2);
  END IF;
  IF private.net_allocated_to_charge(k1) <> 0 OR private.net_allocated_to_charge(k2) <> 2000
     OR private.net_allocated_to_charge(tiffin) <> 5000 THEN
    RAISE EXCEPTION 'FAIL: allocations';
  END IF;
  SELECT count(*), sum(amount_paise) INTO n, total FROM app.allocation_reversals
   WHERE mess_id = mess_a AND reason = 'extra charge reversed' AND created_by_user_id = a;
  IF n <> 3 OR total <> 3000 THEN RAISE EXCEPTION 'FAIL: allocation reversals % %', n, total; END IF;
  SELECT count(*), sum(amount_paise) INTO n, total FROM app.ledger_entries
   WHERE mess_id = mess_a AND entry_type = 'charge_reversal' AND created_by_user_id = a
     AND reason IN ('charged twice', 'wrong member');
  IF n <> 2 OR total <> -4000 THEN RAISE EXCEPTION 'FAIL: ledger reversals % %', n, total; END IF;
  -- What is left for c: k2 and the tiffin.
  IF (SELECT sum(amount_paise) FROM app.ledger_entries WHERE membership_id = m_c) <> 2000 + 7000 THEN
    RAISE EXCEPTION 'FAIL: member total';
  END IF;
  IF (SELECT count(*) FROM app.audit_events
       WHERE mess_id = mess_a AND action = 'extra.charge_reversed' AND actor_user_id = a) <> 2
     OR (SELECT (metadata->>'returnedToCreditPaise')::int FROM app.audit_events
          WHERE mess_id = mess_a AND action = 'extra.charge_reversed' AND entity_id = k1) <> 3000
     OR EXISTS (SELECT 1 FROM app.audit_events WHERE mess_id = mess_a AND metadata::text LIKE '%twice%')
     OR EXISTS (SELECT 1 FROM app.ledger_entries WHERE mess_id = mess_b AND entry_type <> 'extra_charge') THEN
    RAISE EXCEPTION 'FAIL: audit or tenant';
  END IF;
  passed := passed + 6;
  -- The reversed charge takes no new money.
  BEGIN
    INSERT INTO app.payment_allocations (mess_id, membership_id, payment_id, ledger_entry_id, amount_paise)
    VALUES (mess_a, m_c, pay1, k1, 1);
    RAISE EXCEPTION 'FAIL: allocated to a reversed charge';
  EXCEPTION WHEN check_violation THEN passed := passed + 1;
  END;

  -- A member who left, in an archived mess: the owner can still list and reverse.
  UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = m_e;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  IF jsonb_array_length(app.list_extra_charges(mess_a, m_e, NULL, NULL, 100, NULL)) <> 1
     OR (app.reverse_extra_charge(mess_a, k5, 'left early', 'v24-arc-01')
           ->'reversal'->>'amountPaise')::int <> -4000
     OR app.reverse_extra_charge(mess_a, k1, 'charged twice', 'v24-rev-01') <> r
     OR jsonb_array_length(app.list_extra_charges(mess_a, NULL, NULL, NULL, 100, NULL)) <> 5 THEN
    RAISE EXCEPTION 'FAIL: archived mess';
  END IF;
  passed := passed + 4;
  PERFORM set_config('app.user_id', c::text, true);
  IF jsonb_array_length(app.list_extra_charges(mess_a, NULL, NULL, NULL, 100, NULL)) <> 3 THEN
    RAISE EXCEPTION 'FAIL: archived member list';
  END IF;
  passed := passed + 1;
  PERFORM set_config('app.user_id', e::text, true);
  BEGIN
    PERFORM app.list_extra_charges(mess_a, NULL, NULL, NULL, 100, NULL);
    RAISE EXCEPTION 'FAIL: a member who left can list';
  EXCEPTION WHEN no_data_found THEN passed := passed + 1;
  END;

  RAISE EXCEPTION 'VERIFY 024 PASSED (rolled back): % checks', passed;
END $$;
