-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 019.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 019 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  d uuid := gen_random_uuid(); e uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid();
  fns regprocedure[] := ARRAY['app.set_menu_entry(uuid,integer,text,text,text)'::regprocedure,
                              'app.list_weekly_menu(uuid)'::regprocedure];
  fn regprocedure; t text; msg text; bad text[]; missing text[] := '{}';
  first jsonb; again jsonb; changed jsonb; list jsonb; n int; passed int := 0;
  setq text := 'SELECT app.set_menu_entry(%L, %L, %L, %L, %L)';
  getq text := 'SELECT app.list_weekly_menu(%L)';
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
  END LOOP;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'app.menu_entries'::regclass) THEN
    RAISE EXCEPTION 'FAIL: RLS is off';
  END IF;
  FOREACH t IN ARRAY ARRAY['anon', 'authenticated', 'app_backend'] LOOP
    IF has_table_privilege(t, 'app.menu_entries', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_any_column_privilege(t, 'app.menu_entries', 'SELECT, INSERT, UPDATE') THEN
      RAISE EXCEPTION 'FAIL: % has a privilege on app.menu_entries', t;
    END IF;
  END LOOP;
  passed := passed + 4;

  -- a owns mess A, b owns mess B (draft), c is an active customer of A, d has left A, e is pending.
  INSERT INTO auth.users (id) VALUES (a), (b), (c), (d), (e);
  INSERT INTO app.messes (id, code, name, status, published_at) VALUES (mess_a, 'V19AAA', 'A', 'published', now());
  INSERT INTO app.messes (id, code, name) VALUES (mess_b, 'V19BBB', 'B');
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a), (mess_b, b);
  INSERT INTO app.memberships (mess_id, customer_user_id, status, joined_at, left_at) VALUES
    (mess_a, c, 'active', now(), NULL), (mess_a, d, 'left', now(), now()), (mess_a, e, 'pending', NULL, NULL);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  -- Owner writes, trimmed. Inserted out of order to check the sort.
  PERFORM set_config('app.user_id', a::text, true);
  PERFORM app.set_menu_entry(mess_a, 7, 'breakfast', 'Poha', 'veg');
  PERFORM app.set_menu_entry(mess_a, 1, 'dinner', 'Chicken thali', 'non_veg');
  first := app.set_menu_entry(mess_a, 1, 'lunch', E'  \n चपाती, भाजी \t ', 'veg');
  IF first - 'updatedAt' <> jsonb_build_object('dayOfWeek', 1, 'mealSlot', 'lunch',
       'description', 'चपाती, भाजी', 'dietaryTag', 'veg') THEN
    RAISE EXCEPTION 'FAIL: set %', first;
  END IF;
  again := app.set_menu_entry(mess_a, 1, 'lunch', 'चपाती, भाजी', 'veg');
  IF again <> first THEN RAISE EXCEPTION 'FAIL: same input changed the entry'; END IF;
  changed := app.set_menu_entry(mess_a, 1, 'lunch', repeat('अ', 500), 'both');
  IF changed->>'dietaryTag' <> 'both' OR char_length(changed->>'description') <> 500 THEN
    RAISE EXCEPTION 'FAIL: update %', changed;
  END IF;
  RESET ROLE;
  SELECT count(*) INTO n FROM app.menu_entries WHERE mess_id = mess_a;
  IF n <> 3 THEN RAISE EXCEPTION 'FAIL: % rows, expected 3', n; END IF;
  SELECT count(*) INTO n FROM app.audit_events
   WHERE mess_id = mess_a AND actor_user_id = a AND action = 'menu.entry_set';
  IF n <> 4 THEN RAISE EXCEPTION 'FAIL: % audit events, expected 4', n; END IF;
  SET LOCAL ROLE app_backend;
  passed := passed + 5;

  -- Owner and active customer read the same list, ordered by day and slot.
  list := app.list_weekly_menu(mess_a);
  IF (SELECT array_agg((x->>'dayOfWeek') || ' ' || (x->>'mealSlot') ORDER BY i)
        FROM jsonb_array_elements(list) WITH ORDINALITY AS q(x, i))
     IS DISTINCT FROM ARRAY['1 lunch', '1 dinner', '7 breakfast'] THEN
    RAISE EXCEPTION 'FAIL: list %', list;
  END IF;
  PERFORM set_config('app.user_id', c::text, true);
  IF app.list_weekly_menu(mess_a) <> list THEN RAISE EXCEPTION 'FAIL: customer list differs'; END IF;
  -- A draft mess: its owner can write and read, and sees only its own rows.
  PERFORM set_config('app.user_id', b::text, true);
  IF app.list_weekly_menu(mess_b) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL: B is not empty'; END IF;
  PERFORM app.set_menu_entry(mess_b, 1, 'lunch', 'B only', 'veg');
  IF jsonb_array_length(app.list_weekly_menu(mess_b)) <> 1 THEN RAISE EXCEPTION 'FAIL: B list'; END IF;
  passed := passed + 3;

  -- Every "not yours" answer is the same P0002: "user|statement".
  bad := ARRAY[
    b::text || '|' || format(getq, mess_a),
    d::text || '|' || format(getq, mess_a),
    e::text || '|' || format(getq, mess_a),
    c::text || '|' || format(getq, mess_b),
    gen_random_uuid()::text || '|' || format(getq, mess_a),
    a::text || '|' || format(getq, gen_random_uuid()),
    a::text || '|' || format(getq, NULL),
    b::text || '|' || format(setq, mess_a, 1, 'lunch', 'x', 'veg'),
    c::text || '|' || format(setq, mess_a, 1, 'lunch', 'x', 'veg'),
    a::text || '|' || format(setq, gen_random_uuid(), 1, 'lunch', 'x', 'veg'),
    -- A stranger with bad input learns nothing either.
    b::text || '|' || format(setq, mess_a, 99, 'brunch', '', 'vegan')];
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

  -- Refused: "SQLSTATE|user|statement"
  bad := ARRAY[
    '28000||' || format(getq, mess_a),
    '28000||' || format(setq, mess_a, 1, 'lunch', 'x', 'veg'),
    '42501|' || a::text || '|SELECT * FROM app.menu_entries',
    '42501|' || a::text || '|DELETE FROM app.menu_entries'];
  FOREACH msg IN ARRAY ARRAY[
    format(setq, mess_a, 0, 'lunch', 'x', 'veg'),
    format(setq, mess_a, 8, 'lunch', 'x', 'veg'),
    format(setq, mess_a, NULL, 'lunch', 'x', 'veg'),
    format(setq, mess_a, 1, 'brunch', 'x', 'veg'),
    format(setq, mess_a, 1, NULL, 'x', 'veg'),
    format(setq, mess_a, 1, 'lunch', NULL, 'veg'),
    format(setq, mess_a, 1, 'lunch', E' \n\t ', 'veg'),
    format(setq, mess_a, 1, 'lunch', repeat('x', 501), 'veg'),
    format(setq, mess_a, 1, 'lunch', E'dal\nrice', 'veg'),
    format(setq, mess_a, 1, 'lunch', 'x', 'vegan'),
    format(setq, mess_a, 1, 'lunch', 'x', NULL)] LOOP
    bad := bad || ('22023|' || a::text || '|' || msg);
  END LOOP;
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

  -- Archived: no write (not even an unchanged one), reads still work.
  RESET ROLE;
  UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = mess_a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  BEGIN
    PERFORM app.set_menu_entry(mess_a, 7, 'breakfast', 'Poha', 'veg');
    RAISE EXCEPTION 'FAIL: wrote to an archived mess';
  EXCEPTION WHEN sqlstate 'MM002' THEN
    passed := passed + 1;
  END;
  IF jsonb_array_length(app.list_weekly_menu(mess_a)) <> 3 THEN RAISE EXCEPTION 'FAIL: archived read'; END IF;

  -- A revoked owner loses access at once.
  RESET ROLE;
  UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = mess_b;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', b::text, true);
  BEGIN
    PERFORM app.list_weekly_menu(mess_b);
    RAISE EXCEPTION 'FAIL: revoked owner can read';
  EXCEPTION WHEN no_data_found THEN
    passed := passed + 2;
  END;

  RAISE EXCEPTION 'VERIFY 019 PASSED (rolled back): % checks', passed;
END $$;
