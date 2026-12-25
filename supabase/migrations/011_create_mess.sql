-- 011: mess creation. app_backend gets EXECUTE on one function and no table write grant.
-- The owner is app.user_id (set by the backend from the verified JWT), never a parameter.
-- The active-mess limit is enforced by private.guard_mess_staff (008, 010).
-- Errors: 28000 no known user, 22023 bad input, MM001 idempotency key reused with
-- another name, 23514 mess limit, 23505 no free mess code.
BEGIN;

-- 6 characters from 32 (no 0, O, 1, I). Bytes 0-5 of a v4 UUID are random; 256 % 32 = 0, so no bias.
CREATE FUNCTION private.new_mess_code() RETURNS pg_catalog.text
LANGUAGE sql VOLATILE SET search_path = '' AS $$
  SELECT pg_catalog.string_agg(
           pg_catalog.substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789',
                             pg_catalog.get_byte(u.b, i) % 32 + 1, 1), '' ORDER BY i)
  FROM (SELECT pg_catalog.uuid_send(pg_catalog.gen_random_uuid()) AS b) u,
       pg_catalog.generate_series(0, 5) AS i
$$;

CREATE FUNCTION app.create_mess(p_name pg_catalog.text, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_name pg_catalog.text := pg_catalog.btrim(p_name);
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_mess app.messes;
BEGIN
  IF v_user IS NULL OR NOT EXISTS (SELECT 1 FROM app.user_profiles WHERE user_id = v_user) THEN
    RAISE EXCEPTION 'no known user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF v_name IS NULL OR pg_catalog.char_length(v_name) NOT BETWEEN 1 AND 120
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid mess name or idempotency key' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(v_name, 'UTF8')), 'hex');

  -- Claim the key first. A concurrent call with the same key waits here until the first one ends.
  INSERT INTO app.idempotency_records (scope_type, actor_user_id, operation, idempotency_key, request_hash)
  VALUES ('actor', v_user, 'mess.create', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'actor' AND scope_id = v_user
       AND operation = 'mess.create' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;  -- replay: nothing new is written, no second slot is used
  END IF;

  -- Retry only when the code is taken; any other unique violation is raised as it is.
  FOR attempt IN 1..5 LOOP
    INSERT INTO app.messes (code, name) VALUES (private.new_mess_code(), v_name)
    ON CONFLICT (code) DO NOTHING
    RETURNING * INTO v_mess;
    EXIT WHEN v_mess.id IS NOT NULL;
  END LOOP;
  IF v_mess.id IS NULL THEN
    RAISE EXCEPTION 'could not generate a free mess code' USING ERRCODE = 'unique_violation';
  END IF;

  -- The guard trigger checks the limit here. Its error rolls back everything above.
  INSERT INTO app.mess_staff (mess_id, user_id) VALUES (v_mess.id, v_user);
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (v_mess.id, v_user, 'mess.created', 'mess', v_mess.id);

  v_response := pg_catalog.jsonb_build_object('id', v_mess.id, 'code', v_mess.code,
    'name', v_mess.name, 'status', v_mess.status, 'createdAt', v_mess.created_at);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION private.new_mess_code() FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION app.create_mess(pg_catalog.text, pg_catalog.text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.create_mess(pg_catalog.text, pg_catalog.text) TO app_backend;

COMMIT;
