-- 005: payments, allocations, refunds
-- LOCK ORDER in every money transaction:
--   memberships -> payments (ascending id) -> ledger_entries (ascending id) -> allocations/refunds
-- FIFO ORDER: oldest unpaid charge by (created_at, id) within (mess_id, membership_id).
-- CREDIT: payment amount - net allocations - refunds in 'pending' or 'succeeded'.
--         Pending refunds RESERVE credit; accounting statements show only 'succeeded'.
BEGIN;

-- A row means money was actually received. Gateway order tracking belongs to M5.
CREATE TABLE app.payments (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id             uuid NOT NULL,
  membership_id       uuid NOT NULL,
  amount_paise        bigint NOT NULL CHECK (amount_paise > 0),
  source              text NOT NULL CHECK (source IN ('manual','cashfree')),
  provider            text,
  provider_payment_id text,
  recorded_by_user_id uuid REFERENCES app.user_profiles (user_id),
  created_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id, membership_id),
  FOREIGN KEY (membership_id, mess_id) REFERENCES app.memberships (id, mess_id),
  CHECK (CASE source
    WHEN 'manual' THEN recorded_by_user_id IS NOT NULL
      AND provider IS NULL AND provider_payment_id IS NULL
    ELSE provider IS NOT NULL AND provider = 'cashfree' AND provider_payment_id IS NOT NULL END)
);
CREATE UNIQUE INDEX uq_payments_provider ON app.payments (provider, provider_payment_id)
  WHERE provider_payment_id IS NOT NULL;
CREATE INDEX ix_payments_membership ON app.payments (mess_id, membership_id, created_at, id);

CREATE TABLE app.payment_allocations (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id         uuid NOT NULL,
  membership_id   uuid NOT NULL,
  payment_id      uuid NOT NULL,
  ledger_entry_id uuid NOT NULL,
  amount_paise    bigint NOT NULL CHECK (amount_paise > 0),
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id, membership_id),
  FOREIGN KEY (payment_id, mess_id, membership_id)
    REFERENCES app.payments (id, mess_id, membership_id),
  FOREIGN KEY (ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id)
);
CREATE INDEX ix_allocations_payment ON app.payment_allocations (payment_id);
CREATE INDEX ix_allocations_ledger ON app.payment_allocations (ledger_entry_id);

CREATE TABLE app.allocation_reversals (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id            uuid NOT NULL,
  membership_id      uuid NOT NULL,
  allocation_id      uuid NOT NULL,
  amount_paise       bigint NOT NULL CHECK (amount_paise > 0),
  reason             text NOT NULL CHECK (btrim(reason) <> ''),
  created_by_user_id uuid REFERENCES app.user_profiles (user_id),
  created_at         timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (allocation_id, mess_id, membership_id)
    REFERENCES app.payment_allocations (id, mess_id, membership_id)
);
CREATE INDEX ix_allocation_reversals_alloc ON app.allocation_reversals (allocation_id);

CREATE TABLE app.payment_refunds (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id            uuid NOT NULL,
  membership_id      uuid NOT NULL,
  payment_id         uuid NOT NULL,
  amount_paise       bigint NOT NULL CHECK (amount_paise > 0),
  status             text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','succeeded','failed')),
  provider           text,
  provider_refund_id text,
  created_by_user_id uuid REFERENCES app.user_profiles (user_id),
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id, membership_id),
  FOREIGN KEY (payment_id, mess_id, membership_id)
    REFERENCES app.payments (id, mess_id, membership_id),
  CHECK (provider_refund_id IS NULL OR provider IS NOT NULL)
);
CREATE UNIQUE INDEX uq_refunds_provider ON app.payment_refunds (provider, provider_refund_id)
  WHERE provider_refund_id IS NOT NULL;
CREATE INDEX ix_refunds_payment ON app.payment_refunds (payment_id);

CREATE TABLE app.payment_refund_events (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id           uuid NOT NULL,
  membership_id     uuid NOT NULL,
  refund_id         uuid NOT NULL,
  provider          text,
  provider_event_id text,
  status            text NOT NULL CHECK (status IN ('pending','succeeded','failed')),
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (provider_event_id IS NULL OR provider IS NOT NULL),
  FOREIGN KEY (refund_id, mess_id, membership_id)
    REFERENCES app.payment_refunds (id, mess_id, membership_id)
);
CREATE UNIQUE INDEX uq_refund_events_provider ON app.payment_refund_events (provider, provider_event_id)
  WHERE provider_event_id IS NOT NULL;
CREATE INDEX ix_refund_events_refund ON app.payment_refund_events (refund_id);

COMMIT;
