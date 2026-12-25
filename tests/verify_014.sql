-- DEV DATABASE ONLY (mymess-dev). Run the whole file after migration 014.
-- It ALWAYS ends with an error on purpose so that everything rolls back.
-- Pass = message "VERIFY 014 PASSED (rolled back)". Anything else = fail.
-- Two parallel sessions cannot be tested in one block.
DO $$
DECLARE
  a uuid := gen_random_uuid(); mess_a uuid := gen_random_uuid();
  fn regprocedure := 'app.create_plan_revision(uuid,uuid,text,bigint,text[],text)'::regprocedure;
  p jsonb; r2 jsonb; r3 jsonb; plan1 uuid; rev1 uuid; passed int := 0;
BEGIN
  -- Existing data
  IF EXISTS (SELECT 1 FROM app.plan_revisions WHERE published_at IS NULL
             GROUP BY plan_id HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'FAIL: a plan has more than one draft';
  END IF;
  passed := passed + 1;

  -- Catalog checks
  IF NOT EXISTS (SELECT 1 FROM pg_index i
                 WHERE i.indexrelid = to_regclass('app.ux_plan_revisions_one_draft')
                   AND i.indrelid = 'app.plan_revisions'::regclass AND i.indisunique AND i.indisvalid
                   AND i.indnatts = 1
                   AND pg_get_indexdef(i.indexrelid, 1, true) = 'plan_id'
                   AND pg_get_expr(i.indpred, i.indrelid) = '(published_at IS NULL)') THEN
    RAISE EXCEPTION 'FAIL: partial unique index is missing or wrong';
  END IF;
  passed := passed + 1;
  IF NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=""'] FROM pg_proc WHERE oid = fn) THEN
    RAISE EXCEPTION 'FAIL: function must be SECURITY DEFINER with an empty search_path';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc x, aclexplode(COALESCE(x.proacl, acldefault('f', x.proowner))) g
             WHERE x.oid = fn AND g.grantee NOT IN
                   (x.proowner, (SELECT oid FROM pg_roles WHERE rolname = 'app_backend')))
     OR NOT has_function_privilege('app_backend', fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL: wrong function grants';
  END IF;
  passed := passed + 1;

  INSERT INTO auth.users (id) VALUES (a);
  INSERT INTO app.messes (id, code, name) VALUES (mess_a, 'V14AAA', 'A');
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (mess_a, a);

  IF current_setting('server_version_num')::int >= 160000 THEN
    EXECUTE format('GRANT app_backend TO %I WITH INHERIT FALSE, SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT app_backend TO %I', current_user);
  END IF;
  SET LOCAL ROLE app_backend;
  PERFORM set_config('app.user_id', a::text, true);
  p := app.create_plan(mess_a, 'One', 'monthly_fixed', 300000, ARRAY['lunch'], 'key-plan-14');
  plan1 := (p->>'id')::uuid; rev1 := (p->'revision'->>'id')::uuid;

  -- The first revision is still a draft
  BEGIN
    PERFORM app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['lunch'], 'key-14-01');
    RAISE EXCEPTION 'FAIL: second draft through the function';
  EXCEPTION WHEN SQLSTATE 'MM005' THEN passed := passed + 1;
  END;

  -- A direct insert is stopped by the index, even for the table owner
  RESET ROLE;
  BEGIN
    INSERT INTO app.plan_revisions (plan_id, mess_id, revision_no, plan_type, monthly_fee_paise)
    VALUES (plan1, mess_a, 2, 'monthly_fixed', 320000);
    RAISE EXCEPTION 'FAIL: second draft by direct insert';
  EXCEPTION WHEN unique_violation THEN passed := passed + 1;
  END;
  SET LOCAL ROLE app_backend;

  -- After publishing, a new draft is allowed. The key refused above was released.
  PERFORM app.publish_plan_revision(mess_a, plan1, rev1);
  r2 := app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['lunch'], 'key-14-01');
  IF r2->>'revisionNo' <> '2' OR r2->>'publishedAt' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL: bad new draft %', r2;
  END IF;
  passed := passed + 1;

  -- Replay answers while its draft exists; another key does not get a second draft
  IF app.create_plan_revision(mess_a, plan1, 'monthly_fixed', 320000, ARRAY['lunch'], 'key-14-01') <> r2 THEN
    RAISE EXCEPTION 'FAIL: replay differs';
  END IF;
  passed := passed + 1;
  BEGIN
    PERFORM app.create_plan_revision(mess_a, plan1, 'per_tiffin', 7000, ARRAY['lunch'], 'key-14-02');
    RAISE EXCEPTION 'FAIL: second draft after publish';
  EXCEPTION WHEN SQLSTATE 'MM005' THEN passed := passed + 1;
  END;

  PERFORM app.publish_plan_revision(mess_a, plan1, (r2->>'id')::uuid);
  r3 := app.create_plan_revision(mess_a, plan1, 'per_tiffin', 7000, ARRAY['lunch'], 'key-14-02');
  IF r3->>'revisionNo' <> '3' THEN RAISE EXCEPTION 'FAIL: revision number %', r3; END IF;
  passed := passed + 1;

  -- Refused calls left no rows behind
  RESET ROLE;
  IF (SELECT count(*) FROM app.plan_revisions WHERE mess_id = mess_a) <> 3
     OR (SELECT count(*) FROM app.idempotency_records
          WHERE mess_id = mess_a AND operation = 'plan.revision_create') <> 2 THEN
    RAISE EXCEPTION 'FAIL: unexpected rows';
  END IF;
  passed := passed + 1;

  RAISE EXCEPTION 'VERIFY 014 PASSED (rolled back): % checks', passed;
END $$;
