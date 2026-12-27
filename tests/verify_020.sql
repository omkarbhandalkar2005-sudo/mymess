-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 020.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 020 PASSED (rolled back)". Anything else = fail.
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
  s_new uuid := gen_random_uuid(); s_end uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  fns regprocedure[] := ARRAY['app.record_tiffin(uuid,uuid,date,text,boolean,text)'::regprocedure,
    'app.list_tiffin_entries(uuid,uuid,date,date,integer,uuid)'::regprocedure];
  fn regprocedure; t text; msg text; bad text[]; missing text[] := '{}';
  first jsonb; again jsonb; extra jsonb; unpriced jsonb; list jsonb; n int; passed int := 0;
  setq text := 'SELECT app.record_tiffin(%L, %L, %L, %L, %L, %L)';
  getq text := 'SELECT app.list_tiffin_entries(%L, %L, %L, %L, %L, %L)';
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
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'app.tiffin_entries'::regclass) THEN
    RAISE EXCEPTION 'FAIL: RLS is off';
  END IF;
  FOREACH t IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
    IF has_table_privilege(t, 'app.tiffin_entries', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_any_column_privilege(t, 'app.tiffin_entries', 'SELECT, INSERT, UPDATE') THEN
      RAISE EXCEPTION 'FAIL: % has a privilege on app.tiffin_entries', t;
    END IF;
  END LOOP;
  passed := passed + 2;

  -- a owns mess A, b owns mess B. In A: c (per_tiffin lunch, monthly dinner), d (started today),
  -- e (ended subscription). f is a stranger.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d), (e), (f);
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V20AAA', 'A', 'published', now()), (mess_b, 'V20BBB', 'B', 'published', now());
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
    (s_new, mess_a, m_d, plan_pt, rev_pt, 'active', now(), NULL),
    (s_end, mess_a, m_e, plan_pt, rev_pt, 'ended', now() - interval '30 days', now());
  INSERT INTO app.plan_subscription_slots (mess_id, membership_id, plan_subscription_id,
    plan_revision_id, meal_slot_id) VALUES
    (mess_a, m_c, s_pt, rev_pt, 2), (mess_a, m_c, s_mf, rev_mf, 3), (mess_a, m_d, s_new, rev_pt, 2);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);

  -- Per-tiffin: base, replay, additional. Monthly-fixed: unpriced. Both ends of the window.
  first := app.record_tiffin(mess_a, s_pt, today, 'lunch', false, 'v20-key-base');
  IF (first->'charge'->>'amountPaise')::int <> 7000 OR (first->>'additional')::boolean
     OR first->>'serviceDate' <> to_char(today, 'YYYY-MM-DD') THEN
    RAISE EXCEPTION 'FAIL: base %', first;
  END IF;
  again := app.record_tiffin(mess_a, s_pt, today, 'lunch', false, 'v20-key-base');
  IF again <> first THEN RAISE EXCEPTION 'FAIL: replay differs'; END IF;
  extra := app.record_tiffin(mess_a, s_pt, today, 'lunch', true, 'v20-key-extra');
  IF (extra->'charge'->>'amountPaise')::int <> 7000 OR NOT (extra->>'additional')::boolean THEN
    RAISE EXCEPTION 'FAIL: additional %', extra;
  END IF;
  PERFORM app.record_tiffin(mess_a, s_pt, today, 'lunch', true, 'v20-key-extra2');
  PERFORM app.record_tiffin(mess_a, s_pt, today - 7, 'lunch', false, 'v20-key-old');
  unpriced := app.record_tiffin(mess_a, s_mf, today, 'dinner', false, 'v20-key-monthly');
  IF unpriced->'charge' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL: monthly priced %', unpriced; END IF;
  PERFORM app.record_tiffin(mess_a, s_new, today, 'lunch', false, 'v20-key-new');
  SET CONSTRAINTS ALL IMMEDIATE;  -- run the deferred charge checks before the rollback
  SET CONSTRAINTS ALL DEFERRED;
  RESET ROLE;
  SELECT count(*) INTO n FROM app.tiffin_entries WHERE mess_id = mess_a;
  IF n <> 6 THEN RAISE EXCEPTION 'FAIL: % entries, expected 6', n; END IF;
  SELECT count(*) INTO n FROM app.ledger_entries WHERE mess_id = mess_a AND entry_type = 'tiffin_charge';
  IF n <> 3 THEN RAISE EXCEPTION 'FAIL: % base charges, expected 3', n; END IF;
  SELECT count(*) INTO n FROM app.ledger_entries
   WHERE mess_id = mess_a AND entry_type = 'additional_tiffin_charge';
  IF n <> 2 THEN RAISE EXCEPTION 'FAIL: % additional charges, expected 2', n; END IF;
  SELECT count(*) INTO n FROM app.audit_events
   WHERE mess_id = mess_a AND actor_user_id = a AND action = 'tiffin.recorded';
  IF n <> 6 THEN RAISE EXCEPTION 'FAIL: % audit events, expected 6', n; END IF;
  passed := passed + 9;
  SET LOCAL ROLE app_backend;

  -- Refused writes: "SQLSTATE|statement". Each one gets a new key.
  bad := ARRAY[
    'MM001|' || format(setq, mess_a, s_pt, today, 'lunch', true, 'v20-key-base'),
    'MM015|' || format(setq, mess_a, s_pt, today, 'lunch', false, 'v20-bad-01'),
    'MM015|' || format(setq, mess_a, s_mf, today, 'dinner', false, 'v20-bad-02'),
    'MM016|' || format(setq, mess_a, s_mf, today, 'dinner', true, 'v20-bad-03'),
    'MM017|' || format(setq, mess_a, s_pt, today - 1, 'lunch', true, 'v20-bad-04'),
    'MM014|' || format(setq, mess_a, s_pt, today + 1, 'lunch', false, 'v20-bad-05'),
    'MM014|' || format(setq, mess_a, s_pt, today - 8, 'lunch', false, 'v20-bad-06'),
    'MM014|' || format(setq, mess_a, s_new, today - 1, 'lunch', false, 'v20-bad-07'),
    'MM018|' || format(setq, mess_a, s_end, today, 'lunch', false, 'v20-bad-08'),
    'MM019|' || format(setq, mess_a, s_pt, today, 'dinner', false, 'v20-bad-09'),
    '22023|' || format(setq, mess_a, s_pt, today, 'brunch', false, 'v20-bad-10'),
    '22023|' || format(setq, mess_a, s_pt, NULL, 'lunch', false, 'v20-bad-11'),
    '22023|' || format(setq, mess_a, s_pt, today, 'lunch', NULL, 'v20-bad-12'),
    '22023|' || format(setq, mess_a, s_pt, today, 'lunch', false, 'short'),
    '22023|' || format(getq, mess_a, NULL, NULL, NULL, 0, NULL),
    '22023|' || format(getq, mess_a, NULL, NULL, NULL, 101, NULL),
    '22023|' || format(getq, mess_a, NULL, today, today - 1, 10, NULL),
    '22023|' || format(getq, mess_a, NULL, NULL, NULL, 10, gen_random_uuid()),
    '42501|SELECT * FROM app.tiffin_entries',
    '42501|DELETE FROM app.tiffin_entries'];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- Lists: owner sees all, newest date first; filters and paging; a customer sees only their own.
  list := app.list_tiffin_entries(mess_a, NULL, NULL, NULL, 100, NULL);
  IF jsonb_array_length(list) <> 6 OR list->5->>'serviceDate' <> to_char(today - 7, 'YYYY-MM-DD') THEN
    RAISE EXCEPTION 'FAIL: owner list %', list;
  END IF;
  IF app.list_tiffin_entries(mess_a, NULL, NULL, NULL, 2, (list->1->>'id')::uuid)
     <> jsonb_build_array(list->2, list->3) THEN
    RAISE EXCEPTION 'FAIL: page';
  END IF;
  IF jsonb_array_length(app.list_tiffin_entries(mess_a, m_d, NULL, NULL, 100, NULL)) <> 1
     OR jsonb_array_length(app.list_tiffin_entries(mess_a, NULL, today - 7, today - 1, 100, NULL)) <> 1 THEN
    RAISE EXCEPTION 'FAIL: filters';
  END IF;
  PERFORM set_config('app.user_id', c::text, true);
  again := app.list_tiffin_entries(mess_a, NULL, NULL, NULL, 100, NULL);
  IF jsonb_array_length(again) <> 5 OR again <> app.list_tiffin_entries(mess_a, m_c, NULL, NULL, 100, NULL)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(again) x WHERE x->>'membershipId' <> m_c::text) THEN
    RAISE EXCEPTION 'FAIL: customer list %', again;
  END IF;
  passed := passed + 4;

  -- Every "not yours" answer is the same P0002: "user|statement".
  bad := ARRAY[
    b::text || '|' || format(setq, mess_a, s_pt, today, 'lunch', false, 'v20-nf-01'),
    c::text || '|' || format(setq, mess_a, s_pt, today, 'lunch', false, 'v20-nf-02'),
    f::text || '|' || format(setq, mess_a, s_pt, today, 'brunch', false, 'x'),
    b::text || '|' || format(setq, mess_b, s_pt, today, 'lunch', false, 'v20-nf-03'),
    a::text || '|' || format(setq, mess_a, gen_random_uuid(), today, 'lunch', false, 'v20-nf-04'),
    b::text || '|' || format(getq, mess_a, NULL, NULL, NULL, 10, NULL),
    f::text || '|' || format(getq, mess_a, NULL, NULL, NULL, 0, NULL),
    c::text || '|' || format(getq, mess_a, m_d, NULL, NULL, 10, NULL),
    c::text || '|' || format(getq, mess_b, NULL, NULL, NULL, 10, NULL),
    b::text || '|' || format(getq, mess_b, m_c, NULL, NULL, 10, NULL),
    a::text || '|' || format(getq, gen_random_uuid(), NULL, NULL, NULL, 10, NULL)];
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

  -- The table's own guards hold even for the table owner.
  RESET ROLE;
  FOREACH msg IN ARRAY ARRAY[
    format('UPDATE app.tiffin_entries SET is_additional = true WHERE mess_id = %L', mess_a),
    format('DELETE FROM app.tiffin_entries WHERE mess_id = %L', mess_a)] LOOP
    BEGIN
      EXECUTE msg;
      RAISE EXCEPTION 'FAIL: was allowed: %', msg;
    EXCEPTION WHEN restrict_violation THEN
      passed := passed + 1;
    END;
  END LOOP;
  -- A per_tiffin entry without its charge fails the deferred check.
  BEGIN
    INSERT INTO app.tiffin_entries (mess_id, membership_id, plan_subscription_id, plan_revision_id,
      ist_service_date, meal_slot_id, created_by_user_id)
    VALUES (mess_a, m_c, s_pt, rev_pt, today - 2, 2, a);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'FAIL: unpriced per_tiffin entry';
  EXCEPTION WHEN check_violation THEN
    passed := passed + 1;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise,
      plan_subscription_id, plan_revision_id, ist_service_date, meal_slot_id, unit_price_paise)
    VALUES (mess_a, m_c, 'additional_tiffin_charge', 100, s_mf, rev_mf, today, 3, 100);
    RAISE EXCEPTION 'FAIL: additional charge on monthly_fixed';
  EXCEPTION WHEN check_violation THEN
    passed := passed + 1;
  END;

  -- Ended membership loses the list; an archived mess takes no tiffin but can be read.
  UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = m_d;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', d::text, true);
  BEGIN
    PERFORM app.list_tiffin_entries(mess_a, NULL, NULL, NULL, 10, NULL);
    RAISE EXCEPTION 'FAIL: former member can read';
  EXCEPTION WHEN no_data_found THEN
    passed := passed + 1;
  END;
  PERFORM set_config('app.user_id', a::text, true);
  BEGIN
    PERFORM app.record_tiffin(mess_a, s_pt, today - 3, 'lunch', false, 'v20-arch-01');
    RAISE EXCEPTION 'FAIL: wrote to an archived mess';
  EXCEPTION WHEN sqlstate 'MM002' THEN
    passed := passed + 1;
  END;
  IF jsonb_array_length(app.list_tiffin_entries(mess_a, NULL, NULL, NULL, 100, NULL)) <> 6 THEN
    RAISE EXCEPTION 'FAIL: archived read';
  END IF;
  passed := passed + 1;

  RAISE EXCEPTION 'VERIFY 020 PASSED (rolled back): % checks', passed;
END $$;
