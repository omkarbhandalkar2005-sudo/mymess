-- 026: M4 manual payments: the owner records money received, and voids a wrong payment.
-- app_backend gets no table grant: it writes only through the two functions below.
-- Errors: 28000 no user, P0002 not found (also wrong role, another mess and its member or payment),
-- 22023 bad input, MM001 idempotency key reused, MM014 date received not allowed,
-- MM027 the payment is already voided, MM028 the payment has a pending or succeeded refund.
-- Lock order: owner row, mess, membership, payments (ascending id), then allocations and reversals.
--
-- Allocation stays with the deferred triggers of 025: it runs at COMMIT, so neither function
-- returns allocation or balance figures.
-- A member who left and an archived mess are allowed in both functions: money must still be
-- settled, and a wrong payment must stay correctable.
BEGIN;

-- Nullable: rows made before 026 (and gateway rows in M5) have no method or date received.
-- record_manual_payment always sets both.
ALTER TABLE app.payments
  ADD COLUMN method            text,
  ADD COLUMN ist_received_date date,
  ADD COLUMN note              text,
  ADD CONSTRAINT payments_method_check CHECK (method IN ('cash','upi','bank','other')),
  ADD CONSTRAINT payments_method_date_check CHECK ((method IS NULL) = (ist_received_date IS NULL)),
  ADD CONSTRAINT payments_note_check CHECK (char_length(btrim(note)) BETWEEN 1 AND 200);

-- The response of both functions. Never the void reason.
CREATE FUNCTION private.payment_json(p_payment app.payments)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'paymentId', p_payment.id, 'membershipId', p_payment.membership_id,
    'amountPaise', p_payment.amount_paise, 'method', p_payment.method,
    'receivedDate', p_payment.ist_received_date, 'note', p_payment.note,
    'createdAt', p_payment.created_at,
    'voidedAt', (SELECT v.created_at FROM app.payment_voids v WHERE v.payment_id = p_payment.id))
$$;

-- The active owner records money that was received outside a gateway.
CREATE FUNCTION app.record_manual_payment(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid, p_amount_paise pg_catalog.int8,
  p_method pg_catalog.text, p_received_date pg_catalog.date, p_note pg_catalog.text,
  p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_note pg_catalog.text := NULLIF(pg_catalog.btrim(p_note, E' \t\r\n'), '');
  v_today pg_catalog.date := (pg_catalog.now() AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date;
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_payment app.payments;
BEGIN
  IF p_membership IS NULL
     OR p_amount_paise IS NULL OR p_amount_paise NOT BETWEEN 1 AND 10000000
     OR p_method IS NULL OR p_method NOT IN ('cash', 'upi', 'bank', 'other')
     OR p_received_date IS NULL
     OR pg_catalog.char_length(v_note) > 200 OR v_note ~ '[[:cntrl:]]'
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid payment input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(p_membership, p_amount_paise, p_method, p_received_date,
                                 v_note)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'payment.record', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'payment.record' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM 1 FROM app.messes WHERE id = p_mess FOR SHARE;
  -- A pending membership was never a customer, so there is nothing to settle.
  PERFORM 1 FROM app.memberships
   WHERE id = p_membership AND mess_id = p_mess AND status <> 'pending' FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  -- After the replay check: a retry of a stored payment must not fail because the date has aged.
  IF p_received_date NOT BETWEEN v_today - 90 AND v_today THEN
    RAISE EXCEPTION 'date received is not allowed' USING ERRCODE = 'MM014';
  END IF;
  PERFORM 1 FROM app.payments
   WHERE mess_id = p_mess AND membership_id = p_membership ORDER BY id FOR NO KEY UPDATE;

  INSERT INTO app.payments (mess_id, membership_id, amount_paise, source, recorded_by_user_id,
    method, ist_received_date, note)
  VALUES (p_mess, p_membership, p_amount_paise, 'manual', v_user, p_method, p_received_date, v_note)
  RETURNING * INTO v_payment;

  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'payment.recorded', 'payment', v_payment.id,
    pg_catalog.jsonb_build_object('membershipId', p_membership, 'amountPaise', p_amount_paise,
      'method', p_method, 'receivedDate', p_received_date));

  v_response := private.payment_json(v_payment);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- The active owner cancels a whole wrong payment. p_reason is required and stored on the
-- payment_voids row. The audit event holds ids and amounts only, never the reason text.
-- The freed charges are paid from other credit at COMMIT (025).
CREATE FUNCTION app.void_payment(
  p_mess pg_catalog.uuid, p_payment pg_catalog.uuid, p_reason pg_catalog.text,
  p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_reason pg_catalog.text := pg_catalog.btrim(p_reason, E' \t\r\n');
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_payment app.payments;
  v_returned pg_catalog.int8 := 0;
  v_alloc record;
BEGIN
  IF p_payment IS NULL OR v_reason IS NULL
     OR pg_catalog.char_length(v_reason) NOT BETWEEN 1 AND 200 OR v_reason ~ '[[:cntrl:]]'
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid void input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(p_payment, v_reason)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'payment.void', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'payment.void' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM 1 FROM app.messes WHERE id = p_mess FOR SHARE;
  -- Payment rows are immutable, so this read needs no lock.
  SELECT * INTO v_payment FROM app.payments WHERE id = p_payment AND mess_id = p_mess;
  IF v_payment.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  PERFORM private.lock_membership(v_payment.membership_id, p_mess);
  PERFORM 1 FROM app.payments
   WHERE mess_id = p_mess AND membership_id = v_payment.membership_id ORDER BY id FOR NO KEY UPDATE;
  -- After the membership lock: a concurrent void or refund has committed and is visible here.
  IF EXISTS (SELECT 1 FROM app.payment_voids WHERE payment_id = v_payment.id) THEN
    RAISE EXCEPTION 'payment is already voided' USING ERRCODE = 'MM027';
  END IF;
  IF EXISTS (SELECT 1 FROM app.payment_refunds
              WHERE payment_id = v_payment.id AND status IN ('pending', 'succeeded')) THEN
    RAISE EXCEPTION 'a refunded payment cannot be voided' USING ERRCODE = 'MM028';
  END IF;

  -- The allocator must not run between the reversals and the void, or it would use this payment again.
  SET CONSTRAINTS app.allocate_on_freed_credit DEFERRED;
  FOR v_alloc IN
    SELECT a.id, a.amount_paise - COALESCE((SELECT sum(r.amount_paise) FROM app.allocation_reversals r
                                             WHERE r.allocation_id = a.id), 0) AS left_paise
      FROM app.payment_allocations a
     WHERE a.payment_id = v_payment.id AND a.mess_id = p_mess
     ORDER BY a.id
  LOOP
    IF v_alloc.left_paise > 0 THEN
      INSERT INTO app.allocation_reversals (mess_id, membership_id, allocation_id, amount_paise,
        reason, created_by_user_id)
      VALUES (p_mess, v_payment.membership_id, v_alloc.id, v_alloc.left_paise,
        'payment voided', v_user);
      v_returned := v_returned + v_alloc.left_paise;
    END IF;
  END LOOP;

  INSERT INTO app.payment_voids (mess_id, membership_id, payment_id, reason, created_by_user_id)
  VALUES (p_mess, v_payment.membership_id, v_payment.id, v_reason, v_user);

  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'payment.voided', 'payment', v_payment.id,
    pg_catalog.jsonb_build_object('membershipId', v_payment.membership_id,
      'amountPaise', v_payment.amount_paise, 'reversedAllocationPaise', v_returned));

  v_response := private.payment_json(v_payment);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION private.payment_json(app.payments)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.record_manual_payment(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int8, pg_catalog.text,
                            pg_catalog.date, pg_catalog.text, pg_catalog.text),
  app.void_payment(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text, pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.record_manual_payment(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int8, pg_catalog.text,
                            pg_catalog.date, pg_catalog.text, pg_catalog.text),
  app.void_payment(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text, pg_catalog.text)
  TO app_backend;

COMMIT;
