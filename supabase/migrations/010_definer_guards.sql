-- 010: cross-table guards run as their owner (SECURITY DEFINER) so RLS cannot hide rows from them.
-- Definer functions bypass RLS, so every lookup is scoped to the tenant of the row being written.
-- Type names are pg_catalog-qualified: temporary objects are searched first for types
-- even when search_path is empty.
BEGIN;

-- These bodies from 008 need no change.
ALTER FUNCTION private.forbid_change() SECURITY DEFINER;
ALTER FUNCTION private.guard_mess_staff() SECURITY DEFINER;       -- the limit spans the owner's messes
ALTER FUNCTION private.guard_owner_not_customer() SECURITY DEFINER;

-- Replaces lock_membership(uuid): never lock a membership of another mess.
CREATE FUNCTION private.lock_membership(p_membership pg_catalog.uuid, p_mess pg_catalog.uuid)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  PERFORM 1 FROM app.memberships WHERE id = p_membership AND mess_id = p_mess FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'membership not found in this mess' USING ERRCODE = 'foreign_key_violation';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION private.guard_plan_revision() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF TG_OP <> 'INSERT' AND OLD.published_at IS NOT NULL THEN
    RAISE EXCEPTION 'published plan revision is immutable' USING ERRCODE = 'restrict_violation';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  IF NEW.published_at IS NOT NULL AND NOT EXISTS
     (SELECT 1 FROM app.plan_meal_slots WHERE plan_revision_id = NEW.id AND mess_id = NEW.mess_id) THEN
    RAISE EXCEPTION 'a plan revision needs at least one meal slot before publishing'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION private.guard_plan_meal_slot() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE r record;
BEGIN
  -- Row lock: a concurrent publish cannot slip past this check.
  -- OLD is NULL on INSERT and NEW is NULL on DELETE; a NULL side matches nothing.
  FOR r IN SELECT published_at FROM app.plan_revisions
            WHERE (id = OLD.plan_revision_id AND mess_id = OLD.mess_id)
               OR (id = NEW.plan_revision_id AND mess_id = NEW.mess_id)
            ORDER BY id FOR UPDATE LOOP
    IF r.published_at IS NOT NULL THEN
      RAISE EXCEPTION 'meal slots of a published revision are immutable'
        USING ERRCODE = 'restrict_violation';
    END IF;
  END LOOP;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION private.check_slot_release() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE sub pg_catalog.uuid;
BEGIN
  IF TG_TABLE_NAME = 'plan_subscriptions' THEN sub := NEW.id; ELSE sub := NEW.plan_subscription_id; END IF;
  IF EXISTS (SELECT 1 FROM app.plan_subscriptions s
             JOIN app.plan_subscription_slots x
               ON x.plan_subscription_id = s.id AND x.mess_id = s.mess_id
             WHERE s.id = sub AND s.mess_id = NEW.mess_id
               AND s.status <> 'active' AND x.is_active) THEN
    RAISE EXCEPTION 'ended subscription still holds active meal slots' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION private.guard_ledger_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE t app.ledger_entries; kind pg_catalog.text; target pg_catalog.uuid;
BEGIN
  PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);

  IF NEW.plan_subscription_id IS NOT NULL AND NEW.plan_revision_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM app.plan_subscriptions s
                     JOIN app.plan_revisions r ON r.plan_id = s.plan_id AND r.mess_id = s.mess_id
                     WHERE s.id = NEW.plan_subscription_id AND r.id = NEW.plan_revision_id
                       AND s.mess_id = NEW.mess_id AND s.membership_id = NEW.membership_id) THEN
    RAISE EXCEPTION 'plan revision does not belong to the subscription plan'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.entry_type IN ('monthly_charge','tiffin_charge') THEN
    SELECT plan_type INTO kind FROM app.plan_revisions
     WHERE id = NEW.plan_revision_id AND mess_id = NEW.mess_id;
    IF kind IS DISTINCT FROM (CASE NEW.entry_type WHEN 'monthly_charge'
                              THEN 'monthly_fixed' ELSE 'per_tiffin' END) THEN
      RAISE EXCEPTION '% does not match plan type %', NEW.entry_type, kind USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- Every referenced entry must belong to the same mess and membership.
  FOREACH target IN ARRAY ARRAY[NEW.reverses_ledger_entry_id, NEW.corrects_ledger_entry_id,
                                NEW.replaces_ledger_entry_id] LOOP
    IF target IS NOT NULL AND NOT EXISTS (SELECT 1 FROM app.ledger_entries
         WHERE id = target AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id) THEN
      RAISE EXCEPTION 'ledger entry not found for this membership' USING ERRCODE = 'foreign_key_violation';
    END IF;
  END LOOP;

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

CREATE OR REPLACE FUNCTION private.check_monthly_details() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE e app.ledger_entries; d app.charge_details; entry pg_catalog.uuid;
BEGIN
  IF TG_TABLE_NAME = 'ledger_entries' THEN entry := NEW.id; ELSE entry := NEW.ledger_entry_id; END IF;
  SELECT * INTO e FROM app.ledger_entries
   WHERE id = entry AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ledger entry not found for this membership' USING ERRCODE = 'foreign_key_violation';
  END IF;
  SELECT * INTO d FROM app.charge_details
   WHERE ledger_entry_id = entry AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id;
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

CREATE OR REPLACE FUNCTION private.guard_allocation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE e app.ledger_entries;
BEGIN
  PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);
  SELECT * INTO e FROM app.ledger_entries
   WHERE id = NEW.ledger_entry_id AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id;
  IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM app.payments
       WHERE id = NEW.payment_id AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id) THEN
    RAISE EXCEPTION 'charge or payment not found for this membership' USING ERRCODE = 'foreign_key_violation';
  END IF;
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

CREATE OR REPLACE FUNCTION private.guard_allocation_reversal() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE allocated pg_catalog.int8;
BEGIN
  PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);
  SELECT amount_paise INTO allocated FROM app.payment_allocations
   WHERE id = NEW.allocation_id AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'allocation not found for this membership' USING ERRCODE = 'foreign_key_violation';
  END IF;
  IF NEW.amount_paise > allocated
     - COALESCE((SELECT sum(amount_paise) FROM app.allocation_reversals
                 WHERE allocation_id = NEW.allocation_id), 0) THEN
    RAISE EXCEPTION 'reversal exceeds the remaining allocation' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION private.guard_refund() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'refunds cannot be deleted' USING ERRCODE = 'restrict_violation';
  END IF;
  IF TG_OP = 'INSERT' THEN
    PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);
    IF NOT EXISTS (SELECT 1 FROM app.payments
         WHERE id = NEW.payment_id AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id) THEN
      RAISE EXCEPTION 'payment not found for this membership' USING ERRCODE = 'foreign_key_violation';
    END IF;
    IF NEW.amount_paise > private.payment_credit(NEW.payment_id) THEN
      RAISE EXCEPTION 'refund exceeds unallocated credit' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;
  PERFORM private.lock_membership(OLD.membership_id, OLD.mess_id);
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

DROP FUNCTION private.lock_membership(pg_catalog.uuid);

-- Includes the invoker helpers: only the definer guards above call them.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon, authenticated, app_backend;

COMMIT;
