-- 027: M4 money reads: a member's balance, the owner's dues list, the ledger statement and the
-- payment history. Read only. app_backend gets EXECUTE on four functions and no table grant.
-- The user is app.user_id, never a parameter.
-- Who reads what: the active owner reads the whole mess, including members who are left or closed.
-- A customer with an ACTIVE membership reads their own only (as in 024). Also on an archived mess.
-- A pending membership has no money and is never listed.
-- Of a customer, only the display name leaves these functions, and only to the owner.
-- Errors: 28000 no user, P0002 not found (also wrong role, another mess and its member),
-- 22023 bad input (limit, filter, date range, or a cursor outside the caller's list).
--
-- balance = charges - payments not voided + succeeded refunds. Positive: the member owes money.
-- Negative: advance. It always equals unpaid charges - credit - pending refunds.
BEGIN;

CREATE INDEX ix_ledger_mess_newest ON app.ledger_entries (mess_id, created_at DESC, id DESC);
CREATE INDEX ix_payments_mess_newest ON app.payments (mess_id, created_at DESC, id DESC);

-- Access check of the three per-member reads. The result is the membership to read;
-- NULL = the whole mess (owner only).
CREATE FUNCTION private.money_scope(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid,
  OUT is_owner pg_catalog.bool, OUT membership_id pg_catalog.uuid)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  is_owner := EXISTS (SELECT 1 FROM app.mess_staff s
    WHERE s.mess_id = p_mess AND s.user_id = v_user AND s.role = 'owner' AND s.status = 'active');
  IF is_owner THEN
    IF p_membership IS NOT NULL AND NOT EXISTS (SELECT 1 FROM app.memberships m
          WHERE m.id = p_membership AND m.mess_id = p_mess AND m.status <> 'pending') THEN
      RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
    END IF;
    membership_id := p_membership;
  ELSE
    SELECT m.id INTO membership_id FROM app.memberships m
     WHERE m.mess_id = p_mess AND m.customer_user_id = v_user AND m.status = 'active';
    IF membership_id IS NULL OR p_membership <> membership_id THEN
      RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
    END IF;
  END IF;
END $$;

-- The figures of one membership. One SQL statement on purpose: all sums see the same snapshot.
CREATE FUNCTION private.member_money_json(p_mess pg_catalog.uuid, p_membership pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH entry AS (
    SELECT e.id, e.entry_type, e.amount_paise, e.corrects_ledger_entry_id, e.reverses_ledger_entry_id
      FROM app.ledger_entries e
     WHERE e.mess_id = p_mess AND e.membership_id = p_membership
  ), allocation AS (
    SELECT a.payment_id, a.ledger_entry_id,
           a.amount_paise - COALESCE((SELECT sum(r.amount_paise) FROM app.allocation_reversals r
                                       WHERE r.allocation_id = a.id), 0) AS net_paise
      FROM app.payment_allocations a
     WHERE a.mess_id = p_mess AND a.membership_id = p_membership
  ), unpaid AS (
    SELECT GREATEST(c.amount_paise
             + COALESCE((SELECT sum(n.amount_paise) FROM entry n
                          WHERE n.corrects_ledger_entry_id = c.id AND n.amount_paise < 0), 0)
             - COALESCE((SELECT sum(a.net_paise) FROM allocation a WHERE a.ledger_entry_id = c.id), 0),
             0) AS due_paise
      FROM entry c
     WHERE c.amount_paise > 0 AND c.entry_type <> 'charge_reversal'
       AND NOT EXISTS (SELECT 1 FROM entry v WHERE v.reverses_ledger_entry_id = c.id)
  ), payment AS (
    SELECT p.amount_paise,
           COALESCE((SELECT sum(a.net_paise) FROM allocation a WHERE a.payment_id = p.id), 0) AS used_paise,
           COALESCE((SELECT sum(f.amount_paise) FROM app.payment_refunds f
                      WHERE f.payment_id = p.id AND f.status = 'succeeded'), 0) AS refunded_paise,
           COALESCE((SELECT sum(f.amount_paise) FROM app.payment_refunds f
                      WHERE f.payment_id = p.id AND f.status = 'pending'), 0) AS pending_paise
      FROM app.payments p
     WHERE p.mess_id = p_mess AND p.membership_id = p_membership
       AND NOT EXISTS (SELECT 1 FROM app.payment_voids v WHERE v.payment_id = p.id)
  ), total AS (
    SELECT
      (SELECT COALESCE(sum(amount_paise), 0) FROM entry)::pg_catalog.int8 AS charges,
      (SELECT COALESCE(sum(amount_paise), 0) FROM payment)::pg_catalog.int8 AS payments,
      (SELECT COALESCE(sum(refunded_paise), 0) FROM payment)::pg_catalog.int8 AS refunded,
      (SELECT COALESCE(sum(pending_paise), 0) FROM payment)::pg_catalog.int8 AS pending,
      (SELECT COALESCE(sum(due_paise), 0) FROM unpaid)::pg_catalog.int8 AS due,
      (SELECT COALESCE(sum(amount_paise - used_paise - refunded_paise - pending_paise), 0)
         FROM payment)::pg_catalog.int8 AS credit
  )
  SELECT pg_catalog.jsonb_build_object(
    'membershipId', p_membership, 'balancePaise', t.charges - t.payments + t.refunded,
    'chargesPaise', t.charges, 'paymentsPaise', t.payments, 'refundedPaise', t.refunded,
    'pendingRefundPaise', t.pending, 'unpaidChargesPaise', t.due, 'creditPaise', t.credit)
  FROM total t
$$;

-- Owner: any member of the mess, p_membership required. Customer: their own, NULL allowed.
CREATE FUNCTION app.get_member_balance(p_mess pg_catalog.uuid, p_membership pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_scope record;
BEGIN
  SELECT * INTO v_scope FROM private.money_scope(p_mess, p_membership);
  IF v_scope.membership_id IS NULL THEN
    RAISE EXCEPTION 'a membership is required' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN (SELECT private.member_money_json(p_mess, m.id)
                 || pg_catalog.jsonb_build_object('status', m.status)
            FROM app.memberships m WHERE m.id = v_scope.membership_id AND m.mess_id = p_mess);
END $$;

-- Active owner only. p_status: active, left, closed or NULL (all three). p_balance: due (owes money),
-- advance (paid ahead) or NULL (everyone, also zero). Newest membership first, so that pages stay
-- stable while balances change. p_before is the membershipId of the last row of the previous page.
CREATE FUNCTION app.list_mess_dues(
  p_mess pg_catalog.uuid, p_status pg_catalog.text, p_balance pg_catalog.text,
  p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_before pg_catalog.timestamptz;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM app.mess_staff
                  WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active') THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_status NOT IN ('active', 'left', 'closed') OR p_balance NOT IN ('due', 'advance') THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT created_at INTO v_before FROM app.memberships
     WHERE id = p_before AND mess_id = p_mess AND status <> 'pending';
    IF v_before IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             x.money || pg_catalog.jsonb_build_object('displayName', x.display_name, 'status', x.status)
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT m.id, m.status, m.created_at, u.display_name, t.money
              FROM app.memberships m
              JOIN app.user_profiles u ON u.user_id = m.customer_user_id
             CROSS JOIN LATERAL (SELECT private.member_money_json(p_mess, m.id) AS money) t
             WHERE m.mess_id = p_mess AND m.status <> 'pending'
               AND (p_status IS NULL OR m.status = p_status)
               AND (p_before IS NULL OR (m.created_at, m.id) < (v_before, p_before))
               AND (p_balance IS NULL
                    OR (p_balance = 'due' AND (t.money->>'balancePaise')::pg_catalog.int8 > 0)
                    OR (p_balance = 'advance' AND (t.money->>'balancePaise')::pg_catalog.int8 < 0))
             ORDER BY m.created_at DESC, m.id DESC
             LIMIT p_limit) x);
END $$;

-- Every ledger entry, reversals included, newest posting first. p_from and p_to filter the IST date
-- on which the entry was posted. p_before is the ledgerEntryId of the last row of the previous page.
-- The amounts of all entries of a member add up to chargesPaise. A reversed entry keeps its amount.
-- note is the extra charge's note only: a reversal reason never leaves this function.
CREATE FUNCTION app.list_ledger(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid, p_from pg_catalog.date,
  p_to pg_catalog.date, p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_scope record;
  v_before pg_catalog.timestamptz;
BEGIN
  SELECT * INTO v_scope FROM private.money_scope(p_mess, p_membership);
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_from > p_to
     OR NOT pg_catalog.isfinite(p_from) OR NOT pg_catalog.isfinite(p_to) THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT created_at INTO v_before FROM app.ledger_entries
     WHERE id = p_before AND mess_id = p_mess
       AND (v_scope.membership_id IS NULL OR membership_id = v_scope.membership_id);
    IF v_before IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             pg_catalog.jsonb_build_object(
               'ledgerEntryId', e.id, 'membershipId', e.membership_id, 'entryType', e.entry_type,
               'amountPaise', e.amount_paise,
               'postedDate', pg_catalog.to_char(e.created_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
               'serviceDate', pg_catalog.to_char(e.ist_service_date, 'YYYY-MM-DD'),
               'billingPeriod', pg_catalog.to_char(e.billing_period, 'YYYY-MM-DD'),
               'mealSlot', s.code, 'extraName', x.name, 'quantity', e.quantity,
               'unitPricePaise', e.unit_price_paise,
               'note', CASE WHEN e.entry_type = 'extra_charge' THEN e.reason END,
               'createdAt', e.created_at,
               'reversedAt', r.created_at, 'reversalLedgerEntryId', r.id,
               'reversesLedgerEntryId', e.reverses_ledger_entry_id,
               'correctsLedgerEntryId', e.corrects_ledger_entry_id)
             || CASE WHEN v_scope.is_owner
                     THEN pg_catalog.jsonb_build_object('displayName', u.display_name)
                     ELSE '{}'::pg_catalog.jsonb END
             ORDER BY e.created_at DESC, e.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT l.* FROM app.ledger_entries l
             WHERE l.mess_id = p_mess
               AND (v_scope.membership_id IS NULL OR l.membership_id = v_scope.membership_id)
               AND (p_from IS NULL OR (l.created_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date >= p_from)
               AND (p_to IS NULL OR (l.created_at AT TIME ZONE 'Asia/Kolkata')::pg_catalog.date <= p_to)
               AND (p_before IS NULL OR (l.created_at, l.id) < (v_before, p_before))
             ORDER BY l.created_at DESC, l.id DESC
             LIMIT p_limit) e
      JOIN app.memberships m ON m.id = e.membership_id AND m.mess_id = e.mess_id
      JOIN app.user_profiles u ON u.user_id = m.customer_user_id
      LEFT JOIN app.meal_slots s ON s.id = e.meal_slot_id
      LEFT JOIN app.extras x ON x.id = e.extra_id AND x.mess_id = e.mess_id
      LEFT JOIN app.ledger_entries r
        ON r.reverses_ledger_entry_id = e.id AND r.mess_id = e.mess_id);
END $$;

-- Every payment, voided ones included, newest recorded first. The void reason never leaves this
-- function. p_before is the paymentId of the last row of the previous page.
CREATE FUNCTION app.list_payments(
  p_mess pg_catalog.uuid, p_membership pg_catalog.uuid,
  p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_scope record;
  v_before pg_catalog.timestamptz;
BEGIN
  SELECT * INTO v_scope FROM private.money_scope(p_mess, p_membership);
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT created_at INTO v_before FROM app.payments
     WHERE id = p_before AND mess_id = p_mess
       AND (v_scope.membership_id IS NULL OR membership_id = v_scope.membership_id);
    IF v_before IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             private.payment_json(x.pay)
             || pg_catalog.jsonb_build_object('source', (x.pay).source)
             || CASE WHEN v_scope.is_owner
                     THEN pg_catalog.jsonb_build_object('displayName', x.display_name)
                     ELSE '{}'::pg_catalog.jsonb END
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT p AS pay, p.created_at, p.id, u.display_name
              FROM app.payments p
              JOIN app.memberships m ON m.id = p.membership_id AND m.mess_id = p.mess_id
              JOIN app.user_profiles u ON u.user_id = m.customer_user_id
             WHERE p.mess_id = p_mess
               AND (v_scope.membership_id IS NULL OR p.membership_id = v_scope.membership_id)
               AND (p_before IS NULL OR (p.created_at, p.id) < (v_before, p_before))
             ORDER BY p.created_at DESC, p.id DESC
             LIMIT p_limit) x);
END $$;

REVOKE ALL ON FUNCTION
  private.money_scope(pg_catalog.uuid, pg_catalog.uuid),
  private.member_money_json(pg_catalog.uuid, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.get_member_balance(pg_catalog.uuid, pg_catalog.uuid),
  app.list_mess_dues(pg_catalog.uuid, pg_catalog.text, pg_catalog.text, pg_catalog.int4, pg_catalog.uuid),
  app.list_ledger(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.date,
                  pg_catalog.int4, pg_catalog.uuid),
  app.list_payments(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int4, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.get_member_balance(pg_catalog.uuid, pg_catalog.uuid),
  app.list_mess_dues(pg_catalog.uuid, pg_catalog.text, pg_catalog.text, pg_catalog.int4, pg_catalog.uuid),
  app.list_ledger(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.date, pg_catalog.date,
                  pg_catalog.int4, pg_catalog.uuid),
  app.list_payments(pg_catalog.uuid, pg_catalog.uuid, pg_catalog.int4, pg_catalog.uuid)
  TO app_backend;

COMMIT;
