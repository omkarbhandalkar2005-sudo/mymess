-- 023: extras catalogue with one flat price (V1) and the owner's extra_charge posting.
-- app_backend gets no table grant: it writes and reads only through the functions below.
-- Errors: 28000 no user, P0002 not found (also for another mess, its extra or its membership),
-- 22023 bad input (also a cursor outside this mess), MM001 idempotency key reused,
-- MM002 mess archived, MM014 service date not allowed, MM023 extra is inactive or has no price,
-- MM024 membership not active, MM025 an active extra already has this name.
-- Lock order: owner row, mess, membership, extra, ledger (as in 022, with extra after membership).
BEGIN;

-- One price in paise, with or without a tiffin. NULL only for a row made before 023: it cannot be
-- charged and members do not see it until the owner sets a price. A charge freezes the price in
-- ledger_entries.unit_price_paise, so a later change never alters it.
ALTER TABLE app.extras
  ADD COLUMN price_paise bigint CHECK (price_paise BETWEEN 1 AND 10000000);  -- max Rs 1,00,000
CREATE INDEX ix_extras_mess ON app.extras (mess_id, created_at DESC, id DESC);

-- RLS is already on since 007, with no policy. Repeated so that this file does not depend on it.
ALTER TABLE app.extras ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.extras FROM PUBLIC, anon, authenticated, app_backend;

CREATE FUNCTION private.extra_json(p_extra app.extras)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_extra.id, 'name', p_extra.name, 'pricePaise', p_extra.price_paise,
    'active', p_extra.is_active, 'createdAt', p_extra.created_at)
$$;

CREATE FUNCTION app.create_extra(
  p_mess pg_catalog.uuid, p_name pg_catalog.text, p_price_paise pg_catalog.int8,
  p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_name pg_catalog.text := pg_catalog.btrim(p_name, E' \t\r\n');
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_extra app.extras;
BEGIN
  IF v_name IS NULL OR pg_catalog.char_length(v_name) NOT BETWEEN 1 AND 80 OR v_name ~ '[[:cntrl:]]'
     OR p_price_paise IS NULL OR p_price_paise NOT BETWEEN 1 AND 10000000
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid extra input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(v_name, p_price_paise)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'extra.create', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'extra.create' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM private.require_open_mess(p_mess);
  BEGIN
    INSERT INTO app.extras (mess_id, name, price_paise)
    VALUES (p_mess, v_name, p_price_paise)
    RETURNING * INTO v_extra;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'an active extra already has this name' USING ERRCODE = 'MM025';
  END;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'extra.created', 'extra', v_extra.id,
    pg_catalog.jsonb_build_object('pricePaise', p_price_paise));

  v_response := private.extra_json(v_extra);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- Changes name, price and/or active status. NULL keeps the value; at least one must be given.
CREATE FUNCTION app.update_extra(
  p_mess pg_catalog.uuid, p_extra pg_catalog.uuid, p_name pg_catalog.text,
  p_price_paise pg_catalog.int8, p_active pg_catalog.bool, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_name pg_catalog.text := pg_catalog.btrim(p_name, E' \t\r\n');
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_old app.extras;
  v_new app.extras;
BEGIN
  IF p_extra IS NULL OR pg_catalog.num_nonnulls(p_name, p_price_paise, p_active) = 0
     OR pg_catalog.char_length(v_name) NOT BETWEEN 1 AND 80 OR v_name ~ '[[:cntrl:]]'
     OR p_price_paise NOT BETWEEN 1 AND 10000000
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid extra input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(p_extra, v_name, p_price_paise, p_active)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'extra.update', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'extra.update' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM private.require_open_mess(p_mess);
  SELECT * INTO v_old FROM app.extras WHERE id = p_extra AND mess_id = p_mess FOR NO KEY UPDATE;
  IF v_old.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  -- An active extra always has a price.
  IF COALESCE(p_active, v_old.is_active) AND COALESCE(p_price_paise, v_old.price_paise) IS NULL THEN
    RAISE EXCEPTION 'set a price first' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  BEGIN
    UPDATE app.extras SET name = COALESCE(v_name, name),
           price_paise = COALESCE(p_price_paise, price_paise), is_active = COALESCE(p_active, is_active)
     WHERE id = p_extra AND mess_id = p_mess
    RETURNING * INTO v_new;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'an active extra already has this name' USING ERRCODE = 'MM025';
  END;
  -- An unchanged extra adds no audit event. The names themselves are not copied into the audit.
  IF ROW(v_new.name, v_new.price_paise, v_new.is_active)
     IS DISTINCT FROM ROW(v_old.name, v_old.price_paise, v_old.is_active) THEN
    INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (p_mess, v_user, 'extra.updated', 'extra', p_extra, pg_catalog.jsonb_build_object(
      'oldPricePaise', v_old.price_paise, 'pricePaise', v_new.price_paise,
      'active', v_new.is_active, 'renamed', v_new.name <> v_old.name));
  END IF;

  v_response := private.extra_json(v_new);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- Active owner: every extra. Customer with an active membership: active, priced ones only.
-- Anyone else: P0002. Newest first. p_before is the id of the last row of the previous page; it may
-- have been deactivated since, so any extra of this mess is a valid cursor.
CREATE FUNCTION app.list_extras(
  p_mess pg_catalog.uuid, p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_owner pg_catalog.bool;
  v_cursor app.extras;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  v_owner := EXISTS (SELECT 1 FROM app.mess_staff
     WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active');
  IF NOT v_owner AND NOT EXISTS (SELECT 1 FROM app.memberships
       WHERE mess_id = p_mess AND customer_user_id = v_user AND status = 'active') THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT * INTO v_cursor FROM app.extras WHERE id = p_before AND mess_id = p_mess;
    IF v_cursor.id IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(private.extra_json(x.e)
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT e, e.created_at, e.id
              FROM app.extras e
             WHERE e.mess_id = p_mess
               AND (v_owner OR e.is_active AND e.price_paise IS NOT NULL)
               AND (p_before IS NULL OR (e.created_at, e.id) < (v_cursor.created_at, v_cursor.id))
             ORDER BY e.created_at DESC, e.id DESC
             LIMIT p_limit) x);
END $$;

-- The owner charges an active member for an extra, at the price of this moment.
-- p_service_date NULL means today (IST). Allowed: the last 7 days up to today, never before the
-- member joined. p_note is optional and stored in ledger_entries.reason.
CREATE FUNCTION app.record_extra_charge(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid, p_extra pg_catalog.uuid,
  p_quantity pg_catalog.int4, p_service_date pg_catalog.date, p_note pg_catalog.text,
  p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_today pg_catalog.date := (pg_catalog.now() AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date;
  v_note pg_catalog.text := NULLIF(pg_catalog.btrim(p_note, E' \t\r\n'), '');
  v_date pg_catalog.date;
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_member app.memberships;
  v_extra app.extras;
  v_entry app.ledger_entries;
BEGIN
  IF p_membership IS NULL OR p_extra IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 100
     OR NOT pg_catalog.isfinite(p_service_date)
     OR pg_catalog.char_length(v_note) > 200 OR v_note ~ '[[:cntrl:]]'
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid extra charge input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  -- The date as sent, not the resolved one: a replay after midnight stays the same request.
  -- to_char: the hash must not depend on the session's DateStyle.
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.jsonb_build_array(
    p_membership, p_extra, p_quantity, pg_catalog.to_char(p_service_date, 'YYYY-MM-DD'), v_note
  )::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'extra.charge', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'extra.charge' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM private.require_open_mess(p_mess);
  SELECT * INTO v_member FROM app.memberships
   WHERE id = p_membership AND mess_id = p_mess FOR NO KEY UPDATE;
  IF v_member.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  -- FOR SHARE: a concurrent price or status change waits, or is waited for.
  SELECT * INTO v_extra FROM app.extras WHERE id = p_extra AND mess_id = p_mess FOR SHARE;
  IF v_extra.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_member.status <> 'active' THEN
    RAISE EXCEPTION 'membership is not active' USING ERRCODE = 'MM024';
  END IF;
  IF NOT v_extra.is_active OR v_extra.price_paise IS NULL THEN
    RAISE EXCEPTION 'extra is not available' USING ERRCODE = 'MM023';
  END IF;
  v_date := COALESCE(p_service_date, v_today);
  IF v_date NOT BETWEEN
       GREATEST(v_today - 7, (v_member.joined_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date)
       AND v_today THEN
    RAISE EXCEPTION 'service date is not allowed' USING ERRCODE = 'MM014';
  END IF;

  INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise, extra_id,
    quantity, unit_price_paise, ist_service_date, reason, created_by_user_id)
  VALUES (p_mess, p_membership, 'extra_charge', p_quantity * v_extra.price_paise, p_extra,
    p_quantity, v_extra.price_paise, v_date, v_note, v_user)
  RETURNING * INTO v_entry;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'extra.charged', 'ledger_entry', v_entry.id,
    pg_catalog.jsonb_build_object('membershipId', p_membership, 'extraId', p_extra,
      'quantity', p_quantity, 'unitPricePaise', v_entry.unit_price_paise,
      'amountPaise', v_entry.amount_paise,
      'serviceDate', pg_catalog.to_char(v_date, 'YYYY-MM-DD')));

  v_response := pg_catalog.jsonb_build_object(
    'ledgerEntryId', v_entry.id, 'membershipId', p_membership, 'extraId', p_extra,
    'extraName', v_extra.name, 'quantity', p_quantity, 'unitPricePaise', v_entry.unit_price_paise,
    'amountPaise', v_entry.amount_paise, 'serviceDate', v_date, 'note', v_note,
    'createdAt', v_entry.created_at);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION private.extra_json(app.extras)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.create_extra(pg_catalog.uuid, pg_catalog.text, pg_catalog.int8, pg_catalog.text),
  app.update_extra(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text, pg_catalog.int8,
                   pg_catalog.bool, pg_catalog.text),
  app.list_extras(pg_catalog.uuid, pg_catalog.int4, pg_catalog.uuid),
  app.record_extra_charge(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int4,
                          pg_catalog.date, pg_catalog.text, pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.create_extra(pg_catalog.uuid, pg_catalog.text, pg_catalog.int8, pg_catalog.text),
  app.update_extra(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text, pg_catalog.int8,
                   pg_catalog.bool, pg_catalog.text),
  app.list_extras(pg_catalog.uuid, pg_catalog.int4, pg_catalog.uuid),
  app.record_extra_charge(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int4,
                          pg_catalog.date, pg_catalog.text, pg_catalog.text)
  TO app_backend;

COMMIT;
