-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 025.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 025 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); c uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  mess uuid := gen_random_uuid(); other uuid := gen_random_uuid();
  m_c uuid := gen_random_uuid(); m_d uuid := gen_random_uuid(); x uuid := gen_random_uuid();
  k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid(); k3 uuid := gen_random_uuid();
  k4 uuid := gen_random_uuid(); kd uuid := gen_random_uuid();
  p1 uuid := gen_random_uuid(); p2 uuid := gen_random_uuid(); p3 uuid := gen_random_uuid();
  rf uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  fn regprocedure; who text; t text; bad text; n int; passed int := 0;
  chg text := 'INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
    extra_id, quantity, unit_price_paise, ist_service_date, created_by_user_id, created_at)
    VALUES (%L, %L, %L, ''extra_charge'', %s, %L, %s, 1000, %L, %L, now() - %L::interval)';
  voi text := 'INSERT INTO app.payment_voids (mess_id, membership_id, payment_id, reason,
    created_by_user_id) VALUES (%L, %L, %L, ''wrong entry'', %L)';
  -- Net money on one charge / free credit of one payment.
  paid text := 'SELECT private.net_allocated_to_charge(%L)';
BEGIN
  -- Catalog and grants
  FOREACH fn IN ARRAY ARRAY['private.guard_payment_void()'::regprocedure,
      'private.allocate_credit(uuid,uuid)'::regprocedure,
      'private.allocate_after_change()'::regprocedure] LOOP
    IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
      RAISE EXCEPTION 'FAIL: % must be SECURITY DEFINER with an empty search_path', fn;
    END IF;
    FOREACH who IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
      IF has_function_privilege(who, fn, 'EXECUTE') THEN RAISE EXCEPTION 'FAIL: % can run %', who, fn; END IF;
    END LOOP;
    passed := passed + 1;
  END LOOP;
  FOREACH who IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
    IF has_table_privilege(who, 'app.payment_voids', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_any_column_privilege(who, 'app.payment_voids', 'SELECT, INSERT, UPDATE') THEN
      RAISE EXCEPTION 'FAIL: % has a privilege on payment_voids', who;
    END IF;
    passed := passed + 1;
  END LOOP;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'app.payment_voids'::regclass) THEN
    RAISE EXCEPTION 'FAIL: RLS is off';
  END IF;
  SELECT count(*) INTO n FROM pg_trigger WHERE tgname LIKE 'allocate\_on\_%' AND tgdeferrable AND tginitdeferred;
  IF n <> 4 THEN RAISE EXCEPTION 'FAIL: % deferred allocation triggers', n; END IF;
  passed := passed + 2;

  INSERT INTO auth.users (id) VALUES (a), (c), (d);
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess, 'V25AAA', 'A', 'published', now()), (other, 'V25BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess, a);
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at) VALUES
    (m_c, mess, c, 'active', now() - interval '30 days'),
    (m_d, mess, d, 'active', now() - interval '30 days');
  INSERT INTO app.extras (id, mess_id, name, price_paise) VALUES (x, mess, 'Curd', 1000);

  -- FIFO: k1 (3000, oldest), k2 (2000). d owes 1000 and must never get c's money.
  EXECUTE format(chg, k2, mess, m_c, 2000, x, 2, today, a, '2 hours');
  EXECUTE format(chg, k1, mess, m_c, 3000, x, 3, today, a, '3 hours');
  EXECUTE format(chg, kd, mess, m_d, 1000, x, 1, today, a, '4 hours');
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id, created_at)
    VALUES (p1, mess, m_c, 4000, 'manual', a, now() - interval '90 minutes');
  IF private.net_allocated_to_charge(k1) <> 0 THEN RAISE EXCEPTION 'FAIL: allocated before commit'; END IF;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.net_allocated_to_charge(k1) <> 3000 OR private.net_allocated_to_charge(k2) <> 1000
     OR private.net_allocated_to_charge(kd) <> 0 OR private.payment_credit(p1) <> 0 THEN
    RAISE EXCEPTION 'FAIL: FIFO after a payment';
  END IF;
  passed := passed + 1;

  -- Advance: the second payment covers the rest of k2 and keeps 4000; a later charge uses it.
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id, created_at)
    VALUES (p2, mess, m_c, 5000, 'manual', a, now() - interval '80 minutes');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.net_allocated_to_charge(k2) <> 2000 OR private.payment_credit(p2) <> 4000 THEN
    RAISE EXCEPTION 'FAIL: advance';
  END IF;
  EXECUTE format(chg, k3, mess, m_c, 6000, x, 6, today, a, '1 hour');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.net_allocated_to_charge(k3) <> 4000 OR private.payment_credit(p2) <> 0 THEN
    RAISE EXCEPTION 'FAIL: advance used by a new charge';
  END IF;
  passed := passed + 2;

  -- A second run adds nothing.
  SELECT count(*) INTO n FROM app.payment_allocations WHERE membership_id = m_c;
  PERFORM private.allocate_credit(mess, m_c);
  IF (SELECT count(*) FROM app.payment_allocations WHERE membership_id = m_c) <> n THEN
    RAISE EXCEPTION 'FAIL: not idempotent';
  END IF;
  passed := passed + 1;

  -- A reversed charge (the real owner function) returns credit, which moves to the next unpaid charge.
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.reverse_extra_charge(mess, k1, 'mistake', 'v25-rev-01');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.net_allocated_to_charge(k1) <> 0 OR private.net_allocated_to_charge(k3) <> 6000
     OR private.payment_credit(p1) <> 1000 THEN
    RAISE EXCEPTION 'FAIL: returned credit: k3 %, p1 %',
      private.net_allocated_to_charge(k3), private.payment_credit(p1);
  END IF;
  passed := passed + 1;

  -- Void is refused while the money is allocated, and for the wrong member or mess.
  FOREACH bad IN ARRAY ARRAY[
    format(voi, mess, m_c, p1, a),
    format(voi, mess, m_d, p1, a),
    format(voi, other, m_c, p1, a)
  ] LOOP
    BEGIN
      EXECUTE bad;
      RAISE EXCEPTION 'FAIL: was allowed: %', bad;
    EXCEPTION WHEN check_violation OR foreign_key_violation THEN passed := passed + 1;
    END;
  END LOOP;

  -- Void p1 for a member who left, in an archived mess: reverse its allocations, then void.
  -- Also in the list: p3 (3000) is free credit that must take over the uncovered money.
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id)
    VALUES (p3, mess, m_c, 3000, 'manual', a);
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = m_c;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess;
  INSERT INTO app.allocation_reversals (mess_id, membership_id, allocation_id, amount_paise, reason,
    created_by_user_id)
  SELECT al.mess_id, al.membership_id, al.id,
         al.amount_paise - COALESCE((SELECT sum(r.amount_paise) FROM app.allocation_reversals r
                                      WHERE r.allocation_id = al.id), 0), 'payment voided', a
    FROM app.payment_allocations al
   WHERE al.payment_id = p1
     AND al.amount_paise > COALESCE((SELECT sum(r.amount_paise) FROM app.allocation_reversals r
                                      WHERE r.allocation_id = al.id), 0);
  EXECUTE format(voi, mess, m_c, p1, a);
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  -- Charges left: k2 2000 + k3 6000 = 8000. Money left: p2 5000 + p3 3000.
  IF private.payment_credit(p1) <> 0 OR private.payment_credit(p2) <> 0 OR private.payment_credit(p3) <> 0
     OR private.net_allocated_to_charge(k2) <> 2000 OR private.net_allocated_to_charge(k3) <> 6000 THEN
    RAISE EXCEPTION 'FAIL: after void';
  END IF;
  passed := passed + 1;

  FOREACH bad IN ARRAY ARRAY[
    format(voi, mess, m_c, p1, a),
    format('INSERT INTO app.payment_allocations (mess_id, membership_id, payment_id, ledger_entry_id,
      amount_paise) VALUES (%L, %L, %L, %L, 1)', mess, m_c, p1, k3),
    format('INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id, amount_paise)
      VALUES (%L, %L, %L, 1)', mess, m_c, p1),
    format('UPDATE app.payment_voids SET reason = ''x'' WHERE payment_id = %L', p1),
    format('DELETE FROM app.payment_voids WHERE payment_id = %L', p1),
    'TRUNCATE app.payment_voids'
  ] LOOP
    BEGIN
      EXECUTE bad;
      RAISE EXCEPTION 'FAIL: was allowed: %', bad;
    EXCEPTION WHEN check_violation OR unique_violation OR restrict_violation THEN passed := passed + 1;
    END;
  END LOOP;

  -- A pending refund reserves credit (no allocation, no void); a failed one frees it again.
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id)
    VALUES (rf, mess, m_c, 700, 'manual', a);
  INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id, amount_paise)
    VALUES (mess, m_c, rf, 700);
  EXECUTE format(chg, k4, mess, m_c, 1000, x, 1, today, a, '0 hours');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.net_allocated_to_charge(k4) <> 0 THEN RAISE EXCEPTION 'FAIL: reserved credit was used'; END IF;
  BEGIN
    EXECUTE format(voi, mess, m_c, rf, a);
    RAISE EXCEPTION 'FAIL: voided a refunding payment';
  EXCEPTION WHEN check_violation THEN passed := passed + 1;
  END;
  UPDATE app.payment_refunds SET status = 'failed' WHERE payment_id = rf;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  IF private.net_allocated_to_charge(k4) <> 700 THEN RAISE EXCEPTION 'FAIL: failed refund'; END IF;
  passed := passed + 2;

  RAISE EXCEPTION 'VERIFY 025 PASSED (rolled back): % checks', passed;
END $$;
