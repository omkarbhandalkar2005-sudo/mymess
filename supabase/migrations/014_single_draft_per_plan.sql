-- 014: at most one draft revision (published_at IS NULL) per plan.
-- New error: MM005 the plan already has a draft. Edit or publish that draft instead.
-- Index creation fails, and nothing changes, if a plan already has two drafts.
BEGIN;

CREATE UNIQUE INDEX ux_plan_revisions_one_draft
  ON app.plan_revisions (plan_id) WHERE published_at IS NULL;

-- A replay returns the first response, even if that draft was edited or published later.
CREATE OR REPLACE FUNCTION app.create_plan_revision(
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

  -- After the replay check, so a replay still answers while its draft exists.
  -- The plan lock above makes this safe; the unique index is the backstop.
  IF EXISTS (SELECT 1 FROM app.plan_revisions
              WHERE plan_id = p_plan AND mess_id = p_mess AND published_at IS NULL) THEN
    RAISE EXCEPTION 'this plan already has a draft revision' USING ERRCODE = 'MM005';
  END IF;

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

REVOKE ALL ON FUNCTION app.create_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text,
                       pg_catalog.int8, pg_catalog.text[], pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.create_plan_revision(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text,
                       pg_catalog.int8, pg_catalog.text[], pg_catalog.text)
  TO app_backend;

COMMIT;
