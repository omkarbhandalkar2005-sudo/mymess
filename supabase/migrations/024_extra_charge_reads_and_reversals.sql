-- 024: listing extra charges, and the owner's reversal of a wrong one.
-- app_backend gets no table grant: it reads and writes only through the functions below.
-- Errors: 28000 no user, P0002 not found (also for another mess, its member or its charge, and for
-- a ledger entry that is not an extra_charge), 22023 bad input (also a cursor outside the caller's
-- list), MM001 idempotency key reused, MM026 the extra charge is already reversed.
-- Lock order: owner row, mess, membership, payments (ascending id), ledger (as in 022).
--
-- Reversal: nothing is updated. Money allocated to the charge goes back to the payment's credit
-- (allocation_reversals), then one negative charge_reversal cancels the charge. It is not moved to
-- another unpaid charge here.
-- A reversal is allowed in an archived mess and for a membership that is no longer active: it only
-- corrects a billing mistake, and without it a wrong charge could never be taken back.
BEGIN;

CREATE INDEX ix_ledger_extra_charges ON app.ledger_entries (mess_id, created_at DESC, id DESC)
  WHERE entry_type = 'extra_charge';

-- record_extra_charge's response shape, plus the reversal. extraName is the catalogue's current name.
CREATE FUNCTION private.extra_charge_json(p_entry app.ledger_entries)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'ledgerEntryId', p_entry.id, 'membershipId', p_entry.membership_id,
    'extraId', p_entry.extra_id, 'extraName', x.name, 'quantity', p_entry.quantity,
    'unitPricePaise', p_entry.unit_price_paise, 'amountPaise', p_entry.amount_paise,
    'serviceDate', p_entry.ist_service_date, 'note', p_entry.reason,
    'createdAt', p_entry.created_at,
    'reversedAt', r.created_at, 'reversalLedgerEntryId', r.id)
  FROM app.extras x
  LEFT JOIN app.ledger_entries r
    ON r.reverses_ledger_entry_id = p_entry.id AND r.mess_id = p_entry.mess_id
  WHERE x.id = p_entry.extra_id AND x.mess_id = p_entry.mess_id
$$;

-- Active owner: every extra charge of the mess, optionally of one membership. Customer with an
-- active membership: their own only. Anyone else: P0002. Also on an archived mess.
-- p_from and p_to filter the service date. Newest posting first. p_before is the ledgerEntryId of
-- the last row of the previous page. Of a customer, only the display name leaves this function.
CREATE FUNCTION app.list_extra_charges(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid, p_from pg_catalog.date,
  p_to pg_catalog.date, p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_membership pg_catalog.uuid := p_membership;  -- NULL = the whole mess (owner only)
  v_own pg_catalog.uuid;
  v_cursor app.ledger_entries;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF EXISTS (SELECT 1 FROM app.mess_staff
              WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active') THEN
    IF p_membership IS NOT NULL AND NOT EXISTS (SELECT 1 FROM app.memberships
          WHERE id = p_membership AND mess_id = p_mess) THEN
      RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
    END IF;
  ELSE
    SELECT id INTO v_own FROM app.memberships
     WHERE mess_id = p_mess AND customer_user_id = v_user AND status = 'active';
    IF v_own IS NULL OR p_membership <> v_own THEN
      RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
    END IF;
    v_membership := v_own;
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_from > p_to THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT * INTO v_cursor FROM app.ledger_entries
     WHERE id = p_before AND mess_id = p_mess AND entry_type = 'extra_charge'
       AND (v_membership IS NULL OR membership_id = v_membership);
    IF v_cursor.id IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             private.extra_charge_json(x.l)
               || pg_catalog.jsonb_build_object('displayName', x.display_name)
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT l, l.created_at, l.id, u.display_name
              FROM app.ledger_entries l
              JOIN app.memberships m ON m.id = l.membership_id AND m.mess_id = l.mess_id
              JOIN app.user_profiles u ON u.user_id = m.customer_user_id
             WHERE l.mess_id = p_mess AND l.entry_type = 'extra_charge'
               AND (v_membership IS NULL OR l.membership_id = v_membership)
               AND (p_from IS NULL OR l.ist_service_date >= p_from)
               AND (p_to IS NULL OR l.ist_service_date <= p_to)
               AND (p_before IS NULL OR (l.created_at, l.id) < (v_cursor.created_at, v_cursor.id))
             ORDER BY l.created_at DESC, l.id DESC
             LIMIT p_limit) x);
END $$;

-- The active owner takes back a whole extra charge. p_reason is required and stored on the
-- charge_reversal. The audit event holds ids and amounts only, never the reason text.
CREATE FUNCTION app.reverse_extra_charge(
  p_mess pg_catalog.uuid, p_ledger_entry pg_catalog.uuid, p_reason pg_catalog.text,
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
  v_charge app.ledger_entries;
  v_net pg_catalog.int8;
  v_returned pg_catalog.int8 := 0;
  v_reversal pg_catalog.uuid;
  v_alloc record;
BEGIN
  IF p_ledger_entry IS NULL OR v_reason IS NULL
     OR pg_catalog.char_length(v_reason) NOT BETWEEN 1 AND 200 OR v_reason ~ '[[:cntrl:]]'
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid reversal input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(p_ledger_entry, v_reason)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'extra.reverse', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'extra.reverse' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM 1 FROM app.messes WHERE id = p_mess FOR SHARE;
  -- Ledger rows are immutable, so this read needs no lock.
  SELECT * INTO v_charge FROM app.ledger_entries
   WHERE id = p_ledger_entry AND mess_id = p_mess AND entry_type = 'extra_charge';
  IF v_charge.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  PERFORM private.lock_membership(v_charge.membership_id, p_mess);
  -- After the membership lock: a concurrent reversal has committed and is visible here.
  IF private.is_reversed(v_charge.id) THEN
    RAISE EXCEPTION 'extra charge is already reversed' USING ERRCODE = 'MM026';
  END IF;

  PERFORM 1 FROM app.payments p
   WHERE p.mess_id = p_mess AND p.id IN (SELECT a.payment_id FROM app.payment_allocations a
                                          WHERE a.ledger_entry_id = v_charge.id AND a.mess_id = p_mess)
   ORDER BY p.id FOR NO KEY UPDATE;
  FOR v_alloc IN
    SELECT a.id, a.amount_paise - COALESCE((SELECT sum(r.amount_paise) FROM app.allocation_reversals r
                                             WHERE r.allocation_id = a.id), 0) AS left_paise
      FROM app.payment_allocations a
     WHERE a.ledger_entry_id = v_charge.id AND a.mess_id = p_mess
     ORDER BY a.id
  LOOP
    IF v_alloc.left_paise > 0 THEN
      INSERT INTO app.allocation_reversals (mess_id, membership_id, allocation_id, amount_paise,
        reason, created_by_user_id)
      VALUES (p_mess, v_charge.membership_id, v_alloc.id, v_alloc.left_paise,
        'extra charge reversed', v_user);
      v_returned := v_returned + v_alloc.left_paise;
    END IF;
  END LOOP;

  v_net := private.charge_net(v_charge.id);
  INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise,
    reverses_ledger_entry_id, reason, created_by_user_id)
  VALUES (p_mess, v_charge.membership_id, 'charge_reversal', -v_net, v_charge.id, v_reason, v_user)
  RETURNING id INTO v_reversal;

  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'extra.charge_reversed', 'ledger_entry', v_charge.id,
    pg_catalog.jsonb_build_object('membershipId', v_charge.membership_id,
      'reversalLedgerEntryId', v_reversal, 'amountPaise', v_net,
      'returnedToCreditPaise', v_returned));

  v_response := private.extra_charge_json(v_charge) || pg_catalog.jsonb_build_object('reversal',
    pg_catalog.jsonb_build_object('ledgerEntryId', v_reversal, 'amountPaise', -v_net));
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION private.extra_charge_json(app.ledger_entries)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.list_extra_charges(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.date,
                         pg_catalog.int4, pg_catalog.uuid),
  app.reverse_extra_charge(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text, pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.list_extra_charges(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.date,
                         pg_catalog.int4, pg_catalog.uuid),
  app.reverse_extra_charge(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text, pg_catalog.text)
  TO app_backend;

COMMIT;
