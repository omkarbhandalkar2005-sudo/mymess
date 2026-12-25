-- 013: edit a draft revision and add a new draft revision. app_backend gets EXECUTE on two
-- functions and no write grant. The owner is app.user_id, never a parameter.
-- Errors: 28000 no user, P0002 not found or not your mess (same answer for both),
-- 22023 bad input, MM001 idempotency key reused with another request,
-- MM002 mess archived, MM004 the revision is already published.
-- Locks are taken in the same order as 012 publish: owner row, plan, revision, mess.
BEGIN;

-- Returns the sorted slot ids, or raises 22023. Same rules as app.create_plan.
CREATE FUNCTION private.plan_slot_ids(
  p_plan_type pg_catalog.text, p_price_paise pg_catalog.int8, p_meal_slots pg_catalog.text[])
RETURNS pg_catalog.int2[]
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE
  v_count pg_catalog.int4 := COALESCE(pg_catalog.cardinality(p_meal_slots), 0);
  v_slots pg_catalog.int2[];
BEGIN
  -- Distinct known slots, so a duplicate, unknown or NULL entry makes the two counts differ.
  SELECT pg_catalog.array_agg(id ORDER BY id) INTO v_slots
    FROM app.meal_slots WHERE code = ANY (p_meal_slots);

  IF p_plan_type IS NULL OR p_plan_type NOT IN ('monthly_fixed', 'per_tiffin')
     OR p_price_paise IS NULL OR p_price_paise NOT BETWEEN 1 AND 10000000
     OR v_count = 0 OR pg_catalog.array_ndims(p_meal_slots) <> 1
     OR v_count <> COALESCE(pg_catalog.cardinality(v_slots), 0) THEN
    RAISE EXCEPTION 'invalid plan input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN v_slots;
END $$;

-- An edit that changes nothing writes nothing.
CREATE FUNCTION app.update_plan_revision(
  p_mess pg_catalog.uuid, p_plan pg_catalog.uuid, p_revision pg_catalog.uuid,
  p_plan_type pg_catalog.text, p_price_paise pg_catalog.int8, p_meal_slots pg_catalog.text[])
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_slots pg_catalog.int2[] := private.plan_slot_ids(p_plan_type, p_price_paise, p_meal_slots);
  v_old app.plan_revisions;
  v_old_slots pg_catalog.int2[];
BEGIN
  PERFORM 1 FROM app.plans WHERE id = p_plan AND mess_id = p_mess FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT * INTO v_old FROM app.plan_revisions
   WHERE id = p_revision AND plan_id = p_plan AND mess_id = p_mess FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_old.published_at IS NOT NULL THEN
    RAISE EXCEPTION 'a published revision cannot be edited' USING ERRCODE = 'MM004';
  END IF;
  PERFORM private.require_open_mess(p_mess);

  SELECT pg_catalog.array_agg(meal_slot_id ORDER BY meal_slot_id) INTO v_old_slots
    FROM app.plan_meal_slots WHERE plan_revision_id = p_revision AND mess_id = p_mess;

  IF v_old.plan_type IS DISTINCT FROM p_plan_type
     OR COALESCE(v_old.monthly_fee_paise, v_old.per_tiffin_fee_paise) IS DISTINCT FROM p_price_paise
     OR v_old_slots IS DISTINCT FROM v_slots THEN
    UPDATE app.plan_revisions
       SET plan_type = p_plan_type,
           monthly_fee_paise = CASE WHEN p_plan_type = 'monthly_fixed' THEN p_price_paise END,
           per_tiffin_fee_paise = CASE WHEN p_plan_type = 'per_tiffin' THEN p_price_paise END
     WHERE id = p_revision;
    DELETE FROM app.plan_meal_slots
     WHERE plan_revision_id = p_revision AND mess_id = p_mess AND meal_slot_id <> ALL (v_slots);
    INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id)
    SELECT p_revision, p_mess, pg_catalog.unnest(v_slots)
    ON CONFLICT DO NOTHING;
    INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
    VALUES (p_mess, v_user, 'plan.revision_updated', 'plan_revision', p_revision);
  END IF;

  RETURN private.plan_revision_json(p_revision, p_mess);
END $$;

-- A replay returns the first response, even if that draft was edited or published later.
CREATE FUNCTION app.create_plan_revision(
  p_mess pg_catalog.uuid, p_plan pg_catalog.uuid, p_plan_type pg_catalog.text,
  p_price_paise pg_catalog.int8, p_meal_slots pg_catalog.text[], p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_slots pg_catalog.int2[] := private.plan_slot_ids(p_plan_type, p_price_paise, p_meal_slots);
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_no pg_catalog.int4;
  v_revision pg_catalog.uuid;
BEGIN
  IF p_idempotency_key IS NULL OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid idempotency key' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- The plan lock serializes revision numbering and all publishes of this plan.
  PERFORM 1 FROM app.plans WHERE id = p_plan AND mess_id = p_mess FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;

  -- The plan is part of the hash: the key is scoped to the mess, not to one plan.
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(p_plan, p_plan_type, p_price_paise, v_slots)::pg_catalog.text,
    'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'plan.revision_create', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'plan.revision_create' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM private.require_open_mess(p_mess);  -- an error also releases the key

  SELECT COALESCE(pg_catalog.max(revision_no), 0) + 1 INTO v_no
    FROM app.plan_revisions WHERE plan_id = p_plan AND mess_id = p_mess;
  INSERT INTO app.plan_revisions
    (plan_id, mess_id, revision_no, plan_type, monthly_fee_paise, per_tiffin_fee_paise)
  VALUES (p_plan, p_mess, v_no, p_plan_type,
          CASE WHEN p_plan_type = 'monthly_fixed' THEN p_price_paise END,
          CASE WHEN p_plan_type = 'per_tiffin' THEN p_price_paise END)
  RETURNING id INTO v_revision;
  INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id)
  SELECT v_revision, p_mess, pg_catalog.unnest(v_slots);
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (p_mess, v_user, 'plan.revision_created', 'plan_revision', v_revision);

  v_response := private.plan_revision_json(v_revision, p_mess);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION private.plan_slot_ids(pg_catalog.text, pg_catalog.int8, pg_catalog.text[])
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION app.update_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.uuid,
                       pg_catalog.text, pg_catalog.int8, pg_catalog.text[]),
                       app.create_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text,
                       pg_catalog.int8, pg_catalog.text[], pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.update_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.uuid,
                          pg_catalog.text, pg_catalog.int8, pg_catalog.text[]),
                          app.create_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text,
                          pg_catalog.int8, pg_catalog.text[], pg_catalog.text)
  TO app_backend;

COMMIT;
