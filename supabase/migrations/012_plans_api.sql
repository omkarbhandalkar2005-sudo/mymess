-- 012: plans API. app_backend gets EXECUTE on two functions, owner-only SELECT on the
-- three plan tables and no write grant. The owner is app.user_id, never a parameter.
-- Errors: 28000 no user, P0002 not found or not your mess (same answer for both),
-- 22023 bad input, MM001 idempotency key reused with another request,
-- MM002 mess archived, MM003 a newer revision is already published.
BEGIN;

-- Locks the owner row so that a revocation cannot happen in the middle of a write.
CREATE FUNCTION private.require_active_owner(p_mess pg_catalog.uuid)
RETURNS pg_catalog.uuid
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  PERFORM 1 FROM app.mess_staff
   WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active'
     FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  RETURN v_user;
END $$;

CREATE FUNCTION private.require_open_mess(p_mess pg_catalog.uuid)
RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_status pg_catalog.text;
BEGIN
  SELECT status INTO v_status FROM app.messes WHERE id = p_mess FOR SHARE;
  IF v_status = 'archived' THEN
    RAISE EXCEPTION 'mess is archived' USING ERRCODE = 'MM002';
  END IF;
END $$;

CREATE FUNCTION private.plan_revision_json(p_revision pg_catalog.uuid, p_mess pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
           'id', r.id, 'revisionNo', r.revision_no, 'planType', r.plan_type,
           'pricePaise', COALESCE(r.monthly_fee_paise, r.per_tiffin_fee_paise),
           'mealSlots', (SELECT pg_catalog.jsonb_agg(m.code ORDER BY m.sort_order)
                           FROM app.plan_meal_slots s
                           JOIN app.meal_slots m ON m.id = s.meal_slot_id
                          WHERE s.plan_revision_id = r.id AND s.mess_id = r.mess_id),
           'publishedAt', r.published_at)
    FROM app.plan_revisions r
   WHERE r.id = p_revision AND r.mess_id = p_mess
$$;

CREATE FUNCTION app.create_plan(
  p_mess pg_catalog.uuid, p_name pg_catalog.text, p_plan_type pg_catalog.text,
  p_price_paise pg_catalog.int8, p_meal_slots pg_catalog.text[], p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_name pg_catalog.text := pg_catalog.btrim(p_name);
  v_count pg_catalog.int4 := COALESCE(pg_catalog.cardinality(p_meal_slots), 0);
  v_slots pg_catalog.int2[];
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_plan app.plans;
  v_revision pg_catalog.uuid;
BEGIN
  -- Distinct known slots, so a duplicate, unknown or NULL entry makes the two counts differ.
  SELECT pg_catalog.array_agg(id ORDER BY id) INTO v_slots
    FROM app.meal_slots WHERE code = ANY (p_meal_slots);

  IF v_name IS NULL OR pg_catalog.char_length(v_name) NOT BETWEEN 1 AND 120
     OR p_plan_type IS NULL OR p_plan_type NOT IN ('monthly_fixed', 'per_tiffin')
     OR p_price_paise IS NULL OR p_price_paise NOT BETWEEN 1 AND 10000000
     OR v_count = 0 OR pg_catalog.array_ndims(p_meal_slots) <> 1
     OR v_count <> COALESCE(pg_catalog.cardinality(v_slots), 0)
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid plan input' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(v_name, p_plan_type, p_price_paise, v_slots)::pg_catalog.text,
    'UTF8')), 'hex');

  -- Claim the key first. A concurrent call with the same key waits here until the first one ends.
  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'plan.create', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'plan.create' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM private.require_open_mess(p_mess);  -- an error also releases the key

  INSERT INTO app.plans (mess_id, name) VALUES (p_mess, v_name) RETURNING * INTO v_plan;
  INSERT INTO app.plan_revisions
    (plan_id, mess_id, revision_no, plan_type, monthly_fee_paise, per_tiffin_fee_paise)
  VALUES (v_plan.id, p_mess, 1, p_plan_type,
          CASE WHEN p_plan_type = 'monthly_fixed' THEN p_price_paise END,
          CASE WHEN p_plan_type = 'per_tiffin' THEN p_price_paise END)
  RETURNING id INTO v_revision;
  INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id)
  SELECT v_revision, p_mess, pg_catalog.unnest(v_slots);
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (p_mess, v_user, 'plan.created', 'plan', v_plan.id);

  v_response := pg_catalog.jsonb_build_object('id', v_plan.id, 'name', v_plan.name,
    'isActive', v_plan.is_active, 'createdAt', v_plan.created_at,
    'revision', private.plan_revision_json(v_revision, p_mess));
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- Publishing an already published revision returns it again and writes nothing.
CREATE FUNCTION app.publish_plan_revision(
  p_mess pg_catalog.uuid, p_plan pg_catalog.uuid, p_revision pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_no pg_catalog.int4;
  v_published pg_catalog.timestamptz;
BEGIN
  -- The plan lock serializes all publishes of one plan.
  PERFORM 1 FROM app.plans WHERE id = p_plan AND mess_id = p_mess FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT revision_no, published_at INTO v_no, v_published FROM app.plan_revisions
   WHERE id = p_revision AND plan_id = p_plan AND mess_id = p_mess FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;

  IF v_published IS NULL THEN
    PERFORM private.require_open_mess(p_mess);
    IF EXISTS (SELECT 1 FROM app.plan_revisions WHERE plan_id = p_plan AND mess_id = p_mess
                 AND published_at IS NOT NULL AND revision_no > v_no) THEN
      RAISE EXCEPTION 'a newer revision is already published' USING ERRCODE = 'MM003';
    END IF;
    -- private.guard_plan_revision rejects a revision without meal slots (23514).
    UPDATE app.plan_revisions SET published_at = pg_catalog.now() WHERE id = p_revision;
    INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
    VALUES (p_mess, v_user, 'plan.revision_published', 'plan_revision', p_revision);
  END IF;

  RETURN private.plan_revision_json(p_revision, p_mess);
END $$;

REVOKE ALL ON FUNCTION private.require_active_owner(pg_catalog.uuid),
                       private.require_open_mess(pg_catalog.uuid),
                       private.plan_revision_json(pg_catalog.uuid, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION app.create_plan(pg_catalog.uuid, pg_catalog.text, pg_catalog.text,
                       pg_catalog.int8, pg_catalog.text[], pg_catalog.text),
                       app.publish_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.create_plan(pg_catalog.uuid, pg_catalog.text, pg_catalog.text,
                          pg_catalog.int8, pg_catalog.text[], pg_catalog.text),
                          app.publish_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.uuid)
  TO app_backend;

GRANT SELECT ON app.plans, app.plan_revisions, app.plan_meal_slots TO app_backend;

DO $$
DECLARE t pg_catalog.text;
BEGIN
  FOREACH t IN ARRAY ARRAY['plans', 'plan_revisions', 'plan_meal_slots'] LOOP
    EXECUTE pg_catalog.format($p$
      CREATE POLICY backend_select_owned ON app.%1$I FOR SELECT TO app_backend
      USING (EXISTS (SELECT 1 FROM app.mess_staff s
                      WHERE s.mess_id = %1$I.mess_id AND s.role = 'owner' AND s.status = 'active'
                        AND s.user_id = NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid))
    $p$, t);
  END LOOP;
END $$;

COMMIT;
