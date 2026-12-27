-- 022: booking. pending -> approved | rejected; approved -> cancelled.
-- app_backend gets no table grant: it writes and reads only through the functions below.
-- Errors: 28000 no user, P0002 not found (also for another mess, membership or booking),
-- 22023 bad input (also a cursor outside the caller's list), MM001 idempotency key reused,
-- MM002 mess archived, MM014 service date not allowed (approval more than 7 days late),
-- MM015 tiffin already recorded, MM018 subscription not active, MM019 meal slot not in the
-- subscription, MM020 booking window closed (cut-off passed or more than 7 days ahead),
-- MM021 an active booking for this date and slot exists, MM022 booking is not in the required state.
-- Lock order: owner row, mess, membership, booking, subscription, payments, ledger.
--
-- Cancellation: nothing financial is updated. The entry gets a row in app.tiffin_cancellations,
-- its charge a charge_reversal. The next entry of the same subscription, date and slot points to
-- the cancelled one (replaces_tiffin_entry_id), and its charge to the reversed one
-- (replaces_ledger_entry_id). Both links are set by triggers, so app.record_tiffin needs no change.
BEGIN;

-- Cancelled and replaced tiffin entries ------------------------------------
ALTER TABLE app.tiffin_entries
  ADD COLUMN replaces_tiffin_entry_id uuid,
  ADD CONSTRAINT uq_tiffin_entry_tenant UNIQUE (id, mess_id, membership_id);
ALTER TABLE app.tiffin_entries
  ADD CONSTRAINT fk_tiffin_replaces FOREIGN KEY (replaces_tiffin_entry_id, mess_id, membership_id)
    REFERENCES app.tiffin_entries (id, mess_id, membership_id);
-- Only originals are unique per date and slot; a replacement needs a cancelled entry (guard below).
DROP INDEX app.uq_base_tiffin_entry;
CREATE UNIQUE INDEX uq_base_tiffin_entry
  ON app.tiffin_entries (plan_subscription_id, ist_service_date, meal_slot_id)
  WHERE NOT is_additional AND replaces_tiffin_entry_id IS NULL;
CREATE UNIQUE INDEX uq_tiffin_replaces ON app.tiffin_entries (replaces_tiffin_entry_id)
  WHERE replaces_tiffin_entry_id IS NOT NULL;

CREATE TABLE app.tiffin_cancellations (
  tiffin_entry_id          uuid PRIMARY KEY,
  mess_id                  uuid NOT NULL,
  membership_id            uuid NOT NULL,
  reversal_ledger_entry_id uuid UNIQUE,  -- NULL = the entry was unpriced
  created_by_user_id       uuid NOT NULL REFERENCES app.user_profiles (user_id),
  created_at               timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tiffin_entry_id, mess_id, membership_id)
    REFERENCES app.tiffin_entries (id, mess_id, membership_id),
  FOREIGN KEY (reversal_ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id)
);

-- Bookings -----------------------------------------------------------------
CREATE TABLE app.bookings (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id              uuid NOT NULL,
  membership_id        uuid NOT NULL,
  plan_subscription_id uuid NOT NULL,
  plan_revision_id     uuid NOT NULL,
  service_date         date NOT NULL,
  meal_slot_id         smallint NOT NULL,
  status               text NOT NULL DEFAULT 'pending'
                       CHECK (status IN ('pending','approved','rejected','cancelled')),
  tiffin_entry_id      uuid UNIQUE,
  decided_by_user_id   uuid REFERENCES app.user_profiles (user_id),
  decided_at           timestamptz,
  cancelled_by_user_id uuid REFERENCES app.user_profiles (user_id),
  cancelled_at         timestamptz,
  created_at           timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (plan_subscription_id, membership_id, mess_id, plan_revision_id)
    REFERENCES app.plan_subscriptions (id, membership_id, mess_id, plan_revision_id),
  FOREIGN KEY (plan_revision_id, mess_id, meal_slot_id)
    REFERENCES app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id),
  -- Deferred: approval names the entry first, so that its guard can see the approved booking.
  FOREIGN KEY (tiffin_entry_id, mess_id, membership_id)
    REFERENCES app.tiffin_entries (id, mess_id, membership_id) DEFERRABLE INITIALLY DEFERRED,
  CHECK ((status = 'pending') = (decided_at IS NULL)),
  CHECK ((decided_at IS NULL) = (decided_by_user_id IS NULL)),
  CHECK ((status IN ('approved','cancelled')) = (tiffin_entry_id IS NOT NULL)),
  CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL)),
  CHECK ((cancelled_at IS NULL) = (cancelled_by_user_id IS NULL))
);
CREATE UNIQUE INDEX uq_active_booking ON app.bookings (membership_id, service_date, meal_slot_id)
  WHERE status IN ('pending','approved');
CREATE INDEX ix_bookings_mess ON app.bookings (mess_id, service_date DESC, created_at DESC, id DESC);
CREATE INDEX ix_bookings_membership
  ON app.bookings (membership_id, service_date DESC, created_at DESC, id DESC);

-- No policy: with RLS on, a role that is ever granted a table by mistake still sees no row.
ALTER TABLE app.bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.tiffin_cancellations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.bookings, app.tiffin_cancellations FROM PUBLIC, anon, authenticated, app_backend;

CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON app.tiffin_cancellations
  FOR EACH ROW EXECUTE FUNCTION private.forbid_change();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON app.tiffin_cancellations
  FOR EACH STATEMENT EXECUTE FUNCTION private.forbid_change();

-- The state machine holds for every writer of the table.
CREATE FUNCTION private.guard_booking() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'pending' THEN
      RAISE EXCEPTION 'a booking starts as pending' USING ERRCODE = 'restrict_violation';
    END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE'
     OR ROW(NEW.id, NEW.mess_id, NEW.membership_id, NEW.plan_subscription_id, NEW.plan_revision_id,
            NEW.service_date, NEW.meal_slot_id, NEW.created_at)
        IS DISTINCT FROM
        ROW(OLD.id, OLD.mess_id, OLD.membership_id, OLD.plan_subscription_id, OLD.plan_revision_id,
            OLD.service_date, OLD.meal_slot_id, OLD.created_at)
     OR NOT (OLD.status = 'pending' AND NEW.status IN ('approved','rejected')
             OR OLD.status = 'approved' AND NEW.status = 'cancelled'
                AND ROW(NEW.tiffin_entry_id, NEW.decided_at, NEW.decided_by_user_id)
                    IS NOT DISTINCT FROM
                    ROW(OLD.tiffin_entry_id, OLD.decided_at, OLD.decided_by_user_id)) THEN
    RAISE EXCEPTION 'booking change not allowed' USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_booking BEFORE INSERT OR UPDATE OR DELETE ON app.bookings
  FOR EACH ROW EXECUTE FUNCTION private.guard_booking();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON app.bookings
  FOR EACH STATEMENT EXECUTE FUNCTION private.forbid_change();

-- Cut-offs (IST) -----------------------------------------------------------
-- Breakfast 21:00 on the previous day, lunch 10:00 and dinner 17:00 on the service date.
CREATE FUNCTION private.booking_cutoff(p_date pg_catalog.date, p_slot pg_catalog.int2)
RETURNS pg_catalog.timestamptz
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT (p_date + CASE s.code
            WHEN 'breakfast' THEN interval '-3 hours'
            WHEN 'lunch' THEN interval '10 hours'
            WHEN 'dinner' THEN interval '17 hours' END) AT TIME ZONE 'Asia/Kolkata'
    FROM app.meal_slots s WHERE s.id = p_slot
$$;

-- Open strictly before the cut-off, and at most 7 IST days ahead.
CREATE FUNCTION private.booking_window_open(
  p_date pg_catalog.date, p_slot pg_catalog.int2, p_at pg_catalog.timestamptz)
RETURNS pg_catalog.bool
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT p_at < private.booking_cutoff(p_date, p_slot)
     AND p_date <= (p_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date + 7
$$;

-- Replaces the 020 guard. New: cancelled entries do not count, a base entry after a cancellation
-- links to it, and an approved booking may post its own entry up to 7 days ahead.
CREATE OR REPLACE FUNCTION private.guard_tiffin_entry() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_today pg_catalog.date := (pg_catalog.now() AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date;
  v_last pg_catalog.date;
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
  -- At most 7 days back and never before the subscription started (IST). The future is
  -- allowed only for the entry that an approved booking names.
  v_last := v_today;
  IF NOT NEW.is_additional AND EXISTS (SELECT 1 FROM app.bookings b
       WHERE b.tiffin_entry_id = NEW.id AND b.status = 'approved' AND b.mess_id = NEW.mess_id
         AND b.plan_subscription_id = v_sub.id AND b.service_date = NEW.ist_service_date
         AND b.meal_slot_id = NEW.meal_slot_id) THEN
    v_last := v_today + 7;
  END IF;
  IF NEW.ist_service_date NOT BETWEEN
       GREATEST(v_today - 7, (v_sub.started_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date)
       AND v_last THEN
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
  v_has_base := EXISTS (SELECT 1 FROM app.tiffin_entries t
     WHERE t.plan_subscription_id = v_sub.id AND t.mess_id = NEW.mess_id
       AND t.ist_service_date = NEW.ist_service_date AND t.meal_slot_id = NEW.meal_slot_id
       AND NOT t.is_additional
       AND NOT EXISTS (SELECT 1 FROM app.tiffin_cancellations c WHERE c.tiffin_entry_id = t.id));
  IF NOT NEW.is_additional AND v_has_base THEN
    RAISE EXCEPTION 'tiffin already recorded' USING ERRCODE = 'MM015';
  END IF;
  IF NEW.is_additional AND NOT v_has_base THEN
    RAISE EXCEPTION 'record the first tiffin before an additional one' USING ERRCODE = 'MM017';
  END IF;

  -- Never taken from the writer. With no live base, the chain's last entry is the cancelled one.
  NEW.replaces_tiffin_entry_id := NULL;
  IF NOT NEW.is_additional THEN
    SELECT t.id INTO NEW.replaces_tiffin_entry_id FROM app.tiffin_entries t
     WHERE t.plan_subscription_id = v_sub.id AND t.mess_id = NEW.mess_id
       AND t.ist_service_date = NEW.ist_service_date AND t.meal_slot_id = NEW.meal_slot_id
       AND NOT t.is_additional
       AND NOT EXISTS (SELECT 1 FROM app.tiffin_entries n WHERE n.replaces_tiffin_entry_id = t.id);
  END IF;
  RETURN NEW;
END $$;

-- A base tiffin_charge after a reversal replaces the reversed one. The name sorts before
-- guard_ledger_insert, which then validates the link.
CREATE FUNCTION private.fill_tiffin_replaces() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);
  SELECT l.id INTO NEW.replaces_ledger_entry_id FROM app.ledger_entries l
   WHERE l.mess_id = NEW.mess_id AND l.membership_id = NEW.membership_id
     AND l.plan_subscription_id = NEW.plan_subscription_id AND l.entry_type = 'tiffin_charge'
     AND l.ist_service_date = NEW.ist_service_date AND l.meal_slot_id = NEW.meal_slot_id
     AND private.is_reversed(l.id)
     AND NOT EXISTS (SELECT 1 FROM app.ledger_entries n WHERE n.replaces_ledger_entry_id = l.id);
  RETURN NEW;
END $$;
CREATE TRIGGER fill_tiffin_replaces BEFORE INSERT ON app.ledger_entries
  FOR EACH ROW WHEN (NEW.entry_type = 'tiffin_charge' AND NEW.replaces_ledger_entry_id IS NULL)
  EXECUTE FUNCTION private.fill_tiffin_replaces();

-- 020's entry JSON plus cancelledAt, so a reversed tiffin is never shown as a live one.
CREATE OR REPLACE FUNCTION private.tiffin_json(p_entry app.tiffin_entries)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_entry.id, 'membershipId', p_entry.membership_id,
    'subscriptionId', p_entry.plan_subscription_id, 'serviceDate', p_entry.ist_service_date,
    'mealSlot', s.code, 'additional', p_entry.is_additional,
    'charge', (SELECT pg_catalog.jsonb_build_object('ledgerEntryId', l.id, 'amountPaise', l.amount_paise)
                 FROM app.ledger_entries l
                WHERE l.id = p_entry.ledger_entry_id AND l.mess_id = p_entry.mess_id),
    'cancelledAt', (SELECT c.created_at FROM app.tiffin_cancellations c
                     WHERE c.tiffin_entry_id = p_entry.id AND c.mess_id = p_entry.mess_id),
    'createdAt', p_entry.created_at)
  FROM app.meal_slots s WHERE s.id = p_entry.meal_slot_id
$$;

CREATE FUNCTION private.booking_json(p_booking app.bookings)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_booking.id, 'membershipId', p_booking.membership_id,
    'subscriptionId', p_booking.plan_subscription_id, 'serviceDate', p_booking.service_date,
    'mealSlot', s.code, 'status', p_booking.status, 'tiffinEntryId', p_booking.tiffin_entry_id,
    'cutoffAt', private.booking_cutoff(p_booking.service_date, p_booking.meal_slot_id),
    'createdAt', p_booking.created_at, 'decidedAt', p_booking.decided_at,
    'cancelledAt', p_booking.cancelled_at)
  FROM app.meal_slots s WHERE s.id = p_booking.meal_slot_id
$$;

-- The customer asks for one tiffin of their own subscription.
CREATE FUNCTION app.request_booking(
  p_mess pg_catalog.uuid, p_subscription pg_catalog.uuid, p_service_date pg_catalog.date,
  p_meal_slot pg_catalog.text, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_membership pg_catalog.uuid;
  v_slot pg_catalog.int2;
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_mess pg_catalog.text;
  v_sub app.plan_subscriptions;
  v_booking app.bookings;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  SELECT id INTO v_membership FROM app.memberships
   WHERE mess_id = p_mess AND customer_user_id = v_user AND status = 'active';
  IF v_membership IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT id INTO v_slot FROM app.meal_slots WHERE code = p_meal_slot;
  IF p_subscription IS NULL OR p_service_date IS NULL OR NOT pg_catalog.isfinite(p_service_date)
     OR v_slot IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid booking input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.jsonb_build_array(
    p_mess, p_subscription, pg_catalog.to_char(p_service_date, 'YYYY-MM-DD'), v_slot
  )::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, actor_user_id, operation, idempotency_key, request_hash)
  VALUES ('actor', v_user, 'booking.request', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'actor' AND scope_id = v_user
       AND operation = 'booking.request' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  SELECT status INTO v_mess FROM app.messes WHERE id = p_mess FOR SHARE;
  PERFORM 1 FROM app.memberships
   WHERE id = v_membership AND mess_id = p_mess AND status = 'active' FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT * INTO v_sub FROM app.plan_subscriptions
   WHERE id = p_subscription AND mess_id = p_mess AND membership_id = v_membership FOR SHARE;
  IF v_sub.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_mess = 'archived' THEN
    RAISE EXCEPTION 'mess is archived' USING ERRCODE = 'MM002';
  END IF;
  IF v_sub.status <> 'active' THEN
    RAISE EXCEPTION 'subscription is not active' USING ERRCODE = 'MM018';
  END IF;
  PERFORM 1 FROM app.plan_subscription_slots
   WHERE plan_subscription_id = v_sub.id AND mess_id = p_mess AND meal_slot_id = v_slot AND is_active
     FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'meal slot is not in this subscription' USING ERRCODE = 'MM019';
  END IF;
  IF NOT private.booking_window_open(p_service_date, v_slot, pg_catalog.clock_timestamp())
     OR p_service_date < (v_sub.started_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date THEN
    RAISE EXCEPTION 'booking window is closed' USING ERRCODE = 'MM020';
  END IF;
  IF EXISTS (SELECT 1 FROM app.tiffin_entries t
              WHERE t.mess_id = p_mess AND t.membership_id = v_membership
                AND t.ist_service_date = p_service_date AND t.meal_slot_id = v_slot
                AND NOT t.is_additional
                AND NOT EXISTS (SELECT 1 FROM app.tiffin_cancellations c WHERE c.tiffin_entry_id = t.id)) THEN
    RAISE EXCEPTION 'tiffin already recorded' USING ERRCODE = 'MM015';
  END IF;

  INSERT INTO app.bookings (mess_id, membership_id, plan_subscription_id, plan_revision_id,
    service_date, meal_slot_id)
  VALUES (p_mess, v_membership, v_sub.id, v_sub.plan_revision_id, p_service_date, v_slot)
  ON CONFLICT (membership_id, service_date, meal_slot_id) WHERE status IN ('pending','approved')
    DO NOTHING
  RETURNING * INTO v_booking;
  IF v_booking.id IS NULL THEN
    RAISE EXCEPTION 'this date and slot is already booked' USING ERRCODE = 'MM021';
  END IF;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (p_mess, v_user, 'booking.requested', 'booking', v_booking.id);

  v_response := private.booking_json(v_booking);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- The owner approves: the booking gets its tiffin entry (and charge, if per_tiffin). An entry the
-- owner already recorded for that date and slot is linked instead, so nothing is charged twice.
CREATE FUNCTION app.approve_booking(
  p_mess pg_catalog.uuid, p_booking pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_mess pg_catalog.text;
  v_membership pg_catalog.text;
  v_booking app.bookings;
  v_entry app.tiffin_entries;
  v_price pg_catalog.int8;  -- NULL for monthly_fixed
  v_charge pg_catalog.uuid;
BEGIN
  IF p_booking IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid approval input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_booking::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'booking.approve', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'booking.approve' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  -- membership_id never changes, so it can be read before the locks.
  SELECT * INTO v_booking FROM app.bookings WHERE id = p_booking AND mess_id = p_mess;
  IF v_booking.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  SELECT status INTO v_mess FROM app.messes WHERE id = p_mess FOR SHARE;
  SELECT status INTO v_membership FROM app.memberships
   WHERE id = v_booking.membership_id AND mess_id = p_mess FOR NO KEY UPDATE;
  SELECT * INTO v_booking FROM app.bookings WHERE id = p_booking AND mess_id = p_mess FOR UPDATE;
  IF v_booking.status <> 'pending' THEN
    RAISE EXCEPTION 'booking is already %', v_booking.status USING ERRCODE = 'MM022';
  END IF;
  IF v_mess = 'archived' THEN
    RAISE EXCEPTION 'mess is archived' USING ERRCODE = 'MM002';
  END IF;
  PERFORM 1 FROM app.plan_subscriptions
   WHERE id = v_booking.plan_subscription_id AND mess_id = p_mess AND status = 'active' FOR SHARE;
  IF NOT FOUND OR v_membership <> 'active' THEN
    RAISE EXCEPTION 'subscription is not active' USING ERRCODE = 'MM018';
  END IF;

  SELECT * INTO v_entry FROM app.tiffin_entries t
   WHERE t.mess_id = p_mess AND t.membership_id = v_booking.membership_id
     AND t.ist_service_date = v_booking.service_date AND t.meal_slot_id = v_booking.meal_slot_id
     AND NOT t.is_additional
     AND NOT EXISTS (SELECT 1 FROM app.tiffin_cancellations c WHERE c.tiffin_entry_id = t.id);
  IF v_entry.id IS NOT NULL AND v_entry.plan_subscription_id <> v_booking.plan_subscription_id THEN
    RAISE EXCEPTION 'tiffin already recorded' USING ERRCODE = 'MM015';
  END IF;

  IF v_entry.id IS NULL THEN
    v_entry.id := pg_catalog.gen_random_uuid();
    SELECT per_tiffin_fee_paise INTO v_price FROM app.plan_revisions
     WHERE id = v_booking.plan_revision_id AND mess_id = p_mess;
    IF v_price IS NOT NULL THEN
      v_charge := pg_catalog.gen_random_uuid();
    END IF;
    -- The booking first: the entry's guard allows a future date only for a named, approved booking.
    UPDATE app.bookings SET status = 'approved', tiffin_entry_id = v_entry.id,
           decided_by_user_id = v_user, decided_at = pg_catalog.now()
     WHERE id = p_booking RETURNING * INTO v_booking;
    INSERT INTO app.tiffin_entries (id, mess_id, membership_id, plan_subscription_id, plan_revision_id,
      ist_service_date, meal_slot_id, ledger_entry_id, created_by_user_id)
    VALUES (v_entry.id, p_mess, v_booking.membership_id, v_booking.plan_subscription_id,
      v_booking.plan_revision_id, v_booking.service_date, v_booking.meal_slot_id, v_charge, v_user);
    IF v_charge IS NOT NULL THEN
      INSERT INTO app.ledger_entries (id, mess_id, membership_id, entry_type, amount_paise,
        plan_subscription_id, plan_revision_id, ist_service_date, meal_slot_id, unit_price_paise,
        created_by_user_id)
      VALUES (v_charge, p_mess, v_booking.membership_id, 'tiffin_charge', v_price,
        v_booking.plan_subscription_id, v_booking.plan_revision_id, v_booking.service_date,
        v_booking.meal_slot_id, v_price, v_user);
    END IF;
  ELSE
    UPDATE app.bookings SET status = 'approved', tiffin_entry_id = v_entry.id,
           decided_by_user_id = v_user, decided_at = pg_catalog.now()
     WHERE id = p_booking RETURNING * INTO v_booking;
    v_charge := v_entry.ledger_entry_id;
  END IF;

  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'booking.approved', 'booking', p_booking,
    pg_catalog.jsonb_build_object('tiffinEntryId', v_booking.tiffin_entry_id, 'ledgerEntryId', v_charge));

  v_response := private.booking_json(v_booking) || pg_catalog.jsonb_build_object('charge',
    (SELECT pg_catalog.jsonb_build_object('ledgerEntryId', l.id, 'amountPaise', l.amount_paise)
       FROM app.ledger_entries l WHERE l.id = v_charge AND l.mess_id = p_mess));
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- The owner rejects. Allowed in any mess status and on any date. Nothing is charged.
CREATE FUNCTION app.reject_booking(
  p_mess pg_catalog.uuid, p_booking pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_booking app.bookings;
BEGIN
  IF p_booking IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid rejection input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_booking::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, mess_id, operation, idempotency_key, request_hash)
  VALUES ('mess', p_mess, 'booking.reject', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'mess' AND scope_id = p_mess
       AND operation = 'booking.reject' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  SELECT * INTO v_booking FROM app.bookings WHERE id = p_booking AND mess_id = p_mess;
  IF v_booking.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  PERFORM 1 FROM app.messes WHERE id = p_mess FOR SHARE;
  PERFORM private.lock_membership(v_booking.membership_id, p_mess);
  SELECT * INTO v_booking FROM app.bookings WHERE id = p_booking AND mess_id = p_mess FOR UPDATE;
  IF v_booking.status <> 'pending' THEN
    RAISE EXCEPTION 'booking is already %', v_booking.status USING ERRCODE = 'MM022';
  END IF;

  UPDATE app.bookings SET status = 'rejected', decided_by_user_id = v_user, decided_at = pg_catalog.now()
   WHERE id = p_booking RETURNING * INTO v_booking;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id)
  VALUES (p_mess, v_user, 'booking.rejected', 'booking', p_booking);

  v_response := private.booking_json(v_booking);
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- Cancels an approved booking: the customer before the cut-off, the active owner at any time.
-- Money already allocated to the charge goes back to the payment's credit.
CREATE FUNCTION app.cancel_booking(
  p_mess pg_catalog.uuid, p_booking pg_catalog.uuid, p_idempotency_key pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_owner pg_catalog.bool;
  v_hash pg_catalog.text;
  v_record pg_catalog.uuid;
  v_old_hash pg_catalog.text;
  v_response pg_catalog.jsonb;
  v_booking app.bookings;
  v_charge pg_catalog.uuid;
  v_net pg_catalog.int8;
  v_reversal pg_catalog.uuid;
  v_alloc record;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  PERFORM 1 FROM app.mess_staff
   WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active' FOR SHARE;
  v_owner := FOUND;
  SELECT * INTO v_booking FROM app.bookings WHERE id = p_booking AND mess_id = p_mess;
  IF NOT v_owner AND NOT EXISTS (SELECT 1 FROM app.memberships
       WHERE id = v_booking.membership_id AND mess_id = p_mess
         AND customer_user_id = v_user AND status = 'active') THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF p_booking IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(p_idempotency_key) NOT BETWEEN 8 AND 200 THEN
    RAISE EXCEPTION 'invalid cancel input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF v_booking.id IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  v_hash := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
    pg_catalog.jsonb_build_array(p_mess, p_booking)::pg_catalog.text, 'UTF8')), 'hex');

  INSERT INTO app.idempotency_records (scope_type, actor_user_id, operation, idempotency_key, request_hash)
  VALUES ('actor', v_user, 'booking.cancel', p_idempotency_key, v_hash)
  ON CONFLICT (scope_type, scope_id, operation, idempotency_key) DO NOTHING
  RETURNING id INTO v_record;

  IF v_record IS NULL THEN
    SELECT request_hash, response INTO v_old_hash, v_response FROM app.idempotency_records
     WHERE scope_type = 'actor' AND scope_id = v_user
       AND operation = 'booking.cancel' AND idempotency_key = p_idempotency_key;
    IF v_old_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION 'idempotency key was used with a different request' USING ERRCODE = 'MM001';
    END IF;
    RETURN v_response;
  END IF;

  PERFORM 1 FROM app.messes WHERE id = p_mess FOR SHARE;
  PERFORM private.lock_membership(v_booking.membership_id, p_mess);
  SELECT * INTO v_booking FROM app.bookings WHERE id = p_booking AND mess_id = p_mess FOR UPDATE;
  IF v_booking.status <> 'approved' THEN
    RAISE EXCEPTION 'booking is %, not approved', v_booking.status USING ERRCODE = 'MM022';
  END IF;
  IF NOT v_owner AND pg_catalog.clock_timestamp()
       >= private.booking_cutoff(v_booking.service_date, v_booking.meal_slot_id) THEN
    RAISE EXCEPTION 'booking window is closed' USING ERRCODE = 'MM020';
  END IF;

  SELECT ledger_entry_id INTO v_charge FROM app.tiffin_entries
   WHERE id = v_booking.tiffin_entry_id AND mess_id = p_mess;
  IF v_charge IS NOT NULL THEN
    PERFORM 1 FROM app.payments p
     WHERE p.mess_id = p_mess AND p.id IN (SELECT a.payment_id FROM app.payment_allocations a
                                            WHERE a.ledger_entry_id = v_charge AND a.mess_id = p_mess)
     ORDER BY p.id FOR NO KEY UPDATE;
    FOR v_alloc IN
      SELECT a.id, a.amount_paise - COALESCE((SELECT sum(r.amount_paise) FROM app.allocation_reversals r
                                               WHERE r.allocation_id = a.id), 0) AS left_paise
        FROM app.payment_allocations a
       WHERE a.ledger_entry_id = v_charge AND a.mess_id = p_mess
       ORDER BY a.id
    LOOP
      IF v_alloc.left_paise > 0 THEN
        INSERT INTO app.allocation_reversals (mess_id, membership_id, allocation_id, amount_paise,
          reason, created_by_user_id)
        VALUES (p_mess, v_booking.membership_id, v_alloc.id, v_alloc.left_paise,
          'booking cancelled', v_user);
      END IF;
    END LOOP;
    v_net := private.charge_net(v_charge);
    IF v_net > 0 THEN
      INSERT INTO app.ledger_entries (mess_id, membership_id, entry_type, amount_paise,
        reverses_ledger_entry_id, reason, created_by_user_id)
      VALUES (p_mess, v_booking.membership_id, 'charge_reversal', -v_net, v_charge,
        'booking cancelled', v_user)
      RETURNING id INTO v_reversal;
    END IF;
  END IF;

  INSERT INTO app.tiffin_cancellations (tiffin_entry_id, mess_id, membership_id,
    reversal_ledger_entry_id, created_by_user_id)
  VALUES (v_booking.tiffin_entry_id, p_mess, v_booking.membership_id, v_reversal, v_user);
  UPDATE app.bookings SET status = 'cancelled', cancelled_by_user_id = v_user, cancelled_at = pg_catalog.now()
   WHERE id = p_booking RETURNING * INTO v_booking;
  INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
  VALUES (p_mess, v_user, 'booking.cancelled', 'booking', p_booking,
    pg_catalog.jsonb_build_object('tiffinEntryId', v_booking.tiffin_entry_id,
      'reversalLedgerEntryId', v_reversal, 'byOwner', v_owner));

  v_response := private.booking_json(v_booking) || pg_catalog.jsonb_build_object('reversal',
    (SELECT pg_catalog.jsonb_build_object('ledgerEntryId', l.id, 'amountPaise', l.amount_paise)
       FROM app.ledger_entries l WHERE l.id = v_reversal AND l.mess_id = p_mess));
  UPDATE app.idempotency_records SET response = v_response WHERE id = v_record;
  RETURN v_response;
END $$;

-- Active owner: every booking of the mess. Of a customer, only the display name leaves it.
-- Latest service date first. p_before is the id of the last row of the previous page.
CREATE FUNCTION app.list_mess_bookings(
  p_mess pg_catalog.uuid, p_status pg_catalog.text, p_from pg_catalog.date, p_to pg_catalog.date,
  p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_cursor app.bookings;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM app.mess_staff
                  WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active') THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_from > p_to
     OR p_status NOT IN ('pending','approved','rejected','cancelled') THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT * INTO v_cursor FROM app.bookings WHERE id = p_before AND mess_id = p_mess;
    IF v_cursor.id IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             private.booking_json(x.b) || pg_catalog.jsonb_build_object('displayName', x.display_name)
             ORDER BY x.service_date DESC, x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT b, b.service_date, b.created_at, b.id, u.display_name
              FROM app.bookings b
              JOIN app.memberships m ON m.id = b.membership_id AND m.mess_id = b.mess_id
              JOIN app.user_profiles u ON u.user_id = m.customer_user_id
             WHERE b.mess_id = p_mess
               AND (p_status IS NULL OR b.status = p_status)
               AND (p_from IS NULL OR b.service_date >= p_from)
               AND (p_to IS NULL OR b.service_date <= p_to)
               AND (p_before IS NULL OR (b.service_date, b.created_at, b.id)
                      < (v_cursor.service_date, v_cursor.created_at, v_cursor.id))
             ORDER BY b.service_date DESC, b.created_at DESC, b.id DESC
             LIMIT p_limit) x);
END $$;

-- A customer with an active membership: their own bookings in that mess.
CREATE FUNCTION app.list_my_bookings(
  p_mess pg_catalog.uuid, p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_membership pg_catalog.uuid;
  v_cursor app.bookings;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  SELECT id INTO v_membership FROM app.memberships
   WHERE mess_id = p_mess AND customer_user_id = v_user AND status = 'active';
  IF v_membership IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT * INTO v_cursor FROM app.bookings
     WHERE id = p_before AND mess_id = p_mess AND membership_id = v_membership;
    IF v_cursor.id IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(private.booking_json(x.b)
             ORDER BY x.service_date DESC, x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT b, b.service_date, b.created_at, b.id
              FROM app.bookings b
             WHERE b.mess_id = p_mess AND b.membership_id = v_membership
               AND (p_before IS NULL OR (b.service_date, b.created_at, b.id)
                      < (v_cursor.service_date, v_cursor.created_at, v_cursor.id))
             ORDER BY b.service_date DESC, b.created_at DESC, b.id DESC
             LIMIT p_limit) x);
END $$;

REVOKE ALL ON FUNCTION private.guard_booking(), private.fill_tiffin_replaces(),
                       private.booking_cutoff(pg_catalog.date, pg_catalog.int2),
                       private.booking_window_open(pg_catalog.date, pg_catalog.int2, pg_catalog.timestamptz),
                       private.booking_json(app.bookings)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.request_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.text, pg_catalog.text),
  app.approve_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
  app.reject_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
  app.cancel_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
  app.list_mess_bookings(pg_catalog.uuid, pg_catalog.text, pg_catalog.date, pg_catalog.date,
                         pg_catalog.int4, pg_catalog.uuid),
  app.list_my_bookings(pg_catalog.uuid, pg_catalog.int4, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.request_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.text, pg_catalog.text),
  app.approve_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
  app.reject_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
  app.cancel_booking(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.text),
  app.list_mess_bookings(pg_catalog.uuid, pg_catalog.text, pg_catalog.date, pg_catalog.date,
                         pg_catalog.int4, pg_catalog.uuid),
  app.list_my_bookings(pg_catalog.uuid, pg_catalog.int4, pg_catalog.uuid)
  TO app_backend;

COMMIT;
