-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 010.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 010 PASSED (rolled back)". Anything else = fail.
DO $$
DECLARE
  owner_a uuid := gen_random_uuid(); owner_b uuid := gen_random_uuid(); newbie uuid := gen_random_uuid();
  cust uuid := gen_random_uuid(); cust_b uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_a2 uuid := gen_random_uuid(); mess_a3 uuid := gen_random_uuid();
  mess_b uuid := gen_random_uuid();
  plan_a uuid := gen_random_uuid(); plan_a2 uuid := gen_random_uuid();
  rev_a uuid := gen_random_uuid(); rev_other uuid := gen_random_uuid(); rev_draft uuid := gen_random_uuid();
  mem uuid := gen_random_uuid(); mem_b uuid := gen_random_uuid(); sub uuid := gen_random_uuid();
  chg uuid := gen_random_uuid(); chg_b uuid := gen_random_uuid(); ext_b uuid := gen_random_uuid();
  pay uuid := gen_random_uuid(); fresh uuid := gen_random_uuid();
  f record; t text; bad text[]; n int; passed int := 0;
BEGIN
  -- Catalog checks on every function in schema private.
  FOR f IN SELECT p.oid, p.oid::regprocedure::text AS name, p.prosecdef, p.proconfig, p.proacl,
                  p.proowner, p.prorettype = 'trigger'::regtype AS is_trigger
           FROM pg_proc p WHERE p.pronamespace = 'private'::regnamespace LOOP
    IF f.is_trigger AND NOT f.prosecdef THEN RAISE EXCEPTION 'FAIL: % is not SECURITY DEFINER', f.name; END IF;
    IF f.proconfig IS DISTINCT FROM ARRAY['search_path=""'] THEN
      RAISE EXCEPTION 'FAIL: % search_path is %', f.name, f.proconfig;
    END IF;
    IF EXISTS (SELECT 1 FROM aclexplode(COALESCE(f.proacl, acldefault('f', f.proowner))) x
               WHERE x.grantee = 0 OR x.grantee IN (SELECT oid FROM pg_roles
                     WHERE rolname IN ('anon','authenticated','app_backend'))) THEN
      RAISE EXCEPTION 'FAIL: % is granted to PUBLIC or an API role', f.name;
    END IF;
    FOREACH t IN ARRAY ARRAY['anon','authenticated','app_backend'] LOOP
      IF has_function_privilege(t, f.oid, 'EXECUTE') THEN
        RAISE EXCEPTION 'FAIL: % can execute %', t, f.name;
      END IF;
    END LOOP;
  END LOOP;
  SELECT count(*) INTO n FROM pg_proc
    WHERE pronamespace = 'private'::regnamespace AND prorettype = 'trigger'::regtype
      AND proname IN ('forbid_change','guard_plan_revision','guard_plan_meal_slot','guard_mess_staff',
        'guard_owner_not_customer','check_slot_release','guard_ledger_insert','check_monthly_details',
        'guard_allocation','guard_allocation_reversal','guard_refund');
  IF n <> 11 THEN RAISE EXCEPTION 'FAIL: expected 11 guard functions, found %', n; END IF;

  -- Setup runs as the table owner, which bypasses RLS.
  INSERT INTO auth.users (id) VALUES (owner_a), (owner_b), (newbie), (cust), (cust_b);
  INSERT INTO app.messes (id, code, name)
    SELECT m, 'T-' || m, 'Test' FROM unnest(ARRAY[mess_a, mess_a2, mess_a3, mess_b]) m;
  INSERT INTO app.owner_mess_limits (owner_user_id, max_active_messes) VALUES (owner_a, 1);
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, owner_a), (mess_b, owner_b);
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at)
    VALUES (mem, mess_a, cust, 'active', now()), (mem_b, mess_b, cust_b, 'active', now());
  INSERT INTO app.plans (id, mess_id, name) VALUES (plan_a, mess_a, 'P1'), (plan_a2, mess_a, 'P2');
  -- Legacy two-draft fixture for this test only; the DROP is rolled back with everything else (014).
  DROP INDEX IF EXISTS app.ux_plan_revisions_one_draft;
  INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type, monthly_fee_paise)
    VALUES (rev_a, plan_a, mess_a, 1, 'monthly_fixed', 310000),
           (rev_draft, plan_a, mess_a, 2, 'monthly_fixed', 320000),
           (rev_other, plan_a2, mess_a, 1, 'monthly_fixed', 310000);
  INSERT INTO app.plan_meal_slots VALUES (rev_a, mess_a, 2), (rev_draft, mess_a, 2);
  UPDATE app.plan_revisions SET published_at = now() WHERE id = rev_a;
  INSERT INTO app.plan_subscriptions (id, mess_id, membership_id, plan_id, plan_revision_id)
    VALUES (sub, mess_a, mem, plan_a, rev_a);
  INSERT INTO app.extras (id, mess_id, name) VALUES (ext_b, mess_b, 'Curd');
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
    extra_id, quantity, unit_price_paise, ist_service_date)
    VALUES (chg_b, mess_b, mem_b, 'extra_charge', 1000, ext_b, 1, 1000, '2026-12-01');
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
    plan_subscription_id, plan_revision_id, billing_period)
    VALUES (chg, mess_a, mem, 'monthly_charge', 310000, sub, rev_a, '2026-12-01');
  INSERT INTO app.charge_details (ledger_entry_id, mess_id, membership_id, calculation_method,
    monthly_fee_paise, days_billed, total_days_in_month, rounding_method)
    VALUES (chg, mess_a, mem, 'daily_prorata', 310000, 31, 31, 'half_up');
  INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id)
    VALUES (pay, mess_a, mem, 5000, 'manual', owner_a);
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;

  -- TEMPORARY write access, rolled back with everything else: app_backend may write
  -- but has no SELECT policy on these tables, so RLS hides every row from it.
  FOREACH t IN ARRAY ARRAY['mess_staff','memberships','plan_meal_slots','ledger_entries',
                           'charge_details','payment_allocations','payment_refunds'] LOOP
    EXECUTE format('GRANT INSERT ON app.%I TO app_backend', t);
    IF t NOT IN ('mess_staff','memberships') THEN
      EXECUTE format('GRANT SELECT ON app.%I TO app_backend', t);
    END IF;
    EXECUTE format('CREATE POLICY verify_insert ON app.%I FOR INSERT TO app_backend WITH CHECK (true)', t);
  END LOOP;
  GRANT SELECT, UPDATE ON app.plan_revisions TO app_backend;
  EXECUTE format('CREATE POLICY verify_select ON app.plan_revisions FOR SELECT TO app_backend USING (id = %L)', rev_draft);
  CREATE POLICY verify_update ON app.plan_revisions FOR UPDATE TO app_backend USING (true) WITH CHECK (true);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  -- A context that owns nothing.
  PERFORM set_config('app.user_id', gen_random_uuid()::text, true);
  -- Temporary objects named like types must not capture the guards' declarations.
  CREATE TEMP TABLE uuid (x int);
  CREATE TEMP TABLE text (x int);

  IF (SELECT count(*) FROM app.plan_meal_slots) + (SELECT count(*) FROM app.ledger_entries) <> 0 THEN
    RAISE EXCEPTION 'FAIL: rows are not hidden, the test proves nothing';
  END IF;

  -- Each entry is "expected SQLSTATE|part of the guard message|statement".
  bad := ARRAY[
    format('23514|mess limit|INSERT INTO app.mess_staff (mess_id, user_id) VALUES (%L, %L)', mess_a2, owner_a),
    format('23514|owner cannot be a customer|INSERT INTO app.memberships (mess_id, customer_user_id) VALUES (%L, %L)', mess_a, owner_a),
    format('23001|published revision are immutable|INSERT INTO app.plan_meal_slots VALUES (%L, %L, 3)', rev_a, mess_a),
    format('23514|does not belong to the subscription plan|INSERT INTO app.ledger_entries (mess_id, membership_id,
      entry_type, amount_paise, plan_subscription_id, plan_revision_id, billing_period)
      VALUES (%L, %L, ''monthly_charge'', 310000, %L, %L, ''2027-01-01'')', mess_a, mem, sub, rev_other),
    format('23503|ledger entry not found|INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type,
      amount_paise, reverses_ledger_entry_id) VALUES (%L, %L, ''charge_reversal'', -1, %L)', mess_a, mem, chg_b),
    format('23503|membership not found|INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id,
      amount_paise) VALUES (%L, %L, %L, 1)', mess_a, mem_b, pay),
    format('23514|exceeds available payment credit|INSERT INTO app.payment_allocations (mess_id, membership_id,
      payment_id, ledger_entry_id, amount_paise) VALUES (%L, %L, %L, %L, 5001)', mess_a, mem, pay, chg),
    format('23514|exceeds unallocated credit|INSERT INTO app.payment_refunds (mess_id, membership_id, payment_id,
      amount_paise) VALUES (%L, %L, %L, 5001)', mess_a, mem, pay),
    format('23514|has no charge_details|INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type,
      amount_paise, plan_subscription_id, plan_revision_id, billing_period)
      VALUES (%L, %L, ''monthly_charge'', 310000, %L, %L, ''2027-02-01'');
      SET CONSTRAINTS ALL IMMEDIATE', mess_a, mem, sub, rev_a),
    '42501|permission denied|SELECT private.charge_net(gen_random_uuid())'
  ];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE substr(t, length(split_part(t, '|', 1)) + length(split_part(t, '|', 2)) + 3);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) OR strpos(SQLERRM, split_part(t, '|', 2)) = 0 THEN
        RAISE EXCEPTION 'FAIL: wrong error [%] % for %', SQLSTATE, SQLERRM, t;
      END IF;
      passed := passed + 1;
    END;
    SET CONSTRAINTS ALL DEFERRED;
  END LOOP;

  -- Valid writes still pass, although the guards' rows are invisible to the caller.
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a2, newbie);
  UPDATE app.plan_revisions SET published_at = now() WHERE id = rev_draft;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL: could not publish a revision with slots'; END IF;
  INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
    plan_subscription_id, plan_revision_id, billing_period)
    VALUES (fresh, mess_a, mem, 'monthly_charge', 310000, sub, rev_a, '2027-03-01');
  INSERT INTO app.charge_details (ledger_entry_id, mess_id, membership_id, calculation_method,
    monthly_fee_paise, days_billed, total_days_in_month, rounding_method)
    VALUES (fresh, mess_a, mem, 'daily_prorata', 310000, 31, 31, 'half_up');
  SET CONSTRAINTS ALL IMMEDIATE;

  RESET ROLE;
  IF NOT EXISTS (SELECT 1 FROM app.owner_mess_limits WHERE owner_user_id = newbie) THEN
    RAISE EXCEPTION 'FAIL: limit row was not created for a new owner';
  END IF;

  RAISE EXCEPTION 'VERIFY 010 PASSED (rolled back): % forbidden statements rejected', passed;
END $$;
