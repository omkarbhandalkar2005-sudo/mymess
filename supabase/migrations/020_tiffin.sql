-- 020: tiffin entries. One table for both plan types: Monthly-Fixed entries are unpriced,
-- Per-Tiffin entries have one frozen ledger charge each, priced at the subscription's revision.
-- app_backend gets no table grant: it writes and reads only through the two functions below.
-- Errors: 28000 no user, P0002 not found (also for another mess or membership), 22023 bad input,
-- MM001 idempotency key reused, MM002 mess archived, MM014 service date not allowed,
-- MM015 tiffin already recorded, MM016 additional tiffin on monthly_fixed,
-- MM017 additional tiffin before the first one, MM018 subscription not active,
-- MM019 meal slot not in the subscription.
-- Lock order: mess, membership, subscription (mess before membership, as in 015).
BEGIN;

CREATE TABLE app.tiffin_entries (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id              uuid NOT NULL,
  membership_id        uuid NOT NULL,
  plan_subscription_id uuid NOT NULL,
  plan_revision_id     uuid NOT NULL,
  ist_service_date     date NOT NULL,
  meal_slot_id         smallint NOT NULL,
  is_additional        boolean NOT NULL DEFAULT false,
  ledger_entry_id      uuid UNIQUE,  -- NULL = unpriced (monthly_fixed)
  created_by_user_id   uuid NOT NULL REFERENCES app.user_profiles (user_id),
  created_at           timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (plan_subscription_id, membership_id, mess_id, plan_revision_id)
    REFERENCES app.plan_subscriptions (id, membership_id, mess_id, plan_revision_id),
  FOREIGN KEY (plan_revision_id, mess_id, meal_slot_id)
    REFERENCES app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id),
  -- Deferred: the entry is inserted (and checked) first, its charge right after it.
  FOREIGN KEY (ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE UNIQUE INDEX uq_base_tiffin_entry
  ON app.tiffin_entries (plan_subscription_id, ist_service_date, meal_slot_id) WHERE NOT is_additional;
CREATE INDEX ix_tiffin_mess ON app.tiffin_entries (mess_id, ist_service_date DESC, created_at DESC, id DESC);
CREATE INDEX ix_tiffin_membership
  ON app.tiffin_entries (membership_id, ist_service_date DESC, created_at DESC, id DESC);

-- No policy: with RLS on, a role that is ever granted the table by mistake still sees no row.
ALTER TABLE app.tiffin_entries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.tiffin_entries FROM PUBLIC, anon, authenticated, app_backend;

CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON app.tiffin_entries
  FOR EACH ROW EXECUTE FUNCTION private.forbid_change();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON app.tiffin_entries
  FOR EACH STATEMENT EXECUTE FUNCTION private.forbid_change();

-- The posting rules. They hold for every writer of the table, not only app.record_tiffin.
CREATE FUNCTION private.guard_tiffin_entry() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_today pg_catalog.date := (pg_catalog.now() AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date;
  v_mess pg_catalog.text;
  v_membership pg_catalog.text;
  v_sub app.plan_subscriptions;
  v_type pg_catalog.text;
  v_has_base pg_catalog.bool;
BEGIN
  SELECT status INTO v_mess FROM app.messes WHERE id = NEW.mess_id FOR SHARE;
  -- Serializes tiffin and money writes of one membership, so the checks below cannot race.
  PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);
  SELECT status INTO v_membership FROM app.memberships
   WHERE id = NEW.membership_id AND mess_id = NEW.mess_id;
  SELECT * INTO v_sub FROM app.plan_subscriptions
   WHERE id = NEW.plan_subscription_id AND membership_id = NEW.membership_id AND mess_id = NEW.mess_id
     AND plan_revision_id = NEW.plan_revision_id FOR SHARE;
  IF v_sub.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_mess = 'archived' THEN
    RAISE EXCEPTION 'mess is archived' USING ERRCODE = 'MM002';
  END IF;
  IF v_sub.status <> 'active' OR v_membership <> 'active' THEN
    RAISE EXCEPTION 'subscription is not active' USING ERRCODE = 'MM018';
  END IF;
  -- At most 7 days back, never in the future, never before the subscription started (IST).
  IF NEW.ist_service_date NOT BETWEEN
       GREATEST(v_today - 7, (v_sub.started_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date)
       AND v_today THEN
    RAISE EXCEPTION 'service date is not allowed' USING ERRCODE = 'MM014';
  END IF;
  PERFORM 1 FROM app.plan_subscription_slots
   WHERE plan_subscription_id = v_sub.id AND mess_id = NEW.mess_id
     AND meal_slot_id = NEW.meal_slot_id AND is_active FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'meal slot is not in this subscription' USING ERRCODE = 'MM019';
  END IF;

  SELECT plan_type INTO v_type FROM app.plan_revisions
   WHERE id = NEW.plan_revision_id AND mess_id = NEW.mess_id;
  IF NEW.is_additional AND v_type <> 'per_tiffin' THEN
    RAISE EXCEPTION 'additional tiffin needs a per_tiffin plan' USING ERRCODE = 'MM016';
  END IF;
  v_has_base := EXISTS (SELECT 1 FROM app.tiffin_entries
     WHERE plan_subscription_id = v_sub.id AND mess_id = NEW.mess_id
       AND ist_service_date = NEW.ist_service_date AND meal_slot_id = NEW.meal_slot_id
       AND NOT is_additional);
  IF NOT NEW.is_additional AND v_has_base THEN
    RAISE EXCEPTION 'tiffin already recorded' USING ERRCODE = 'MM015';
  END IF;
  IF NEW.is_additional AND NOT v_has_base THEN
    RAISE EXCEPTION 'record the first tiffin before an additional one' USING ERRCODE = 'MM017';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_tiffin_entry BEFORE INSERT ON app.tiffin_entries
  FOR EACH ROW EXECUTE FUNCTION private.guard_tiffin_entry();

-- At commit: a per_tiffin entry has exactly its own charge, a monthly_fixed entry has none.
CREATE FUNCTION private.check_tiffin_charge() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE r app.plan_revisions;
BEGIN
  SELECT * INTO r FROM app.plan_revisions WHERE id = NEW.plan_revision_id AND mess_id = NEW.mess_id;
  IF r.plan_type = 'monthly_fixed' THEN
    IF NEW.ledger_entry_id IS NOT NULL THEN
      RAISE EXCEPTION 'a monthly_fixed tiffin is not priced' USING ERRCODE = 'check_violation';
    END IF;
  ELSIF NOT EXISTS (SELECT 1 FROM app.ledger_entries l
       WHERE l.id = NEW.ledger_entry_id AND l.mess_id = NEW.mess_id AND l.membership_id = NEW.membership_id
         AND l.plan_subscription_id = NEW.plan_subscription_id AND l.plan_revision_id = NEW.plan_revision_id
         AND l.ist_service_date = NEW.ist_service_date AND l.meal_slot_id = NEW.meal_slot_id
         AND l.entry_type = CASE WHEN NEW.is_additional THEN 'additional_tiffin_charge' ELSE 'tiffin_charge' END
         AND l.quantity IS NULL AND l.unit_price_paise = r.per_tiffin_fee_paise
         AND l.amount_paise = r.per_tiffin_fee_paise) THEN
    RAISE EXCEPTION 'per_tiffin entry and its charge do not match' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER check_tiffin_charge AFTER INSERT ON app.tiffin_entries
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.check_tiffin_charge();

-- 008/010 check the plan type of tiffin_charge only.
CREATE FUNCTION private.guard_additional_charge() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM app.plan_revisions
                  WHERE id = NEW.plan_revision_id AND mess_id = NEW.mess_id AND plan_type = 'per_tiffin') THEN
    RAISE EXCEPTION 'additional_tiffin_charge needs a per_tiffin plan' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_ledger_tiffin BEFORE INSERT ON app.ledger_entries
  FOR EACH ROW WHEN (NEW.entry_type = 'additional_tiffin_charge')
  EXECUTE FUNCTION private.guard_additional_charge();

-- The one JSON shape of an entry, for the write response and the list.
CREATE FUNCTION private.tiffin_json(p_entry app.tiffin_entries)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_entry.id, 'membershipId', p_entry.membership_id,
    'subscriptionId', p_entry.plan_subscription_id, 'serviceDate', p_entry.ist_service_date,
    'mealSlot', s.code, 'additional', p_entry.is_additional,
    'charge', (SELECT pg_catalog.jsonb_build_object('ledgerEntryId', l.id, 'amountPaise', l.amount_paise)
                 FROM app.ledger_entries l
                WHERE l.id = p_entry.ledger_entry_id AND l.mess_id = p_entry.mess_id),
    'createdAt', p_entry.created_at)
  FROM app.meal_slots s WHERE s.id = p_entry.meal_slot_id
$$;

-- The owner records one tiffin. A second one for the same date and slot must say
-- p_additional, so that a double tap can never charge twice.
CREATE FUNCTION app.record_tiffin(
  p_mess pg_catalog.uuid, p_subscription pg_catalog.uuid, p_service_date pg_catalog.date,
  p_meal_slot pg_catalog.text, p_additional pg_catalog.bool, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_slot pg_catalog.int2;
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_sub app.plan_subscriptions;
  v_price pg_catalog.int8;  -- NULL for monthly_fixed
  v_charge pg_catalog.uuid;
  v_entry app.tiffin_entries;
BEGIN
  SELECT id INTO v_slot FROM app.meal_slots WHERE code = p_meal_slot;
  IF p_subscription IS NULL OR p_service_date IS NULL OR v_slot IS NULL OR p_additional IS NULL
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid tiffin input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  -- to_char: the hash must not depend on the session's DateStyle.
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.jsonb_build_array(
    p_subscription, pg_catalog.to_char(p_service_date, 'YYYY-MM-DD'), v_slot, p_additional
  )::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'tiffin.record', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'tiffin.record' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  -- membership_id and plan_revision_id of a subscription never change; the guard locks and checks.
  SELECT * INTO v_sub FROM app.plan_subscriptions WHERE id = p_subscription AND mess_id = p_mess;
  IF v_sub.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT per_tiffin_fee_paise INTO v_price FROM app.plan_revisions
   WHERE id = v_sub.plan_revision_id AND mess_id = p_mess;
  IF v_price IS NOT NULL THEN
    v_charge := pg_catalog.gen_random_uuid();
  END IF;

  INSERT INTO app.tiffin_entries (mess_id, membership_id, plan_subscription_id, plan_revision_id,
    ist_service_date, meal_slot_id, is_additional, ledger_entry_id, created_by_user_id)
  VALUES (p_mess, v_sub.membership_id, v_sub.id, v_sub.plan_revision_id,
    p_service_date, v_slot, p_additional, v_charge, v_user)
  RETURNING * INTO v_entry;
  IF v_charge IS NOT NULL THEN
    INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
      plan_subscription_id, plan_revision_id, ist_service_date, meal_slot_id, unit_price_paise,
      created_by_user_id)
    VALUES (v_charge, p_mess, v_sub.membership_id,
      CASE WHEN p_additional THEN 'additional_tiffin_charge' ELSE 'tiffin_charge' END, v_price,
      v_sub.id, v_sub.plan_revision_id, p_service_date, v_slot, v_price, v_user);
  END IF;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'tiffin.recorded', 'tiffin_entry', v_entry.id,
    pg_catalog.jsonb_build_object('membershipId', v_sub.membership_id, 'subscriptionId', v_sub.id,
      'serviceDate', pg_catalog.to_char(p_service_date, 'YYYY-MM-DD'), 'mealSlot', p_meal_slot,
      'additional', p_additional, 'chargePaise', COALESCE(v_price, 0)));

  v_response := private.tiffin_json(v_entry);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- The active owner sees the whole mess, or one membership of it. A customer with an active
-- membership sees only that membership (p_membership NULL or their own id).
-- Newest service date first. p_before is the id of the last row of the previous page.
CREATE FUNCTION app.list_tiffin_entries(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid, p_from pg_catalog.date,
  p_to pg_catalog.date, p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_only pg_catalog.uuid := p_membership;  -- NULL = every membership (owner only)
  v_own pg_catalog.uuid;
  v_cursor app.tiffin_entries;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF EXISTS (SELECT 1 FROM app.mess_staff
              WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active') THEN
    IF p_membership IS NOT NULL AND NOT EXISTS
         (SELECT 1 FROM app.memberships WHERE id = p_membership AND mess_id = p_mess) THEN
      RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
    END IF;
  ELSE
    SELECT id INTO v_own FROM app.memberships
     WHERE mess_id = p_mess AND customer_user_id = v_user AND status = 'active';
    IF v_own IS NULL OR p_membership IS DISTINCT FROM v_own AND p_membership IS NOT NULL THEN
      RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
    END IF;
    v_only := v_own;
  END IF;

  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_from > p_to THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT * INTO v_cursor FROM app.tiffin_entries
     WHERE id = p_before AND mess_id = p_mess AND (v_only IS NULL OR membership_id = v_only);
    IF v_cursor.id IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(private.tiffin_json(x.t)
             ORDER BY x.ist_service_date DESC, x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT t, t.ist_service_date, t.created_at, t.id
              FROM app.tiffin_entries t
             WHERE t.mess_id = p_mess
               AND (v_only IS NULL OR t.membership_id = v_only)
               AND (p_from IS NULL OR t.ist_service_date >= p_from)
               AND (p_to IS NULL OR t.ist_service_date <= p_to)
               AND (p_before IS NULL OR (t.ist_service_date, t.created_at, t.id)
                      < (v_cursor.ist_service_date, v_cursor.created_at, v_cursor.id))
             ORDER BY t.ist_service_date DESC, t.created_at DESC, t.id DESC
             LIMIT p_limit) x);
END $$;

REVOKE ALL ON FUNCTION private.guard_tiffin_entry(), private.check_tiffin_charge(),
                       private.guard_additional_charge(), private.tiffin_json(app.tiffin_entries)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.record_tiffin(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.text,
                    pg_catalog.bool, pg_catalog.text),
  app.list_tiffin_entries(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.date,
                          pg_catalog.int4, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.record_tiffin(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.text,
                    pg_catalog.bool, pg_catalog.text),
  app.list_tiffin_entries(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.date,
                          pg_catalog.int4, pg_catalog.uuid)
  TO app_backend;

COMMIT;
