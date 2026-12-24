-- 008: cross-table guards and immutability
BEGIN;

-- Append-only tables -------------------------------------------------------
CREATE FUNCTION private.forbid_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION '% on %.% is not allowed: rows are immutable', TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME
    USING ERRCODE = 'restrict_violation';
END $$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['ledger_entries','charge_details','audit_events',
    'plan_subscription_price_versions','payments','payment_allocations',
    'allocation_reversals','payment_refund_events'] LOOP
    EXECUTE format('CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON app.%I
                    FOR EACH ROW EXECUTE FUNCTION private.forbid_change()', t);
    EXECUTE format('CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON app.%I
                    FOR EACH STATEMENT EXECUTE FUNCTION private.forbid_change()', t);
  END LOOP;
END $$;

-- Published plan revisions -------------------------------------------------
CREATE FUNCTION private.guard_plan_revision() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP <> 'INSERT' AND OLD.published_at IS NOT NULL THEN
    RAISE EXCEPTION 'published plan revision is immutable' USING ERRCODE = 'restrict_violation';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  IF NEW.published_at IS NOT NULL AND NOT EXISTS
     (SELECT 1 FROM app.plan_meal_slots WHERE plan_revision_id = NEW.id) THEN
    RAISE EXCEPTION 'a plan revision needs at least one meal slot before publishing'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_plan_revision BEFORE INSERT OR UPDATE OR DELETE ON app.plan_revisions
  FOR EACH ROW EXECUTE FUNCTION private.guard_plan_revision();

CREATE FUNCTION private.guard_plan_meal_slot() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE ids uuid[] := '{}'; r record;
BEGIN
  IF TG_OP <> 'INSERT' THEN ids := ids || OLD.plan_revision_id; END IF;
  IF TG_OP <> 'DELETE' THEN ids := ids || NEW.plan_revision_id; END IF;
  -- Row lock: a concurrent publish cannot slip past this check.
  FOR r IN SELECT published_at FROM app.plan_revisions WHERE id = ANY (ids) ORDER BY id FOR UPDATE LOOP
    IF r.published_at IS NOT NULL THEN
      RAISE EXCEPTION 'meal slots of a published revision are immutable'
        USING ERRCODE = 'restrict_violation';
    END IF;
  END LOOP;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_plan_meal_slot BEFORE INSERT OR UPDATE OR DELETE ON app.plan_meal_slots
  FOR EACH ROW EXECUTE FUNCTION private.guard_plan_meal_slot();

-- Ownership: mess limit, and owner is never a customer of the same mess ----
CREATE FUNCTION private.guard_mess_staff() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE lim integer; n integer;
BEGIN
  IF NEW.status <> 'active' THEN RETURN NEW; END IF;
  INSERT INTO app.owner_mess_limits (owner_user_id) VALUES (NEW.user_id) ON CONFLICT DO NOTHING;
  SELECT max_active_messes INTO lim FROM app.owner_mess_limits
   WHERE owner_user_id = NEW.user_id FOR UPDATE;
  PERFORM 1 FROM app.messes WHERE id = NEW.mess_id FOR NO KEY UPDATE;
  SELECT count(*) INTO n FROM app.mess_staff s JOIN app.messes m ON m.id = s.mess_id
   WHERE s.user_id = NEW.user_id AND s.status = 'active' AND m.status <> 'archived' AND s.id <> NEW.id;
  IF n >= lim AND EXISTS (SELECT 1 FROM app.messes WHERE id = NEW.mess_id AND status <> 'archived') THEN
    RAISE EXCEPTION 'active mess limit (%) reached', lim USING ERRCODE = 'check_violation';
  END IF;
  IF EXISTS (SELECT 1 FROM app.memberships WHERE mess_id = NEW.mess_id
             AND customer_user_id = NEW.user_id AND status IN ('pending','active')) THEN
    RAISE EXCEPTION 'a customer of this mess cannot become its owner' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_mess_staff BEFORE INSERT OR UPDATE ON app.mess_staff
  FOR EACH ROW EXECUTE FUNCTION private.guard_mess_staff();

CREATE FUNCTION private.guard_owner_not_customer() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  PERFORM 1 FROM app.messes WHERE id = NEW.mess_id FOR NO KEY UPDATE;
  IF NEW.status IN ('pending','active') AND EXISTS (SELECT 1 FROM app.mess_staff
       WHERE mess_id = NEW.mess_id AND user_id = NEW.customer_user_id AND status = 'active') THEN
    RAISE EXCEPTION 'owner cannot be a customer of the same mess' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_owner_membership BEFORE INSERT OR UPDATE ON app.memberships
  FOR EACH ROW EXECUTE FUNCTION private.guard_owner_not_customer();
CREATE TRIGGER guard_owner_join_request BEFORE INSERT OR UPDATE ON app.join_requests
  FOR EACH ROW EXECUTE FUNCTION private.guard_owner_not_customer();

-- An ended subscription must release its slots in the same transaction ------
CREATE FUNCTION private.check_slot_release() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE sub uuid;
BEGIN
  IF TG_TABLE_NAME = 'plan_subscriptions' THEN sub := NEW.id; ELSE sub := NEW.plan_subscription_id; END IF;
  IF EXISTS (SELECT 1 FROM app.plan_subscriptions s
             JOIN app.plan_subscription_slots x ON x.plan_subscription_id = s.id
             WHERE s.id = sub AND s.status <> 'active' AND x.is_active) THEN
    RAISE EXCEPTION 'ended subscription still holds active meal slots' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER check_slot_release_sub AFTER UPDATE ON app.plan_subscriptions
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.check_slot_release();
CREATE CONSTRAINT TRIGGER check_slot_release_slot AFTER INSERT OR UPDATE ON app.plan_subscription_slots
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.check_slot_release();

-- Money helpers ------------------------------------------------------------
CREATE FUNCTION private.lock_membership(p uuid) RETURNS void
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  -- NO KEY UPDATE: serializes money writes without blocking unrelated FK checks.
  PERFORM 1 FROM app.memberships WHERE id = p FOR NO KEY UPDATE;
END $$;

CREATE FUNCTION private.net_allocated_to_charge(p uuid) RETURNS numeric
LANGUAGE sql SET search_path = '' AS $$
  SELECT COALESCE(sum(a.amount_paise - COALESCE(
           (SELECT sum(v.amount_paise) FROM app.allocation_reversals v WHERE v.allocation_id = a.id), 0)), 0)
  FROM app.payment_allocations a WHERE a.ledger_entry_id = p
$$;

CREATE FUNCTION private.payment_credit(p uuid) RETURNS numeric
LANGUAGE sql SET search_path = '' AS $$
  SELECT pay.amount_paise
    - COALESCE((SELECT sum(a.amount_paise) FROM app.payment_allocations a WHERE a.payment_id = p), 0)
    + COALESCE((SELECT sum(v.amount_paise) FROM app.allocation_reversals v
                JOIN app.payment_allocations a ON a.id = v.allocation_id WHERE a.payment_id = p), 0)
    - COALESCE((SELECT sum(f.amount_paise) FROM app.payment_refunds f
                WHERE f.payment_id = p AND f.status IN ('pending','succeeded')), 0)
  FROM app.payments pay WHERE pay.id = p
$$;

-- A charge's net value: itself plus its negative corrections.
CREATE FUNCTION private.charge_net(p uuid) RETURNS numeric
LANGUAGE sql SET search_path = '' AS $$
  SELECT e.amount_paise + COALESCE((SELECT sum(c.amount_paise) FROM app.ledger_entries c
           WHERE c.corrects_ledger_entry_id = e.id AND c.amount_paise < 0), 0)
  FROM app.ledger_entries e WHERE e.id = p
$$;

CREATE FUNCTION private.is_reversed(p uuid) RETURNS boolean
LANGUAGE sql SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM app.ledger_entries WHERE reverses_ledger_entry_id = p)
$$;

-- Ledger rules -------------------------------------------------------------
CREATE FUNCTION private.guard_ledger_insert() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE t app.ledger_entries; kind text;
BEGIN
  PERFORM private.lock_membership(NEW.membership_id);

  IF NEW.plan_subscription_id IS NOT NULL AND NEW.plan_revision_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM app.plan_subscriptions s
                     JOIN app.plan_revisions r ON r.plan_id = s.plan_id
                     WHERE s.id = NEW.plan_subscription_id AND r.id = NEW.plan_revision_id) THEN
    RAISE EXCEPTION 'plan revision does not belong to the subscription plan'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.entry_type IN ('monthly_charge','tiffin_charge') THEN
    SELECT plan_type INTO kind FROM app.plan_revisions WHERE id = NEW.plan_revision_id;
    IF kind IS DISTINCT FROM (CASE NEW.entry_type WHEN 'monthly_charge'
                              THEN 'monthly_fixed' ELSE 'per_tiffin' END) THEN
      RAISE EXCEPTION '% does not match plan type %', NEW.entry_type, kind USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF NEW.entry_type = 'charge_reversal' THEN
    SELECT * INTO t FROM app.ledger_entries WHERE id = NEW.reverses_ledger_entry_id;
    IF t.entry_type = 'charge_reversal' THEN
      RAISE EXCEPTION 'a charge_reversal cannot be reversed' USING ERRCODE = 'check_violation';
    END IF;
    IF t.amount_paise < 0 THEN
      RAISE EXCEPTION 'a negative correction cannot be reversed' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.amount_paise <> -private.charge_net(t.id) THEN
      RAISE EXCEPTION 'reversal must cancel the full net amount of its target' USING ERRCODE = 'check_violation';
    END IF;
    IF private.net_allocated_to_charge(t.id) <> 0 THEN
      RAISE EXCEPTION 'reverse the allocations of this charge first' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF NEW.entry_type = 'tiffin_charge_correction' THEN
    SELECT * INTO t FROM app.ledger_entries WHERE id = NEW.corrects_ledger_entry_id;
    IF t.entry_type NOT IN ('tiffin_charge','additional_tiffin_charge') OR private.is_reversed(t.id) THEN
      RAISE EXCEPTION 'correction must target an unreversed tiffin charge' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.amount_paise < 0 AND private.charge_net(t.id) + NEW.amount_paise
                                < private.net_allocated_to_charge(t.id) THEN
      RAISE EXCEPTION 'correction exceeds the unallocated part of the charge' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF NEW.replaces_ledger_entry_id IS NOT NULL THEN
    SELECT * INTO t FROM app.ledger_entries WHERE id = NEW.replaces_ledger_entry_id;
    IF t.entry_type <> NEW.entry_type
       OR t.plan_subscription_id <> NEW.plan_subscription_id
       OR t.billing_period IS DISTINCT FROM NEW.billing_period
       OR t.ist_service_date IS DISTINCT FROM NEW.ist_service_date
       OR t.meal_slot_id IS DISTINCT FROM NEW.meal_slot_id
       OR NOT private.is_reversed(t.id) THEN
      RAISE EXCEPTION 'replacement must match an already reversed charge' USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_ledger_insert BEFORE INSERT ON app.ledger_entries
  FOR EACH ROW EXECUTE FUNCTION private.guard_ledger_insert();

-- Every monthly_charge has details that reproduce its amount exactly (NUMERIC, half-up).
CREATE FUNCTION private.check_monthly_details() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE e app.ledger_entries; d app.charge_details; entry uuid;
BEGIN
  IF TG_TABLE_NAME = 'ledger_entries' THEN entry := NEW.id; ELSE entry := NEW.ledger_entry_id; END IF;
  SELECT * INTO e FROM app.ledger_entries WHERE id = entry;
  SELECT * INTO d FROM app.charge_details WHERE ledger_entry_id = entry;
  IF e.entry_type <> 'monthly_charge' THEN
    IF d.ledger_entry_id IS NOT NULL THEN
      RAISE EXCEPTION 'charge_details is only for monthly_charge' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
  END IF;
  IF d.ledger_entry_id IS NULL THEN
    RAISE EXCEPTION 'monthly_charge % has no charge_details', entry USING ERRCODE = 'check_violation';
  END IF;
  IF d.calculation_method = 'owner_final' THEN
    IF e.replaces_ledger_entry_id IS NULL OR e.amount_paise <> d.final_fee_paise
       OR e.created_by_user_id IS NULL THEN
      RAISE EXCEPTION 'owner_final must replace a reversed charge, name its actor and match final_fee_paise'
        USING ERRCODE = 'check_violation';
    END IF;
  ELSIF d.total_days_in_month <>
          EXTRACT(day FROM (e.billing_period + interval '1 month' - interval '1 day'))
     OR e.amount_paise <> round(d.monthly_fee_paise::numeric * d.days_billed / d.total_days_in_month) THEN
    RAISE EXCEPTION 'amount does not reproduce from charge_details' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER check_monthly_entry AFTER INSERT ON app.ledger_entries
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.check_monthly_details();
CREATE CONSTRAINT TRIGGER check_monthly_detail AFTER INSERT ON app.charge_details
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.check_monthly_details();

-- Allocation, allocation reversal and refund limits ------------------------
CREATE FUNCTION private.guard_allocation() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE e app.ledger_entries;
BEGIN
  PERFORM private.lock_membership(NEW.membership_id);
  SELECT * INTO e FROM app.ledger_entries WHERE id = NEW.ledger_entry_id;
  IF e.amount_paise <= 0 OR private.is_reversed(e.id) THEN
    RAISE EXCEPTION 'cannot allocate to a credit or reversed entry' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.amount_paise > private.charge_net(e.id) - private.net_allocated_to_charge(e.id) THEN
    RAISE EXCEPTION 'allocation exceeds the unpaid part of the charge' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.amount_paise > private.payment_credit(NEW.payment_id) THEN
    RAISE EXCEPTION 'allocation exceeds available payment credit' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_allocation BEFORE INSERT ON app.payment_allocations
  FOR EACH ROW EXECUTE FUNCTION private.guard_allocation();

CREATE FUNCTION private.guard_allocation_reversal() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  PERFORM private.lock_membership(NEW.membership_id);
  IF NEW.amount_paise > (SELECT a.amount_paise FROM app.payment_allocations a WHERE a.id = NEW.allocation_id)
     - COALESCE((SELECT sum(amount_paise) FROM app.allocation_reversals
                 WHERE allocation_id = NEW.allocation_id), 0) THEN
    RAISE EXCEPTION 'reversal exceeds the remaining allocation' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_allocation_reversal BEFORE INSERT ON app.allocation_reversals
  FOR EACH ROW EXECUTE FUNCTION private.guard_allocation_reversal();

CREATE FUNCTION private.guard_refund() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'refunds cannot be deleted' USING ERRCODE = 'restrict_violation';
  END IF;
  PERFORM private.lock_membership(NEW.membership_id);
  IF TG_OP = 'INSERT' THEN
    IF NEW.amount_paise > private.payment_credit(NEW.payment_id) THEN
      RAISE EXCEPTION 'refund exceeds unallocated credit' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;
  -- Only pending -> succeeded/failed, plus filling a missing provider reference.
  IF ROW(NEW.id, NEW.mess_id, NEW.membership_id, NEW.payment_id, NEW.amount_paise,
         NEW.created_by_user_id, NEW.created_at)
     IS DISTINCT FROM ROW(OLD.id, OLD.mess_id, OLD.membership_id, OLD.payment_id, OLD.amount_paise,
         OLD.created_by_user_id, OLD.created_at)
     OR (OLD.status <> 'pending' AND NEW.status <> OLD.status)
     OR (OLD.provider IS NOT NULL AND NEW.provider IS DISTINCT FROM OLD.provider)
     OR (OLD.provider_refund_id IS NOT NULL
         AND NEW.provider_refund_id IS DISTINCT FROM OLD.provider_refund_id) THEN
    RAISE EXCEPTION 'refund change not allowed' USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_refund BEFORE INSERT OR UPDATE OR DELETE ON app.payment_refunds
  FOR EACH ROW EXECUTE FUNCTION private.guard_refund();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON app.payment_refunds
  FOR EACH STATEMENT EXECUTE FUNCTION private.forbid_change();

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon, authenticated;

COMMIT;
