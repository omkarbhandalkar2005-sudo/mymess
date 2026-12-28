-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 026.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 026 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); f uuid := gen_random_uuid(); g uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  m_c uuid := gen_random_uuid(); m_d uuid := gen_random_uuid(); m_g uuid := gen_random_uuid();
  m_b uuid := gen_random_uuid(); x_a uuid := gen_random_uuid();
  k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid(); kd uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  fns regprocedure[] := ARRAY[
    'app.record_manual_payment(uuid,uuid,bigint,text,date,text,text)'::regprocedure,
    'app.void_payment(uuid,uuid,text,text)'::regprocedure];
  fn regprocedure; t text; who text; bad text[]; missing text[] := '{}';
  r jsonb; again jsonb; v jsonb; p1 uuid; p2 uuid; p3 uuid; pd uuid; pr uuid; n int; total bigint;
  passed int := 0;
  keys text[] := ARRAY['amountPaise','createdAt','membershipId','method','note','paymentId',
    'receivedDate','voidedAt'];
  rec text := 'SELECT app.record_manual_payment(%L, %L, %L, %L, %L, %L, %L)';
  vod text := 'SELECT app.void_payment(%L, %L, %L, %L)';
BEGIN
  -- Catalog and grants
  FOREACH fn IN ARRAY fns LOOP
    IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
      RAISE EXCEPTION 'FAIL: % must be SECURITY DEFINER with an empty search_path', fn;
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
      'app.allocation_reversals', 'app.payment_refunds', 'app.ledger_entries', 'app.audit_events',
      'app.idempotency_records'] LOOP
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
  IF has_function_privilege('app_backend', 'private.payment_json(app.payments)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run a helper';
  END IF;
  passed := passed + 1;

  -- a owns mess A, b owns mess B. In A: c, d and g (pending). f is a member of B only.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d), (f), (g);
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V26AAA', 'A', 'published', now()), (mess_b, 'V26BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at) VALUES
    (m_c, mess_a, c, 'active', now() - interval '120 days'),
    (m_d, mess_a, d, 'active', now() - interval '120 days'),
    (m_g, mess_a, g, 'pending', NULL),
    (m_b, mess_b, f, 'active', now() - interval '120 days');
  INSERT INTO app.extras (id, mess_id, name, price_paise) VALUES (x_a, mess_a, 'Curd', 1000);
  -- c owes k1 3000 (older) and k2 2000. d owes kd 1000.
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise, extra_id,
    quantity, unit_price_paise, ist_service_date, created_by_user_id, created_at) VALUES
    (k1, mess_a, m_c, 'extra_charge', 3000, x_a, 3, 1000, today, a, now() - interval '3 hours'),
    (k2, mess_a, m_c, 'extra_charge', 2000, x_a, 2, 1000, today, a, now() - interval '2 hours'),
    (kd, mess_a, m_d, 'extra_charge', 1000, x_a, 1, 1000, today, a, now() - interval '2 hours');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);

  -- Record: response shape, trimming, replay.
  r := app.record_manual_payment(mess_a, m_c, 4000, 'upi', today, '  ref 12  ', 'v26-pay-01');
  p1 := (r->>'paymentId')::uuid;
  IF (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(r) k) <> keys
     OR r->>'membershipId' <> m_c::text OR (r->>'amountPaise')::int <> 4000 OR r->>'method' <> 'upi'
     OR r->>'receivedDate' <> to_char(today, 'YYYY-MM-DD') OR r->>'note' <> 'ref 12'
     OR r->>'voidedAt' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: record response %', r;
  END IF;
  again := app.record_manual_payment(mess_a, m_c, 4000, 'upi', today, 'ref 12', 'v26-pay-01');
  IF again <> r THEN RAISE EXCEPTION 'FAIL: replay %', again; END IF;
  passed := passed + 2;

  -- Limits that are accepted: 1 paise, Rs 1,00,000, 90 days back, every method, blank note.
  IF app.record_manual_payment(mess_a, m_d, 1, 'cash', today - 90, '   ', 'v26-lim-01')->>'note'
       IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: blank note';
  END IF;
  PERFORM app.record_manual_payment(mess_a, m_d, 1, 'bank', today, NULL, 'v26-lim-02');
  PERFORM app.record_manual_payment(mess_a, m_d, 10000000, 'upi', today, NULL, 'v26-lim-04');
  PERFORM app.record_manual_payment(mess_a, m_d, 1, 'other', today, repeat('n', 200), 'v26-lim-03');
  passed := passed + 4;

  -- Refused input: "SQLSTATE|statement"
  bad := ARRAY[
    '22023|' || format(rec, mess_a, m_c, 0, 'cash', today, NULL, 'v26-bad-01'),
    '22023|' || format(rec, mess_a, m_c, -1, 'cash', today, NULL, 'v26-bad-02'),
    '22023|' || format(rec, mess_a, m_c, 10000001, 'cash', today, NULL, 'v26-bad-03'),
    '22023|' || format(rec, mess_a, m_c, NULL, 'cash', today, NULL, 'v26-bad-04'),
    '22023|' || format(rec, mess_a, m_c, 100, 'card', today, NULL, 'v26-bad-05'),
    '22023|' || format(rec, mess_a, m_c, 100, NULL, today, NULL, 'v26-bad-06'),
    '22023|' || format(rec, mess_a, m_c, 100, 'cash', NULL, NULL, 'v26-bad-07'),
    '22023|' || format(rec, mess_a, m_c, 100, 'cash', today, repeat('n', 201), 'v26-bad-08'),
    '22023|' || format(rec, mess_a, m_c, 100, 'cash', today, E'a\nb', 'v26-bad-09'),
    '22023|' || format(rec, mess_a, m_c, 100, 'cash', today, NULL, 'short'),
    '22023|' || format(rec, mess_a, NULL, 100, 'cash', today, NULL, 'v26-bad-10'),
    'MM014|' || format(rec, mess_a, m_c, 100, 'cash', today + 1, NULL, 'v26-bad-11'),
    'MM014|' || format(rec, mess_a, m_c, 100, 'cash', today - 91, NULL, 'v26-bad-12'),
    'MM001|' || format(rec, mess_a, m_c, 4001, 'upi', today, 'ref 12', 'v26-pay-01'),
    'MM001|' || format(rec, mess_a, m_c, 4000, 'cash', today, 'ref 12', 'v26-pay-01'),
    'MM001|' || format(rec, mess_a, m_c, 4000, 'upi', today - 1, 'ref 12', 'v26-pay-01'),
    'MM001|' || format(rec, mess_a, m_c, 4000, 'upi', today, NULL, 'v26-pay-01'),
    'MM001|' || format(rec, mess_a, m_d, 4000, 'upi', today, 'ref 12', 'v26-pay-01'),
    '22023|' || format(vod, mess_a, p1, NULL, 'v26-bad-13'),
    '22023|' || format(vod, mess_a, p1, '   ', 'v26-bad-14'),
    '22023|' || format(vod, mess_a, p1, repeat('r', 201), 'v26-bad-15'),
    '22023|' || format(vod, mess_a, p1, E'a\nb', 'v26-bad-16'),
    '22023|' || format(vod, mess_a, p1, 'wrong', 'short'),
    '22023|' || format(vod, mess_a, NULL, 'wrong', 'v26-bad-17'),
    '42501|SELECT * FROM app.payments',
    '42501|SELECT * FROM app.payment_voids'];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;
  -- A refused call does not use up its key.
  PERFORM app.record_manual_payment(mess_a, m_d, 1, 'cash', today, NULL, 'v26-bad-11');
  passed := passed + 1;

  -- Allocation at commit. p1 4000: k1 3000, k2 1000. p2 1500: k2 1000, 500 free. p3 2500: all free.
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  SET LOCAL ROLE app_backend;
  p2 := (app.record_manual_payment(mess_a, m_c, 1500, 'cash', today, NULL, 'v26-pay-02')->>'paymentId')::uuid;
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  -- created_at is the same inside one transaction, so only the totals are fixed here.
  IF private.net_allocated_to_charge(k1) <> 3000 OR private.net_allocated_to_charge(k2) <> 2000
     OR private.payment_credit(p1) + private.payment_credit(p2) <> 500 THEN
    RAISE EXCEPTION 'FAIL: allocation';
  END IF;
  SET LOCAL ROLE app_backend;
  p3 := (app.record_manual_payment(mess_a, m_c, 6000, 'bank', today, NULL, 'v26-pay-03')->>'paymentId')::uuid;
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.payment_credit(p3) <> 6000 THEN RAISE EXCEPTION 'FAIL: advance'; END IF;
  passed := passed + 2;

  -- Void p1, also when the caller has made the constraints immediate. The money moves to free credit.
  SET LOCAL ROLE app_backend;
  SET CONSTRAINTS ALL IMMEDIATE;
  v := app.void_payment(mess_a, p1, '  typed twice ', 'v26-void-01');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  again := app.void_payment(mess_a, p1, 'typed twice', 'v26-void-01');
  IF (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(v) k) <> keys
     OR v->>'paymentId' <> p1::text OR v->>'voidedAt' IS NULL OR again <> v
     OR v::text LIKE '%typed%' THEN
    RAISE EXCEPTION 'FAIL: void response or replay % %', v, again;
  END IF;
  -- A record replay keeps its first answer.
  IF app.record_manual_payment(mess_a, m_c, 4000, 'upi', today, 'ref 12', 'v26-pay-01') <> r THEN
    RAISE EXCEPTION 'FAIL: record replay after void';
  END IF;
  passed := passed + 3;
  RESET ROLE;
  -- Charges 5000, live money p2 1500 + p3 6000.
  IF private.payment_credit(p1) <> 0 OR private.net_allocated_to_charge(k1) <> 3000
     OR private.net_allocated_to_charge(k2) <> 2000
     OR private.payment_credit(p2) + private.payment_credit(p3) <> 2500 THEN
    RAISE EXCEPTION 'FAIL: reallocation after void';
  END IF;
  IF EXISTS (SELECT 1 FROM app.payment_allocations al WHERE al.payment_id = p1
              AND al.amount_paise <> (SELECT COALESCE(sum(q.amount_paise), 0)
                                        FROM app.allocation_reversals q WHERE q.allocation_id = al.id)) THEN
    RAISE EXCEPTION 'FAIL: the voided payment still holds money';
  END IF;
  SELECT count(*), sum(amount_paise) INTO n, total FROM app.allocation_reversals
   WHERE mess_id = mess_a AND reason = 'payment voided' AND created_by_user_id = a;
  IF total <> (SELECT (metadata->>'reversedAllocationPaise')::bigint FROM app.audit_events
                WHERE action = 'payment.voided' AND entity_id = p1) OR total <= 0 THEN
    RAISE EXCEPTION 'FAIL: reversals % %', n, total;
  END IF;
  IF (SELECT reason FROM app.payment_voids WHERE payment_id = p1) <> 'typed twice'
     OR (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND actor_user_id = a
          AND action = 'payment.voided') <> 1
     OR (SELECT count(*) FROM app.audit_events WHERE entity_id = p1 AND action = 'payment.recorded'
          AND metadata->>'method' = 'upi' AND (metadata->>'amountPaise')::int = 4000) <> 1
     OR EXISTS (SELECT 1 FROM app.audit_events WHERE mess_id = mess_a
                 AND (metadata::text LIKE '%typed%' OR metadata::text LIKE '%ref 12%')) THEN
    RAISE EXCEPTION 'FAIL: void row or audit';
  END IF;
  passed := passed + 4;

  SET LOCAL ROLE app_backend;
  bad := ARRAY[
    'MM027|' || format(vod, mess_a, p1, 'typed twice', 'v26-void-02'),
    'MM001|' || format(vod, mess_a, p1, 'another reason', 'v26-void-01'),
    'MM001|' || format(vod, mess_a, p2, 'typed twice', 'v26-void-01')];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- A pending or succeeded refund refuses the void; a failed one does not.
  pr := (app.record_manual_payment(mess_a, m_c, 700, 'cash', today, NULL, 'v26-pay-04')->>'paymentId')::uuid;
  RESET ROLE;
  INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id, amount_paise)
    VALUES (mess_a, m_c, pr, 200);
  FOREACH t IN ARRAY ARRAY['pending', 'succeeded'] LOOP
    IF t = 'succeeded' THEN UPDATE app.payment_refunds SET status = t WHERE payment_id = pr; END IF;
    SET LOCAL ROLE app_backend;
    BEGIN
      PERFORM app.void_payment(mess_a, pr, 'wrong', 'v26-ref-01');
      RAISE EXCEPTION 'FAIL: voided with a % refund', t;
    EXCEPTION WHEN SQLSTATE 'MM028' THEN passed := passed + 1;
    END;
    RESET ROLE;
  END LOOP;
  SET LOCAL ROLE app_backend;
  pd := (app.record_manual_payment(mess_a, m_c, 800, 'cash', today, NULL, 'v26-pay-05')->>'paymentId')::uuid;
  RESET ROLE;
  INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id, amount_paise)
    VALUES (mess_a, m_c, pd, 800);
  UPDATE app.payment_refunds SET status = 'failed' WHERE payment_id = pd;
  SET LOCAL ROLE app_backend;
  IF app.void_payment(mess_a, pd, 'wrong', 'v26-ref-02')->>'voidedAt' IS NULL THEN
    RAISE EXCEPTION 'FAIL: void after a failed refund';
  END IF;
  passed := passed + 1;

  -- One not-found answer for every wrong role, tenant or id: "user|statement"
  pd := (app.record_manual_payment(mess_a, m_d, 500, 'cash', today, NULL, 'v26-pay-06')->>'paymentId')::uuid;
  bad := ARRAY[
    b::text || '|' || format(rec, mess_a, m_c, 100, 'cash', today, NULL, 'v26-nf-01'),
    c::text || '|' || format(rec, mess_a, m_c, 100, 'cash', today, NULL, 'v26-nf-02'),
    f::text || '|' || format(rec, mess_a, m_c, 100, 'cash', today, NULL, 'v26-nf-03'),
    c::text || '|' || format(rec, mess_a, m_c, 4000, 'upi', today, 'ref 12', 'v26-pay-01'),
    b::text || '|' || format(rec, mess_b, m_c, 100, 'cash', today, NULL, 'v26-nf-04'),
    a::text || '|' || format(rec, mess_a, m_b, 100, 'cash', today, NULL, 'v26-nf-05'),
    a::text || '|' || format(rec, mess_a, m_g, 100, 'cash', today, NULL, 'v26-nf-06'),
    a::text || '|' || format(rec, mess_a, gen_random_uuid(), 100, 'cash', today, NULL, 'v26-nf-07'),
    a::text || '|' || format(rec, mess_b, m_b, 100, 'cash', today, NULL, 'v26-nf-08'),
    a::text || '|' || format(rec, gen_random_uuid(), m_c, 100, 'cash', today, NULL, 'v26-nf-09'),
    a::text || '|' || format(rec, mess_a, m_b, 100, 'cash', today + 1, NULL, 'v26-nf-10'),
    b::text || '|' || format(vod, mess_a, p2, 'wrong', 'v26-nf-11'),
    c::text || '|' || format(vod, mess_a, p2, 'wrong', 'v26-nf-12'),
    b::text || '|' || format(vod, mess_b, p2, 'wrong', 'v26-nf-13'),
    a::text || '|' || format(vod, mess_b, p2, 'wrong', 'v26-nf-14'),
    a::text || '|' || format(vod, mess_a, gen_random_uuid(), 'wrong', 'v26-nf-15'),
    a::text || '|' || format(vod, gen_random_uuid(), p2, 'wrong', 'v26-nf-16')];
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
  FOREACH t IN ARRAY ARRAY[format(rec, mess_a, m_c, 100, 'cash', today, NULL, 'v26-nou-01'),
                           format(vod, mess_a, p2, 'wrong', 'v26-nou-02')] LOOP
    BEGIN
      EXECUTE t;
      RAISE EXCEPTION 'FAIL: no user';
    EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
    END;
  END LOOP;
  passed := passed + 1;

  -- A member who left, in an archived mess: record and void still work.
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = m_d;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  r := app.record_manual_payment(mess_a, m_d, 900, 'cash', today, NULL, 'v26-arc-01');
  IF app.void_payment(mess_a, (r->>'paymentId')::uuid, 'wrong member', 'v26-arc-02')->>'voidedAt' IS NULL
     OR app.void_payment(mess_a, pd, 'left early', 'v26-arc-03')->>'voidedAt' IS NULL THEN
    RAISE EXCEPTION 'FAIL: left member in an archived mess';
  END IF;
  passed := passed + 3;

  -- Tenant B is untouched.
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE;
  IF EXISTS (SELECT 1 FROM app.payments WHERE mess_id = mess_b)
     OR EXISTS (SELECT 1 FROM app.audit_events WHERE mess_id = mess_b)
     OR EXISTS (SELECT 1 FROM app.idempotency_records WHERE mess_id = mess_b) THEN
    RAISE EXCEPTION 'FAIL: tenant B has rows';
  END IF;
  passed := passed + 1;

  RAISE EXCEPTION 'VERIFY 026 PASSED (rolled back): % checks', passed;
END $$;
