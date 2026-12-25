-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 016.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 016 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  e uuid := gen_random_uuid(); c uuid := gen_random_uuid();
  mess_a uuid := gen_random_uuid(); mess_b uuid := gen_random_uuid(); mess_u uuid := gen_random_uuid();
  mess_e uuid := gen_random_uuid(); mess_x uuid := gen_random_uuid();
  fn regprocedure := 'app.publish_mess(uuid,text)'::regprocedure;
  res jsonb; p jsonb; req jsonb; t text; bad text[]; n int; passed int := 0;
  pub text := 'SELECT app.publish_mess(%L, %L)';
BEGIN
  -- Catalog checks
  IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
    RAISE EXCEPTION 'FAIL: function must be SECURITY DEFINER with an empty search_path';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) g
             WHERE x.oid = fn AND g.grantee NOT IN
                   (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
     OR NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: wrong function grants';
  END IF;
  FOR t IN SELECT format('app.%I', tablename) FROM pg_tables WHERE schemaname = 'app' LOOP
    IF has_table_privilege('app_backend', t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'FAIL: table write privilege on %', t;
    END IF;
  END LOOP;
  passed := passed + 3;

  -- a and b have a confirmed email; u has an unconfirmed one; e has none (phone only).
  INSERT INTO auth.users (id, email, email_confirmed_at) VALUES
    (a, a || '@example.invalid', now()), (b, b || '@example.invalid', now()),
    (u, u || '@example.invalid', NULL), (e, NULL, NULL), (c, NULL, NULL);
  INSERT INTO app.messes (id, code, name, status, archived_at) VALUES
    (mess_a, 'V16AAA', 'A', 'draft', NULL), (mess_b, 'V16BBB', 'B', 'draft', NULL),
    (mess_u, 'V16UUU', 'U', 'draft', NULL), (mess_e, 'V16EEE', 'E', 'draft', NULL),
    (mess_x, 'V16XXX', 'X', 'archived', now());
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES
    (mess_a, a), (mess_b, b), (mess_u, u), (mess_e, e), (mess_x, a);
  IF EXISTS (SELECT 1 FROM public.public_mess_catalog() WHERE mess_id = mess_a) THEN
    RAISE EXCEPTION 'FAIL: a draft is in the public catalog';
  END IF;
  passed := passed + 1;

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;

  -- Refused: "SQLSTATE|user|statement"
  bad := ARRAY[
    '28000||' || format(pub, mess_a, 'key-bad-01'),
    format('P0002|%s|', b) || format(pub, mess_a, 'key-bad-02'),
    format('P0002|%s|', c) || format(pub, mess_a, 'key-bad-03'),
    format('P0002|%s|', a) || format(pub, gen_random_uuid(), 'key-bad-04'),
    format('P0002|%s|', a) || format(pub, NULL, 'key-bad-05'),
    format('22023|%s|', a) || format(pub, mess_a, 'short'),
    format('22023|%s|', a) || format(pub, mess_a, NULL),
    format('22023|%s|', a) || format(pub, mess_a, repeat('k', 201)),
    format('MM002|%s|', a) || format(pub, mess_x, 'key-bad-06'),
    format('MM013|%s|', u) || format(pub, mess_u, 'key-mail-u1'),
    format('MM013|%s|', e) || format(pub, mess_e, 'key-mail-e1')];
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

  -- A JWT-style claim in the session does not replace the database check.
  PERFORM set_config('app.user_id', u::text, true);
  PERFORM set_config('request.jwt.claims', '{"email_verified": true}', true);
  BEGIN
    PERFORM app.publish_mess(mess_u, 'key-mail-u1');
    RAISE EXCEPTION 'FAIL: published on a claim';
  EXCEPTION WHEN SQLSTATE 'MM013' THEN passed := passed + 1;
  END;

  -- After confirming the email, the key refused above works.
  RESET ROLE;
  UPDATE auth.users SET email_confirmed_at = now() WHERE id = u;
  SET LOCAL ROLE app_backend;
  IF app.publish_mess(mess_u, 'key-mail-u1')->>'status' <> 'published' THEN
    RAISE EXCEPTION 'FAIL: not published after confirming';
  END IF;
  passed := passed + 1;

  -- Publish, replay, new key on a published mess
  PERFORM set_config('app.user_id', a::text, true);
  res := app.publish_mess(mess_a, 'key-pub-a1');
  IF res->>'id' <> mess_a::text OR res->>'status' <> 'published' OR res->>'code' <> 'V16AAA'
     OR (res->>'publishedAt')::timestamptz <> now() THEN
    RAISE EXCEPTION 'FAIL: bad response %', res;
  END IF;
  IF app.publish_mess(mess_a, 'key-pub-a1') <> res THEN RAISE EXCEPTION 'FAIL: replay differs'; END IF;
  IF app.publish_mess(mess_a, 'key-pub-a2') <> res THEN RAISE EXCEPTION 'FAIL: second publish differs'; END IF;
  passed := passed + 3;

  -- A published mess stays published if the email confirmation is later lost.
  RESET ROLE;
  UPDATE auth.users SET email_confirmed_at = NULL WHERE id = a;
  SET LOCAL ROLE app_backend;
  IF app.publish_mess(mess_a, 'key-pub-a3') <> res THEN RAISE EXCEPTION 'FAIL: published mess refused'; END IF;
  passed := passed + 1;

  -- The published mess now accepts a join request (015).
  p := app.create_plan(mess_a, 'Lunch', 'per_tiffin', 6000, ARRAY['lunch'], 'key-plan-16');
  PERFORM app.publish_plan_revision(mess_a, (p->>'id')::uuid, (p->'revision'->>'id')::uuid);
  PERFORM set_config('app.user_id', c::text, true);
  req := app.request_join('V16AAA', (p->'revision'->>'id')::uuid, 'key-join-16');
  IF req->>'status' <> 'pending' THEN RAISE EXCEPTION 'FAIL: join request %', req; END IF;
  passed := passed + 1;

  -- A revoked owner cannot publish or replay.
  RESET ROLE;
  UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = mess_a AND user_id = a;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  BEGIN
    PERFORM app.publish_mess(mess_a, 'key-pub-a1');
    RAISE EXCEPTION 'FAIL: revoked owner';
  EXCEPTION WHEN no_data_found THEN passed := passed + 1;
  END;

  RESET ROLE;
  IF (SELECT count(*) FROM public.public_mess_catalog() WHERE mess_id = mess_a) <> 1 THEN
    RAISE EXCEPTION 'FAIL: not in the public catalog';
  END IF;
  -- One audit row per real publish; refused calls left nothing behind.
  SELECT count(*) INTO n FROM app.messes WHERE id IN (mess_b, mess_e) AND status = 'draft' AND published_at IS NULL;
  IF n <> 2
     OR (SELECT count(*) FROM app.audit_events WHERE mess_id IN (mess_a, mess_b, mess_u, mess_e, mess_x)
          AND action = 'mess.published') <> 2
     OR EXISTS (SELECT 1 FROM app.audit_events WHERE action = 'mess.published'
          AND mess_id IN (mess_a, mess_u) AND metadata <> '{}'::jsonb)
     OR (SELECT count(*) FROM app.idempotency_records WHERE operation = 'mess.publish'
          AND mess_id IN (mess_a, mess_b, mess_u, mess_e, mess_x)) <> 4 THEN
    RAISE EXCEPTION 'FAIL: unexpected rows';
  END IF;
  passed := passed + 2;

  RAISE EXCEPTION 'VERIFY 016 PASSED (rolled back): % checks', passed;
END $$;
