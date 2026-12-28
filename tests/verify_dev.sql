-- DEV DATABASE ONLY (mymess-dev). Never run on production.
-- Run the whole file. It ALWAYS ends with an error on purpose so that all test data rolls back.
-- Pass = message "VERIFY PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  owner_a uuid := gen_random_uuid(); owner_b uuid := gen_random_uuid(); cust uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  plan_a uuid := gen_random_uuid(); rev_a uuid := gen_random_uuid();
  mem uuid := gen_random_uuid(); sub uuid := gen_random_uuid();
  chg uuid := gen_random_uuid(); fin uuid := gen_random_uuid();
  pay uuid := gen_random_uuid(); alloc uuid := gen_random_uuid();
  bad text; passed int := 0; n int;
BEGIN
  INSERT INTO auth.users (id) VALUES (owner_a), (owner_b), (cust);
  SELECT count(*) INTO n FROM app.user_profiles WHERE user_id IN (owner_a, owner_b, cust);
  IF n <> 3 THEN RAISE EXCEPTION 'FAIL: profile trigger'; END IF;

  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'T-'||mess_a, 'Test A', 'published', now()),
    (mess_b, 'T-'||mess_b, 'Test B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, owner_a), (mess_b, owner_b);
  INSERT INTO app.plans (id, mess_id, name) VALUES (plan_a, mess_a, 'Monthly');
  INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type, monthly_fee_paise)
    VALUES (rev_a, plan_a, mess_a, 1, 'monthly_fixed', 300000);
  INSERT INTO app.plan_meal_slots VALUES (rev_a, mess_a, 2);
  UPDATE app.plan_revisions SET published_at = now() WHERE id = rev_a;
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at)
    VALUES (mem, mess_a, cust, 'active', now());
  INSERT INTO app.plan_subscriptions (id, mess_id, membership_id, plan_id, plan_revision_id)
    VALUES (sub, mess_a, mem, plan_a, rev_a);
  INSERT INTO app.plan_subscription_slots
    (mess_id, membership_id, plan_subscription_id, plan_revision_id, meal_slot_id)
    VALUES (mess_a, mem, sub, rev_a, 2);

  -- Mid-month join: 10 of 31 days of 300000 = 96774.19 -> 96774
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
    plan_subscription_id, plan_revision_id, billing_period)
    VALUES (chg, mess_a, mem, 'monthly_charge', 96774, sub, rev_a, '2026-12-01');
  INSERT INTO app.charge_details (ledger_entry_id, mess_id, membership_id, calculation_method,
    monthly_fee_paise, days_billed, total_days_in_month, rounding_method)
    VALUES (chg, mess_a, mem, 'daily_prorata', 300000, 10, 31, 'half_up');
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id)
    VALUES (pay, mess_a, mem, 100000, 'manual', owner_a);
  INSERT INTO app.payment_allocations (id, mess_id, membership_id, payment_id, ledger_entry_id, amount_paise)
    VALUES (alloc, mess_a, mem, pay, chg, 96774);

  -- Every statement below must be rejected.
  FOREACH bad IN ARRAY ARRAY[
    format('UPDATE app.ledger_entries SET amount_paise = 1 WHERE id = %L', chg),
    format('DELETE FROM app.ledger_entries WHERE id = %L', chg),
    format('UPDATE app.plan_revisions SET monthly_fee_paise = 1 WHERE id = %L', rev_a),
    format('INSERT INTO app.plan_meal_slots VALUES (%L, %L, 3)', rev_a, mess_a),
    format('INSERT INTO app.memberships (mess_id, customer_user_id) VALUES (%L, %L)', mess_a, owner_a),
    format('INSERT INTO app.memberships (mess_id, customer_user_id) VALUES (%L, %L)', mess_a, cust),
    format('INSERT INTO app.payments (mess_id, membership_id, amount_paise, source, recorded_by_user_id)
            VALUES (%L, %L, 100, ''manual'', %L)', mess_b, mem, owner_b),
    format('INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id, amount_paise)
            VALUES (%L, %L, %L, 5000)', mess_a, mem, pay),
    format('INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise,
            reverses_ledger_entry_id) VALUES (%L, %L, ''charge_reversal'', -96774, %L)', mess_a, mem, chg),
    format('INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise,
            plan_subscription_id, plan_revision_id, billing_period)
            VALUES (%L, %L, ''monthly_charge'', 300000, %L, %L, ''2027-01-01'');
            SET CONSTRAINTS ALL IMMEDIATE', mess_a, mem, sub, rev_a),
    format('UPDATE app.plan_subscriptions SET status = ''ended'', ended_at = now() WHERE id = %L;
            SET CONSTRAINTS ALL IMMEDIATE', sub)
  ] LOOP
    BEGIN
      EXECUTE bad;
      RAISE EXCEPTION 'FAIL: was allowed: %', bad USING ERRCODE = 'P0004';
    EXCEPTION
      WHEN assert_failure THEN RAISE;
      WHEN check_violation OR unique_violation OR foreign_key_violation OR restrict_violation THEN
        passed := passed + 1;
    END;
    SET CONSTRAINTS ALL DEFERRED;
  END LOOP;

  -- Mid-month leave: un-allocate, reverse, post the owner's frozen final fee, re-allocate.
  INSERT INTO app.allocation_reversals (mess_id, membership_id, allocation_id, amount_paise, reason)
    VALUES (mess_a, mem, alloc, 96774, 'final fee');
  INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise, reverses_ledger_entry_id)
    VALUES (mess_a, mem, 'charge_reversal', -96774, chg);
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
    plan_subscription_id, plan_revision_id, billing_period, replaces_ledger_entry_id, created_by_user_id)
    VALUES (fin, mess_a, mem, 'monthly_charge', 50000, sub, rev_a, '2026-12-01', chg, owner_a);
  INSERT INTO app.charge_details (ledger_entry_id, mess_id, membership_id, calculation_method,
    monthly_fee_paise, final_fee_paise)
    VALUES (fin, mess_a, mem, 'owner_final', 300000, 50000);
  SET CONSTRAINTS ALL IMMEDIATE;
  -- 025: the allocator has moved the returned money to the final fee.
  IF private.net_allocated_to_charge(fin) <> 50000 THEN RAISE EXCEPTION 'FAIL: final fee not allocated'; END IF;
  SELECT sum(amount_paise) INTO n FROM app.ledger_entries WHERE membership_id = mem;
  IF n <> 50000 THEN RAISE EXCEPTION 'FAIL: net charges = %', n; END IF;

  -- Security checks
  SELECT count(*) INTO n FROM pg_tables WHERE schemaname = 'app' AND NOT rowsecurity;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: % tables without RLS', n; END IF;
  IF has_schema_privilege('anon','app','USAGE') OR has_schema_privilege('authenticated','private','USAGE')
    THEN RAISE EXCEPTION 'FAIL: schema grants'; END IF;
  IF NOT has_function_privilege('anon','public.public_mess_catalog()','EXECUTE')
    THEN RAISE EXCEPTION 'FAIL: catalog grant'; END IF;
  SELECT count(*) INTO n FROM public.public_mess_catalog() WHERE mess_id IN (mess_a, mess_b);
  IF n <> 2 THEN RAISE EXCEPTION 'FAIL: catalog rows = %', n; END IF;

  RAISE EXCEPTION 'VERIFY PASSED (rolled back): % negative checks rejected, positive flow OK', passed;
END $$;
