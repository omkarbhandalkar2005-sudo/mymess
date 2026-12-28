-- 025: M4 money core: automatic FIFO allocation, and append-only payment voids.
-- app_backend gets no grant: nothing here is callable by it. Recording and voiding a payment come in 026.
--
-- Allocation: deferred triggers run private.allocate_credit at COMMIT of any transaction that adds
-- a charge or a payment, or frees credit (allocation reversal, failed refund). The oldest payment
-- with credit pays the oldest unpaid charge first, by (created_at, id), inside one membership.
-- Lock order: membership, then its payments (ascending id). A transaction that writes money for
-- several memberships must take them in ascending membership id (028 monthly billing).
--
-- Void: a row in payment_voids cancels a whole payment. Its allocations must be reversed first,
-- and it must have no pending or succeeded refund. A voided payment has no credit.
-- A left member and an archived mess are allowed: a wrong payment must stay correctable.
BEGIN;

CREATE TABLE app.payment_voids (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id            uuid NOT NULL,
  membership_id      uuid NOT NULL,
  payment_id         uuid NOT NULL UNIQUE,
  reason             text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 200),
  created_by_user_id uuid NOT NULL REFERENCES app.user_profiles (user_id),
  created_at         timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (payment_id, mess_id, membership_id)
    REFERENCES app.payments (id, mess_id, membership_id)
);
CREATE INDEX ix_payment_voids_membership ON app.payment_voids (mess_id, membership_id);

ALTER TABLE app.payment_voids ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.payment_voids FROM PUBLIC, anon, authenticated, app_backend;

CREATE TRIGGER immutable_rows BEFORE UPDATE OR DELETE ON app.payment_voids
  FOR EACH ROW EXECUTE FUNCTION private.forbid_change();
CREATE TRIGGER immutable_truncate BEFORE TRUNCATE ON app.payment_voids
  FOR EACH STATEMENT EXECUTE FUNCTION private.forbid_change();

-- Replaces 008: a voided payment has no credit, so guard_allocation and guard_refund refuse it.
CREATE OR REPLACE FUNCTION private.payment_credit(p uuid) RETURNS numeric
LANGUAGE sql SET search_path = '' AS $$
  SELECT CASE WHEN EXISTS (SELECT 1 FROM app.payment_voids o WHERE o.payment_id = p) THEN 0 ELSE
    pay.amount_paise
    - COALESCE((SELECT sum(a.amount_paise) FROM app.payment_allocations a WHERE a.payment_id = p), 0)
    + COALESCE((SELECT sum(v.amount_paise) FROM app.allocation_reversals v
                JOIN app.payment_allocations a ON a.id = v.allocation_id WHERE a.payment_id = p), 0)
    - COALESCE((SELECT sum(f.amount_paise) FROM app.payment_refunds f
                WHERE f.payment_id = p AND f.status IN ('pending','succeeded')), 0)
  END
  FROM app.payments pay WHERE pay.id = p
$$;

CREATE FUNCTION private.guard_payment_void() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_amount pg_catalog.int8;
BEGIN
  PERFORM private.lock_membership(NEW.membership_id, NEW.mess_id);
  SELECT amount_paise INTO v_amount FROM app.payments
   WHERE id = NEW.payment_id AND mess_id = NEW.mess_id AND membership_id = NEW.membership_id
   FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'payment not found for this membership' USING ERRCODE = 'foreign_key_violation';
  END IF;
  IF EXISTS (SELECT 1 FROM app.payment_voids WHERE payment_id = NEW.payment_id) THEN
    RAISE EXCEPTION 'payment is already voided' USING ERRCODE = 'unique_violation';
  END IF;
  -- Full credit means no net allocation and no live refund.
  IF private.payment_credit(NEW.payment_id) <> v_amount THEN
    RAISE EXCEPTION 'reverse the allocations of this payment first; a refunded payment cannot be voided'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER guard_payment_void BEFORE INSERT ON app.payment_voids
  FOR EACH ROW EXECUTE FUNCTION private.guard_payment_void();

-- Safe to call any number of times: it only moves free credit to unpaid charges.
CREATE FUNCTION private.allocate_credit(p_mess pg_catalog.uuid, p_membership pg_catalog.uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_pay record;
  v_charge record;
  v_credit pg_catalog.int8;
  v_take pg_catalog.int8;
BEGIN
  PERFORM private.lock_membership(p_membership, p_mess);
  PERFORM 1 FROM app.payments
   WHERE mess_id = p_mess AND membership_id = p_membership ORDER BY id FOR NO KEY UPDATE;

  FOR v_pay IN
    SELECT id FROM app.payments
     WHERE mess_id = p_mess AND membership_id = p_membership ORDER BY created_at, id
  LOOP
    v_credit := private.payment_credit(v_pay.id);
    CONTINUE WHEN v_credit <= 0;
    FOR v_charge IN
      SELECT e.id, private.charge_net(e.id) - private.net_allocated_to_charge(e.id) AS due
        FROM app.ledger_entries e
       WHERE e.mess_id = p_mess AND e.membership_id = p_membership
         AND e.amount_paise > 0 AND e.entry_type <> 'charge_reversal'
         AND NOT private.is_reversed(e.id)
       ORDER BY e.created_at, e.id
    LOOP
      CONTINUE WHEN v_charge.due <= 0;
      v_take := LEAST(v_credit, v_charge.due);
      INSERT INTO app.payment_allocations (mess_id, membership_id, payment_id, ledger_entry_id, amount_paise)
      VALUES (p_mess, p_membership, v_pay.id, v_charge.id, v_take);
      v_credit := v_credit - v_take;
      EXIT WHEN v_credit = 0;
    END LOOP;
    -- Credit is left over, so no charge is unpaid.
    EXIT WHEN v_credit > 0;
  END LOOP;
END $$;

CREATE FUNCTION private.allocate_after_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM private.allocate_credit(NEW.mess_id, NEW.membership_id);
  RETURN NULL;
END $$;

-- Deferred: a reversal first frees the money and only then marks the charge reversed.
CREATE CONSTRAINT TRIGGER allocate_on_charge AFTER INSERT ON app.ledger_entries
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.amount_paise > 0)
  EXECUTE FUNCTION private.allocate_after_change();
CREATE CONSTRAINT TRIGGER allocate_on_payment AFTER INSERT ON app.payments
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.allocate_after_change();
CREATE CONSTRAINT TRIGGER allocate_on_freed_credit AFTER INSERT ON app.allocation_reversals
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION private.allocate_after_change();
CREATE CONSTRAINT TRIGGER allocate_on_failed_refund AFTER UPDATE ON app.payment_refunds
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.status = 'failed' AND OLD.status = 'pending')
  EXECUTE FUNCTION private.allocate_after_change();

REVOKE ALL ON FUNCTION
  private.guard_payment_void(),
  private.allocate_credit(pg_catalog.uuid, pg_catalog.uuid),
  private.allocate_after_change()
  FROM PUBLIC, anon, authenticated, app_backend;

COMMIT;
