-- 015: join requests and approval. app_backend gets EXECUTE on three functions and no new
-- table grant. The customer and the owner are app.user_id, never a parameter.
-- Joining needs a published mess; draft and archived messes are refused.
-- Errors: 28000 no known user, P0002 not found (also for another mess or a mess that is not
-- published, on request), 22023 bad input, MM001 idempotency key reused with another request,
-- MM002 mess archived, MM006 mess not published (approval), MM007 owner cannot join own mess,
-- MM008 plan not available on these terms, MM009 meal slots overlap,
-- MM010 a request for this plan is already pending, MM011 request already decided,
-- MM012 request expired.
-- Lock order: owner row, plan, mess, join request, membership. It matches 012/013 (plan before
-- mess). The mess lock is NO KEY UPDATE from the start because private.guard_owner_not_customer
-- takes that lock on every join_requests and memberships write; upgrading from SHARE would deadlock.
BEGIN;

-- Monthly-Fixed pro-rata: fee x days remaining (approval day included) / days in the month,
-- on the IST calendar, rounded half-up (NUMERIC round) to a whole paise.
CREATE FUNCTION private.monthly_prorata(
  p_fee_paise pg_catalog.int8, p_at pg_catalog.timestamptz,
  OUT billing_period pg_catalog.date, OUT days_billed pg_catalog.int4,
  OUT total_days pg_catalog.int4, OUT amount_paise pg_catalog.int8)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE
  v_day pg_catalog.date := (p_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date;
BEGIN
  billing_period := pg_catalog.date_trunc('month', v_day::pg_catalog.timestamp)::pg_catalog.date;
  total_days := EXTRACT(day FROM billing_period + interval '1 month' - interval '1 day');
  days_billed := total_days - EXTRACT(day FROM v_day)::pg_catalog.int4 + 1;
  amount_paise := pg_catalog.round(p_fee_paise::pg_catalog.numeric * days_billed / total_days);
END $$;

CREATE FUNCTION private.revision_slot_ids(p_revision pg_catalog.uuid, p_mess pg_catalog.uuid)
RETURNS pg_catalog.int2[]
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.array_agg(meal_slot_id ORDER BY meal_slot_id) FROM app.plan_meal_slots
   WHERE plan_revision_id = p_revision AND mess_id = p_mess
$$;

-- True when the membership already holds one of these slots.
CREATE FUNCTION private.slots_taken(
  p_membership pg_catalog.uuid, p_mess pg_catalog.uuid, p_slots pg_catalog.int2[])
RETURNS pg_catalog.bool
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM app.plan_subscription_slots
                  WHERE membership_id = p_membership AND mess_id = p_mess AND is_active
                    AND meal_slot_id = ANY (p_slots))
$$;

-- The customer asks to join. Only the current (highest published) revision of an active plan
-- can be requested, so an old price cannot be picked. A replay returns the first response.
CREATE FUNCTION app.request_join(
  p_mess_code pg_catalog.text, p_plan_revision pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_code pg_catalog.text := pg_catalog.upper(pg_catalog.btrim(p_mess_code));
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_mess pg_catalog.uuid;
  v_plan pg_catalog.uuid;
  v_active pg_catalog.bool;
  v_current app.plan_revisions;
  v_membership pg_catalog.uuid;
  v_expired pg_catalog.uuid;
  v_request app.join_requests;
BEGIN
  IF v_user IS NULL OR NOT EXISTS (SELECT 1 FROM app.user_profiles WHERE user_id = v_user) THEN
    RAISE EXCEPTION 'no known user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF v_code IS NULL OR pg_catalog.char_length(v_code) NOT BETWEEN 1 AND 40 OR p_plan_revision IS NULL
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid join input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(v_code, p_plan_revision)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, actor_user_id, operation, idempotency_key, request_hash)
  VALUES ('actor', v_user, 'join.request', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'actor' AND scope_id = v_user
       AND operation = 'join.request' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  SELECT id INTO v_mess FROM app.messes WHERE code = v_code;
  SELECT plan_id INTO v_plan FROM app.plan_revisions
   WHERE id = p_plan_revision AND mess_id = v_mess AND published_at IS NOT NULL;
  IF v_plan IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT is_active INTO v_active FROM app.plans WHERE id = v_plan AND mess_id = v_mess FOR SHARE;
  PERFORM 1 FROM app.messes WHERE id = v_mess AND status = 'published' FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';  -- do not reveal drafts
  END IF;
  IF EXISTS (SELECT 1 FROM app.mess_staff
              WHERE mess_id = v_mess AND user_id = v_user AND status = 'active') THEN
    RAISE EXCEPTION 'owner cannot join their own mess' USING ERRCODE = 'MM007';
  END IF;

  SELECT * INTO v_current FROM app.plan_revisions
   WHERE plan_id = v_plan AND mess_id = v_mess AND published_at IS NOT NULL
   ORDER BY revision_no DESC LIMIT 1;
  IF NOT v_active OR v_current.id <> p_plan_revision THEN
    RAISE EXCEPTION 'this plan revision is not available' USING ERRCODE = 'MM008';
  END IF;

  SELECT id INTO v_membership FROM app.memberships
   WHERE mess_id = v_mess AND customer_user_id = v_user AND status = 'active';
  IF private.slots_taken(v_membership, v_mess, private.revision_slot_ids(p_plan_revision, v_mess)) THEN
    RAISE EXCEPTION 'meal slots overlap an active subscription' USING ERRCODE = 'MM009';
  END IF;

  -- An expired request must not block a new one.
  UPDATE app.join_requests SET status = 'expired', decided_at = pg_catalog.now()
   WHERE mess_id = v_mess AND customer_user_id = v_user AND plan_id = v_plan
     AND status = 'pending' AND expires_at <= pg_catalog.now()
   RETURNING id INTO v_expired;
  IF v_expired IS NOT NULL THEN
    INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
    VALUES (v_mess, v_user, 'join.expired', 'join_request', v_expired);
  END IF;

  INSERT INTO app.join_requests
    (mess_id, customer_user_id, plan_id, requested_plan_revision_id, requested_price_paise)
  VALUES (v_mess, v_user, v_plan, p_plan_revision,
          COALESCE(v_current.monthly_fee_paise, v_current.per_tiffin_fee_paise))
  ON CONFLICT (mess_id, customer_user_id, plan_id) WHERE status = 'pending' DO NOTHING
  RETURNING * INTO v_request;
  IF v_request.id IS NULL THEN
    RAISE EXCEPTION 'a request for this plan is already pending' USING ERRCODE = 'MM010';
  END IF;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (v_mess, v_user, 'join.requested', 'join_request', v_request.id);

  v_response := pg_catalog.jsonb_build_object('id', v_request.id, 'messId', v_mess, 'planId', v_plan,
    'planRevisionId', p_plan_revision, 'pricePaise', v_request.requested_price_paise,
    'status', v_request.status, 'expiresAt', v_request.expires_at, 'createdAt', v_request.created_at);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- The owner approves. Creates or reuses the membership, adds one subscription and, for
-- Monthly-Fixed, posts the frozen pro-rata charge. A price decrease is applied; a price
-- increase or a changed plan type or slot set is refused (the revised-offer flow is not built).
CREATE FUNCTION app.approve_join_request(
  p_mess pg_catalog.uuid, p_request pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_plan pg_catalog.uuid;
  v_active pg_catalog.bool;
  v_status pg_catalog.text;
  v_request app.join_requests;
  v_requested app.plan_revisions;
  v_current app.plan_revisions;
  v_price pg_catalog.int8;
  v_slots pg_catalog.int2[];
  v_membership app.memberships;
  v_subscription pg_catalog.uuid;
  v_bill record;
  v_entry pg_catalog.uuid;
  v_charge pg_catalog.jsonb;
BEGIN
  IF p_request IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid approval input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_request::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'join.approve', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'join.approve' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  -- plan_id never changes, so it can be read before the locks.
  SELECT plan_id INTO v_plan FROM app.join_requests WHERE id = p_request AND mess_id = p_mess;
  IF v_plan IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT is_active INTO v_active FROM app.plans WHERE id = v_plan AND mess_id = p_mess FOR SHARE;
  SELECT status INTO v_status FROM app.messes WHERE id = p_mess FOR NO KEY UPDATE;
  SELECT * INTO v_request FROM app.join_requests WHERE id = p_request AND mess_id = p_mess FOR UPDATE;

  IF v_request.status <> 'pending' THEN
    RAISE EXCEPTION 'request is already %', v_request.status USING ERRCODE = 'MM011';
  END IF;
  IF v_request.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION 'request has expired' USING ERRCODE = 'MM012';
  END IF;
  IF v_status = 'archived' THEN
    RAISE EXCEPTION 'mess is archived' USING ERRCODE = 'MM002';
  END IF;
  IF v_status <> 'published' THEN
    RAISE EXCEPTION 'mess is not published' USING ERRCODE = 'MM006';
  END IF;

  SELECT * INTO v_requested FROM app.plan_revisions
   WHERE id = v_request.requested_plan_revision_id AND mess_id = p_mess;
  SELECT * INTO v_current FROM app.plan_revisions
   WHERE plan_id = v_plan AND mess_id = p_mess AND published_at IS NOT NULL
   ORDER BY revision_no DESC LIMIT 1;
  v_price := COALESCE(v_current.monthly_fee_paise, v_current.per_tiffin_fee_paise);
  v_slots := private.revision_slot_ids(v_current.id, p_mess);
  IF NOT v_active OR v_current.plan_type <> v_requested.plan_type
     OR v_price > v_request.requested_price_paise
     OR v_slots IS DISTINCT FROM private.revision_slot_ids(v_requested.id, p_mess) THEN
    RAISE EXCEPTION 'the plan is no longer available on the requested terms' USING ERRCODE = 'MM008';
  END IF;

  SELECT * INTO v_membership FROM app.memberships
   WHERE mess_id = p_mess AND customer_user_id = v_request.customer_user_id
     AND status IN ('pending', 'active') FOR NO KEY UPDATE;
  IF v_membership.id IS NULL THEN
    INSERT INTO app.memberships (mess_id, customer_user_id, status, joined_at)
    VALUES (p_mess, v_request.customer_user_id, 'active', pg_catalog.now())
    RETURNING * INTO v_membership;
  ELSIF v_membership.status = 'pending' THEN
    UPDATE app.memberships SET status = 'active', joined_at = pg_catalog.now()
     WHERE id = v_membership.id;
  END IF;
  IF private.slots_taken(v_membership.id, p_mess, v_slots) THEN
    RAISE EXCEPTION 'meal slots overlap an active subscription' USING ERRCODE = 'MM009';
  END IF;

  INSERT INTO app.plan_subscriptions (mess_id, membership_id, plan_id, plan_revision_id)
  VALUES (p_mess, v_membership.id, v_plan, v_current.id)
  RETURNING id INTO v_subscription;
  INSERT INTO app.plan_subscription_slots
    (mess_id, membership_id, plan_subscription_id, plan_revision_id, meal_slot_id)
  SELECT p_mess, v_membership.id, v_subscription, v_current.id, pg_catalog.unnest(v_slots);

  -- Per-Tiffin has no upfront charge. A share that rounds to 0 paise posts nothing
  -- (ledger_entries does not allow a zero amount).
  IF v_current.plan_type = 'monthly_fixed' THEN
    SELECT * INTO v_bill FROM private.monthly_prorata(v_price, pg_catalog.now());
    IF v_bill.amount_paise > 0 THEN
      INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise,
        plan_subscription_id, plan_revision_id, billing_period, created_by_user_id)
      VALUES (p_mess, v_membership.id, 'monthly_charge', v_bill.amount_paise,
        v_subscription, v_current.id, v_bill.billing_period, v_user)
      RETURNING id INTO v_entry;
      INSERT INTO app.charge_details (ledger_entry_id, mess_id, membership_id, calculation_method,
        monthly_fee_paise, days_billed, total_days_in_month, rounding_method)
      VALUES (v_entry, p_mess, v_membership.id, 'daily_prorata',
        v_price, v_bill.days_billed, v_bill.total_days, 'half_up');
      v_charge := pg_catalog.jsonb_build_object('ledgerEntryId', v_entry,
        'amountPaise', v_bill.amount_paise, 'billingPeriod', v_bill.billing_period,
        'daysBilled', v_bill.days_billed, 'totalDaysInMonth', v_bill.total_days);
    END IF;
  END IF;

  UPDATE app.join_requests
     SET status = 'approved', membership_id = v_membership.id, accepted_price_paise = v_price,
         accepted_at = pg_catalog.now(), decided_at = pg_catalog.now()
   WHERE id = p_request;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'join.approved', 'join_request', p_request,
    pg_catalog.jsonb_build_object('membershipId', v_membership.id, 'subscriptionId', v_subscription,
      'requestedPricePaise', v_request.requested_price_paise, 'acceptedPricePaise', v_price,
      'chargePaise', COALESCE((v_charge->>'amountPaise')::pg_catalog.int8, 0)));

  v_response := pg_catalog.jsonb_build_object('id', p_request, 'status', 'approved',
    'membershipId', v_membership.id, 'subscriptionId', v_subscription,
    'planRevisionId', v_current.id, 'pricePaise', v_price, 'charge', v_charge);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- The owner rejects. Allowed in any mess status. No membership is created or changed.
CREATE FUNCTION app.reject_join_request(
  p_mess pg_catalog.uuid, p_request pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_request app.join_requests;
BEGIN
  IF p_request IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid rejection input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_request::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'join.reject', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'join.reject' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  -- Mess first, then the request: the same order as approval.
  PERFORM 1 FROM app.messes WHERE id = p_mess FOR NO KEY UPDATE;
  SELECT * INTO v_request FROM app.join_requests WHERE id = p_request AND mess_id = p_mess FOR UPDATE;
  IF v_request.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_request.status <> 'pending' THEN
    RAISE EXCEPTION 'request is already %', v_request.status USING ERRCODE = 'MM011';
  END IF;
  IF v_request.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION 'request has expired' USING ERRCODE = 'MM012';
  END IF;

  UPDATE app.join_requests SET status = 'rejected', decided_at = pg_catalog.now() WHERE id = p_request;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (p_mess, v_user, 'join.rejected', 'join_request', p_request);

  v_response := pg_catalog.jsonb_build_object('id', p_request, 'status', 'rejected');
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION private.monthly_prorata(pg_catalog.int8, pg_catalog.timestamptz),
                       private.revision_slot_ids(pg_catalog.uuid, pg_catalog.uuid),
                       private.slots_taken(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int2[])
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION app.request_join(pg_catalog.text, pg_catalog.uuid, pg_catalog.text),
                       app.approve_join_request(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
                       app.reject_join_request(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.request_join(pg_catalog.text, pg_catalog.uuid, pg_catalog.text),
                          app.approve_join_request(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
                          app.reject_join_request(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text)
  TO app_backend;

COMMIT;
