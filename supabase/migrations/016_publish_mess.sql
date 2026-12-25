-- 016: publish a mess (draft -> published). app_backend gets EXECUTE on one function and no
-- new table grant. The owner is app.user_id, never a parameter.
-- The first publish needs a confirmed owner email, read from auth.users and never from a
-- JWT claim (ADR-004).
-- Errors: 28000 no user, P0002 not found or not your mess (same answer for both),
-- 22023 bad input, MM002 mess archived, MM013 owner email not confirmed.
BEGIN;

-- A replay returns the first response. Publishing an already published mess with a new key
-- returns it again and changes nothing. There is no MM001 case: the key is scoped to the mess
-- and the mess is the whole request.
CREATE FUNCTION app.publish_mess(p_mess pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_record pg_catalog.uuid;
  v_response pg_catalog.jsonb;
  v_mess app.messes;
BEGIN
  IF p_idempotency_key IS NULL OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid idempotency key' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- Claim the key first. An error below also releases it, so the same key works on a retry.
  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key)
  VALUES ('mess', p_mess, 'mess.publish', p_idempotency_key)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT response INTO v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'mess.publish' AND idempotency_key = p_idempotency_key;
    RETURN v_response;
  END IF;

  SELECT * INTO v_mess FROM app.messes WHERE id = p_mess FOR NO KEY UPDATE;
  IF v_mess.status = 'archived' THEN
    RAISE EXCEPTION 'mess is archived' USING ERRCODE = 'MM002';
  END IF;

  IF v_mess.status = 'draft' THEN
    IF NOT EXISTS (SELECT 1 FROM auth.users
                    WHERE id = v_user AND email_confirmed_at IS NOT NULL
                      AND NULLIF(pg_catalog.btrim(email), '') IS NOT NULL) THEN
      RAISE EXCEPTION 'a confirmed email is needed to publish' USING ERRCODE = 'MM013';
    END IF;
    UPDATE app.messes SET status = 'published', published_at = pg_catalog.now()
     WHERE id = p_mess
    RETURNING * INTO v_mess;
    -- No metadata: the audit trail never holds the email address.
    INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
    VALUES (p_mess, v_user, 'mess.published', 'mess', p_mess);
  END IF;

  v_response := pg_catalog.jsonb_build_object('id', v_mess.id, 'code', v_mess.code,
    'name', v_mess.name, 'status', v_mess.status, 'publishedAt', v_mess.published_at);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION app.publish_mess(pg_catalog.uuid, pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.publish_mess(pg_catalog.uuid, pg_catalog.text) TO app_backend;

COMMIT;
