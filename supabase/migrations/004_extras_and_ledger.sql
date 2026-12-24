-- 004: extras and the immutable ledger
BEGIN;

-- No price column yet: "with tiffin vs standalone" pricing is an open question (needed before M3).
CREATE TABLE app.extras (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id    uuid NOT NULL REFERENCES app.messes (id),
  name       text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 80),
  is_active  boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id)
);
CREATE UNIQUE INDEX uq_extras_name ON app.extras (mess_id, lower(btrim(name))) WHERE is_active;

-- SPEC does not define this table further: kept as a plain membership-to-extra link.
CREATE TABLE app.membership_extras (
  mess_id       uuid NOT NULL,
  membership_id uuid NOT NULL,
  extra_id      uuid NOT NULL,
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (membership_id, extra_id),
  FOREIGN KEY (membership_id, mess_id) REFERENCES app.memberships (id, mess_id),
  FOREIGN KEY (extra_id, mess_id) REFERENCES app.extras (id, mess_id)
);
CREATE INDEX ix_membership_extras_mess ON app.membership_extras (mess_id);

-- amount_paise is signed: charges > 0, charge_reversal < 0, correction either way.
-- Charges = SUM(amount_paise). Rows are never updated or deleted (008).
-- replaces_ledger_entry_id: a new frozen charge that replaces an already reversed one.
CREATE TABLE app.ledger_entries (
  id                        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id                   uuid NOT NULL,
  membership_id             uuid NOT NULL,
  entry_type                text NOT NULL CHECK (entry_type IN
    ('monthly_charge','tiffin_charge','additional_tiffin_charge',
     'tiffin_charge_correction','extra_charge','charge_reversal')),
  amount_paise              bigint NOT NULL CHECK (amount_paise <> 0),
  plan_subscription_id      uuid,
  plan_revision_id          uuid,
  billing_period            date,
  ist_service_date          date,
  meal_slot_id              smallint REFERENCES app.meal_slots (id),
  extra_id                  uuid,
  quantity                  integer CHECK (quantity > 0),
  unit_price_paise          bigint CHECK (unit_price_paise > 0),
  corrects_ledger_entry_id  uuid,
  reverses_ledger_entry_id  uuid,
  replaces_ledger_entry_id  uuid,
  reason                    text,
  created_by_user_id        uuid REFERENCES app.user_profiles (user_id),  -- NULL = system job
  created_at                timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id, membership_id),
  FOREIGN KEY (membership_id, mess_id) REFERENCES app.memberships (id, mess_id),
  FOREIGN KEY (plan_subscription_id, membership_id, mess_id)
    REFERENCES app.plan_subscriptions (id, membership_id, mess_id),
  FOREIGN KEY (plan_revision_id, mess_id) REFERENCES app.plan_revisions (id, mess_id),
  FOREIGN KEY (extra_id, mess_id) REFERENCES app.extras (id, mess_id),
  FOREIGN KEY (corrects_ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id),
  FOREIGN KEY (reverses_ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id),
  FOREIGN KEY (replaces_ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id),
  CHECK ((entry_type = 'tiffin_charge_correction') = (corrects_ledger_entry_id IS NOT NULL)),
  CHECK ((entry_type = 'charge_reversal') = (reverses_ledger_entry_id IS NOT NULL)),
  CHECK (replaces_ledger_entry_id IS NULL OR entry_type IN ('monthly_charge','tiffin_charge')),
  CHECK (CASE entry_type
    WHEN 'charge_reversal' THEN amount_paise < 0
    WHEN 'tiffin_charge_correction' THEN true
    ELSE amount_paise > 0 END),
  CHECK (CASE entry_type
    WHEN 'monthly_charge' THEN
      num_nulls(plan_subscription_id, plan_revision_id, billing_period) = 0
      AND EXTRACT(day FROM billing_period) = 1
      AND num_nonnulls(ist_service_date, meal_slot_id, extra_id, quantity, unit_price_paise) = 0
    WHEN 'tiffin_charge' THEN
      num_nulls(plan_subscription_id, plan_revision_id, ist_service_date, meal_slot_id,
                unit_price_paise) = 0
      AND num_nonnulls(billing_period, extra_id) = 0
    WHEN 'additional_tiffin_charge' THEN
      num_nulls(plan_subscription_id, plan_revision_id, ist_service_date, meal_slot_id,
                unit_price_paise) = 0
      AND num_nonnulls(billing_period, extra_id) = 0
    WHEN 'extra_charge' THEN
      num_nulls(extra_id, quantity, unit_price_paise, ist_service_date) = 0
      AND num_nonnulls(plan_subscription_id, plan_revision_id, billing_period, meal_slot_id) = 0
    ELSE
      num_nonnulls(plan_subscription_id, plan_revision_id, billing_period, ist_service_date,
                   meal_slot_id, extra_id, quantity, unit_price_paise) = 0
    END),
  CHECK (entry_type <> 'extra_charge' OR amount_paise = quantity::bigint * unit_price_paise),
  CHECK (entry_type NOT IN ('tiffin_charge','additional_tiffin_charge')
         OR amount_paise = COALESCE(quantity, 1)::bigint * unit_price_paise)
);
-- Only originals are unique per period/slot; a replacement is allowed after a reversal (008).
CREATE UNIQUE INDEX uq_monthly_charge ON app.ledger_entries (plan_subscription_id, billing_period)
  WHERE entry_type = 'monthly_charge' AND replaces_ledger_entry_id IS NULL;
CREATE UNIQUE INDEX uq_base_tiffin_charge
  ON app.ledger_entries (plan_subscription_id, ist_service_date, meal_slot_id)
  WHERE entry_type = 'tiffin_charge' AND replaces_ledger_entry_id IS NULL;
CREATE UNIQUE INDEX uq_ledger_replaces ON app.ledger_entries (replaces_ledger_entry_id)
  WHERE replaces_ledger_entry_id IS NOT NULL;
CREATE UNIQUE INDEX uq_ledger_reverses ON app.ledger_entries (reverses_ledger_entry_id)
  WHERE reverses_ledger_entry_id IS NOT NULL;
CREATE INDEX ix_ledger_fifo ON app.ledger_entries (mess_id, membership_id, created_at, id);
CREATE INDEX ix_ledger_corrects ON app.ledger_entries (corrects_ledger_entry_id)
  WHERE corrects_ledger_entry_id IS NOT NULL;

-- 1-to-1 frozen calculation for every monthly_charge.
-- daily_prorata: normal and mid-month join charges. owner_final: manual fee on mid-month leave.
CREATE TABLE app.charge_details (
  ledger_entry_id     uuid PRIMARY KEY,
  mess_id             uuid NOT NULL,
  membership_id       uuid NOT NULL,
  calculation_method  text NOT NULL CHECK (calculation_method IN ('daily_prorata','owner_final')),
  monthly_fee_paise   bigint NOT NULL CHECK (monthly_fee_paise > 0),
  days_billed         integer,
  total_days_in_month integer,
  rounding_method     text,
  final_fee_paise     bigint,
  timezone            text NOT NULL DEFAULT 'Asia/Kolkata' CHECK (timezone = 'Asia/Kolkata'),
  created_at          timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (ledger_entry_id, mess_id, membership_id)
    REFERENCES app.ledger_entries (id, mess_id, membership_id),
  CHECK (
    (calculation_method = 'daily_prorata'
      AND num_nulls(days_billed, total_days_in_month, rounding_method) = 0
      AND rounding_method = 'half_up'
      AND total_days_in_month BETWEEN 28 AND 31
      AND days_billed BETWEEN 1 AND total_days_in_month
      AND final_fee_paise IS NULL)
    OR
    (calculation_method = 'owner_final'
      AND final_fee_paise IS NOT NULL AND final_fee_paise > 0
      AND num_nonnulls(days_billed, total_days_in_month, rounding_method) = 0)
  )
);

COMMIT;
