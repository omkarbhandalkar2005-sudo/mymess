-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 023.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 023 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); e uuid := gen_random_uuid(); f uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  m_c uuid := gen_random_uuid(); m_d uuid := gen_random_uuid(); m_e uuid := gen_random_uuid();
  m_b uuid := gen_random_uuid(); x_old uuid := gen_random_uuid();
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  fns regprocedure[] := ARRAY['app.create_extra(uuid,text,bigint,text)'::regprocedure,
    'app.update_extra(uuid,uuid,text,bigint,boolean,text)'::regprocedure,
    'app.list_extras(uuid,integer,uuid)'::regprocedure,
    'app.record_extra_charge(uuid,uuid,uuid,integer,date,text,text)'::regprocedure];
  fn regprocedure; t text; who text; bad text[]; missing text[] := '{}';
  r jsonb; ch jsonb; res jsonb; n int; total bigint; passed int := 0;
  x1 uuid; x2 uuid; xb uuid;
  cre text := 'SELECT app.create_extra(%L, %L, %L, %L)';
  upd text := 'SELECT app.update_extra(%L, %L, %L, %L, %L, %L)';
  lst text := 'SELECT app.list_extras(%L, %L, %L)';
  chg text := 'SELECT app.record_extra_charge(%L, %L, %L, %L, %L, %L, %L)';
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
  FOREACH t IN ARRAY ARRAY['app.extras', 'app.membership_extras', 'app.ledger_entries'] LOOP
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
  IF has_function_privilege('app_backend', 'private.extra_json(app.extras)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: app_backend can run a helper';
  END IF;
  passed := passed + 1;

  -- a owns mess A, b owns mess B. In A: c and d are active, e has left. f is a stranger and, in B,
  -- a member. x_old is an extra made before 023 (no price).
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d), (e), (f);
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES
    (mess_a, 'V23AAA', 'A', 'published', now()), (mess_b, 'V23BBB', 'B', 'published', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at, left_at) VALUES
    (m_c, mess_a, c, 'active', now() - interval '30 days', NULL),
    (m_d, mess_a, d, 'active', now(), NULL),
    (m_e, mess_a, e, 'left', now() - interval '30 days', now()),
    (m_b, mess_b, f, 'active', now(), NULL);
  INSERT INTO app.extras (id, mess_id, name, created_at)
    VALUES (x_old, mess_a, 'Old', now() - interval '1 day');

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  -- Create and replay
  PERFORM set_config('app.user_id', b::text, true);
  xb := (app.create_extra(mess_b, 'Curd', 1500, 'v23-crb-01')->>'id')::uuid;
  PERFORM set_config('app.user_id', a::text, true);
  r := app.create_extra(mess_a, '  Curd  ', 1000, 'v23-cre-01');
  x1 := (r->>'id')::uuid;
  IF r->>'name' <> 'Curd' OR (r->>'pricePaise')::int <> 1000 OR NOT (r->>'active')::boolean
     OR app.create_extra(mess_a, 'Curd', 1000, 'v23-cre-01') <> r THEN
    RAISE EXCEPTION 'FAIL: create %', r;
  END IF;
  x2 := (app.create_extra(mess_a, 'Papad', 10000000, 'v23-cre-02')->>'id')::uuid;
  passed := passed + 3;

  -- Refused writes: "SQLSTATE|statement"
  bad := ARRAY[
    'MM001|' || format(cre, mess_a, 'Curd', 1100, 'v23-cre-01'),
    'MM025|' || format(cre, mess_a, ' curd ', 1000, 'v23-bad-01'),
    'MM025|' || format(upd, mess_a, x2, 'CURD', NULL, NULL, 'v23-bad-02'),
    '22023|' || format(cre, mess_a, '   ', 1000, 'v23-bad-03'),
    '22023|' || format(cre, mess_a, repeat('x', 81), 1000, 'v23-bad-04'),
    '22023|' || format(cre, mess_a, E'a\nb', 1000, 'v23-bad-05'),
    '22023|' || format(cre, mess_a, 'Ghee', 0, 'v23-bad-06'),
    '22023|' || format(cre, mess_a, 'Ghee', 10000001, 'v23-bad-07'),
    '22023|' || format(cre, mess_a, 'Ghee', NULL, 'v23-bad-08'),
    '22023|' || format(cre, mess_a, 'Ghee', 100, 'short'),
    '22023|' || format(upd, mess_a, x1, NULL, NULL, NULL, 'v23-bad-09'),
    '22023|' || format(upd, mess_a, x1, '', NULL, NULL, 'v23-bad-10'),
    '22023|' || format(upd, mess_a, x1, NULL, -5, NULL, 'v23-bad-11'),
    '22023|' || format(upd, mess_a, x_old, 'Older', NULL, NULL, 'v23-bad-12'),
    'MM023|' || format(chg, mess_a, m_c, x_old, 1, NULL, NULL, 'v23-bad-13'),
    '22023|' || format(chg, mess_a, m_c, x1, 0, NULL, NULL, 'v23-bad-14'),
    '22023|' || format(chg, mess_a, m_c, x1, 101, NULL, NULL, 'v23-bad-15'),
    '22023|' || format(chg, mess_a, m_c, x1, 1, 'infinity', NULL, 'v23-bad-16'),
    '22023|' || format(chg, mess_a, m_c, x1, 1, NULL, repeat('n', 201), 'v23-bad-17'),
    'MM014|' || format(chg, mess_a, m_c, x1, 1, today + 1, NULL, 'v23-bad-18'),
    'MM014|' || format(chg, mess_a, m_c, x1, 1, today - 8, NULL, 'v23-bad-19'),
    'MM014|' || format(chg, mess_a, m_d, x1, 1, today - 1, NULL, 'v23-bad-20'),  -- before joining
    'MM024|' || format(chg, mess_a, m_e, x1, 1, NULL, NULL, 'v23-bad-21'),
    '22023|' || format(lst, mess_a, 0, NULL),
    '22023|' || format(lst, mess_a, 101, NULL),
    '22023|' || format(lst, mess_a, 10, xb),
    '42501|SELECT * FROM app.extras',
    '42501|SELECT * FROM app.ledger_entries'];
  FOREACH t IN ARRAY bad LOOP
    BEGIN
      EXECUTE split_part(t, '|', 2);
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> split_part(t, '|', 1) THEN RAISE EXCEPTION 'FAIL: [%] % for %', SQLSTATE, SQLERRM, t; END IF;
      passed := passed + 1;
    END;
  END LOOP;

  -- A charge, its replay, and the price staying frozen after a catalogue change
  ch := app.record_extra_charge(mess_a, m_c, x1, 3, NULL, '  with lunch ', 'v23-chg-01');
  IF (ch->>'amountPaise')::int <> 3000 OR (ch->>'unitPricePaise')::int <> 1000
     OR ch->>'serviceDate' <> to_char(today, 'YYYY-MM-DD') OR ch->>'note' <> 'with lunch'
     OR app.record_extra_charge(mess_a, m_c, x1, 3, NULL, 'with lunch', 'v23-chg-01') <> ch THEN
    RAISE EXCEPTION 'FAIL: charge %', ch;
  END IF;
  r := app.update_extra(mess_a, x1, NULL, 1200, NULL, 'v23-upd-01');
  IF (r->>'pricePaise')::int <> 1200 OR r->>'name' <> 'Curd'
     OR app.update_extra(mess_a, x1, NULL, 1200, NULL, 'v23-upd-01') <> r
     OR app.record_extra_charge(mess_a, m_c, x1, 3, NULL, 'with lunch', 'v23-chg-01') <> ch THEN
    RAISE EXCEPTION 'FAIL: price change %', r;
  END IF;
  res := app.record_extra_charge(mess_a, m_c, x1, 1, today - 7, NULL, 'v23-chg-02');
  IF (res->>'amountPaise')::int <> 1200 OR res->'note' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL: new price %', res;
  END IF;
  r := app.update_extra(mess_a, x1, NULL, 1200, NULL, 'v23-upd-02');  -- unchanged: no audit event
  passed := passed + 4;
  BEGIN
    PERFORM app.record_extra_charge(mess_a, m_c, x1, 2, NULL, 'with lunch', 'v23-chg-01');
    RAISE EXCEPTION 'FAIL: reused charge key';
  EXCEPTION WHEN sqlstate 'MM001' THEN passed := passed + 1;
  END;
  BEGIN
    PERFORM app.update_extra(mess_a, x1, NULL, 1300, NULL, 'v23-upd-01');
    RAISE EXCEPTION 'FAIL: reused update key';
  EXCEPTION WHEN sqlstate 'MM001' THEN passed := passed + 1;
  END;

  -- Deactivate: owner still sees it, members do not, and it cannot be charged.
  IF (app.update_extra(mess_a, x2, NULL, NULL, false, 'v23-upd-03')->>'active')::boolean THEN
    RAISE EXCEPTION 'FAIL: deactivate';
  END IF;
  IF jsonb_array_length(app.list_extras(mess_a, 100, NULL)) <> 3 THEN
    RAISE EXCEPTION 'FAIL: owner list';
  END IF;
  PERFORM set_config('app.user_id', c::text, true);
  res := app.list_extras(mess_a, 100, NULL);
  IF jsonb_array_length(res) <> 1 OR res->0->>'id' <> x1::text
     OR app.list_extras(mess_a, 100, x2) IS NULL THEN  -- a deactivated row stays a valid cursor
    RAISE EXCEPTION 'FAIL: member list %', res;
  END IF;
  PERFORM set_config('app.user_id', a::text, true);
  res := app.list_extras(mess_a, 1, NULL);
  IF jsonb_array_length(res) <> 1
     OR jsonb_array_length(app.list_extras(mess_a, 100, (res->0->>'id')::uuid)) <> 2 THEN
    RAISE EXCEPTION 'FAIL: pages %', res;
  END IF;
  passed := passed + 4;
  BEGIN
    PERFORM app.record_extra_charge(mess_a, m_c, x2, 1, NULL, NULL, 'v23-chg-03');
    RAISE EXCEPTION 'FAIL: inactive extra charged';
  EXCEPTION WHEN sqlstate 'MM023' THEN passed := passed + 1;
  END;
  -- The name of an inactive extra is free again, and then blocks reactivation.
  PERFORM app.create_extra(mess_a, 'Papad', 500, 'v23-cre-03');
  BEGIN
    PERFORM app.update_extra(mess_a, x2, NULL, NULL, true, 'v23-upd-04');
    RAISE EXCEPTION 'FAIL: duplicate active name';
  EXCEPTION WHEN sqlstate 'MM025' THEN passed := passed + 1;
  END;
  -- A legacy row becomes chargeable once it has a price.
  PERFORM app.update_extra(mess_a, x_old, NULL, 700, NULL, 'v23-upd-05');
  PERFORM app.record_extra_charge(mess_a, m_c, x_old, 1, NULL, NULL, 'v23-chg-04');
  passed := passed + 1;

  -- Tenant isolation and one not-found answer: "user|statement"
  bad := ARRAY[
    b::text || '|' || format(cre, mess_a, 'Ghee', 100, 'v23-nf-01'),
    c::text || '|' || format(cre, mess_a, 'Ghee', 100, 'v23-nf-02'),
    f::text || '|' || format(cre, gen_random_uuid(), 'Ghee', 100, 'v23-nf-03'),
    b::text || '|' || format(upd, mess_a, x1, NULL, 1, NULL, 'v23-nf-04'),
    c::text || '|' || format(upd, mess_a, x1, NULL, 1, NULL, 'v23-nf-05'),
    a::text || '|' || format(upd, mess_a, xb, NULL, 1, NULL, 'v23-nf-06'),
    a::text || '|' || format(upd, mess_a, gen_random_uuid(), NULL, 1, NULL, 'v23-nf-07'),
    b::text || '|' || format(upd, mess_b, x1, NULL, 1, NULL, 'v23-nf-08'),
    c::text || '|' || format(chg, mess_a, m_c, x1, 1, NULL, NULL, 'v23-nf-09'),
    b::text || '|' || format(chg, mess_a, m_c, x1, 1, NULL, NULL, 'v23-nf-10'),
    a::text || '|' || format(chg, mess_a, m_b, x1, 1, NULL, NULL, 'v23-nf-11'),
    a::text || '|' || format(chg, mess_a, m_c, xb, 1, NULL, NULL, 'v23-nf-12'),
    a::text || '|' || format(chg, mess_a, gen_random_uuid(), x1, 1, NULL, NULL, 'v23-nf-13'),
    a::text || '|' || format(chg, mess_a, m_c, gen_random_uuid(), 1, NULL, NULL, 'v23-nf-14'),
    b::text || '|' || format(chg, mess_b, m_c, xb, 1, NULL, NULL, 'v23-nf-15'),
    b::text || '|' || format(lst, mess_a, 10, NULL),
    e::text || '|' || format(lst, mess_a, 10, NULL),
    f::text || '|' || format(lst, mess_a, 0, NULL),
    c::text || '|' || format(lst, mess_b, 10, NULL),
    a::text || '|' || format(lst, gen_random_uuid(), 10, NULL)];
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
  BEGIN
    PERFORM app.list_extras(mess_a, 10, NULL);
    RAISE EXCEPTION 'FAIL: no user';
  EXCEPTION WHEN invalid_authorization_specification THEN passed := passed + 1;
  END;

  -- Ledger, audit and immutability, seen as the table owner
  RESET ROLE;
  SET CONSTRAINTS ALL IMMEDIATE;
  SELECT count(*), sum(amount_paise) INTO n, total FROM app.ledger_entries
   WHERE mess_id = mess_a AND entry_type = 'extra_charge' AND created_by_user_id = a;
  IF n <> 3 OR total <> 3000 + 1200 + 700 THEN RAISE EXCEPTION 'FAIL: ledger % %', n, total; END IF;
  IF EXISTS (SELECT 1 FROM app.ledger_entries WHERE mess_id = mess_b) THEN
    RAISE EXCEPTION 'FAIL: a row in mess B';
  END IF;
  -- 3 creates, 3 updates that changed something (price, deactivate, legacy price), 3 charges.
  IF (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND action = 'extra.created') <> 3
     OR (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND action = 'extra.updated') <> 3
     OR (SELECT count(*) FROM app.audit_events WHERE mess_id = mess_a AND action = 'extra.charged') <> 3 THEN
    RAISE EXCEPTION 'FAIL: audit events';
  END IF;
  passed := passed + 3;
  BEGIN
    UPDATE app.ledger_entries SET unit_price_paise = 1 WHERE id = (ch->>'ledgerEntryId')::uuid;
    RAISE EXCEPTION 'FAIL: ledger row changed';
  EXCEPTION WHEN restrict_violation THEN passed := passed + 1;
  END;

  -- Archived mess: reads and replays work, every new write is refused.
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  FOREACH t IN ARRAY ARRAY[
    format(cre, mess_a, 'Ghee', 100, 'v23-arc-01'),
    format(upd, mess_a, x1, NULL, 1, NULL, 'v23-arc-02'),
    format(chg, mess_a, m_c, x1, 1, NULL, NULL, 'v23-arc-03')] LOOP
    BEGIN
      EXECUTE t;
      RAISE EXCEPTION 'FAIL: was allowed: %', t;
    EXCEPTION WHEN sqlstate 'MM002' THEN passed := passed + 1;
    END;
  END LOOP;
  IF app.record_extra_charge(mess_a, m_c, x1, 3, NULL, 'with lunch', 'v23-chg-01') <> ch
     OR jsonb_array_length(app.list_extras(mess_a, 100, NULL)) <> 4 THEN
    RAISE EXCEPTION 'FAIL: archived replay or list';
  END IF;
  PERFORM set_config('app.user_id', c::text, true);
  IF jsonb_array_length(app.list_extras(mess_a, 100, NULL)) <> 3 THEN
    RAISE EXCEPTION 'FAIL: archived member list';
  END IF;
  passed := passed + 2;

  RAISE EXCEPTION 'VERIFY 023 PASSED (rolled back): % checks', passed;
END $$;
