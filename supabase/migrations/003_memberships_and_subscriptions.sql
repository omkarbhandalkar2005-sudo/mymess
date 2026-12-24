-- 003: memberships, join requests, subscriptions
BEGIN;

-- Which events move a membership to 'closed' is not specified yet.
CREATE TABLE app.memberships (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id          uuid NOT NULL REFERENCES app.messes (id),
  customer_user_id uuid NOT NULL REFERENCES app.user_profiles (user_id),
  status           text NOT NULL DEFAULT 'pending'
                   CHECK (status IN ('pending','active','left','closed')),
  joined_at        timestamptz,
  left_at          timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id),
  UNIQUE (id, mess_id, customer_user_id),
  CHECK (status <> 'active' OR joined_at IS NOT NULL),
  CHECK (status <> 'left'   OR left_at   IS NOT NULL)
);
CREATE UNIQUE INDEX uq_memberships_open ON app.memberships (mess_id, customer_user_id)
  WHERE status IN ('pending','active');
CREATE INDEX ix_memberships_customer ON app.memberships (customer_user_id);
CREATE INDEX ix_memberships_mess ON app.memberships (mess_id, status);

-- Expiry windows are defaults; a scheduled job or approval code must still check them.
CREATE TABLE app.join_requests (
  id                         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id                    uuid NOT NULL REFERENCES app.messes (id),
  customer_user_id           uuid NOT NULL REFERENCES app.user_profiles (user_id),
  plan_id                    uuid NOT NULL,
  requested_plan_revision_id uuid NOT NULL,
  requested_price_paise      bigint NOT NULL CHECK (requested_price_paise > 0),
  status                     text NOT NULL DEFAULT 'pending'
                             CHECK (status IN ('pending','approved','rejected','cancelled','expired')),
  cancel_reason              text,
  expires_at                 timestamptz NOT NULL DEFAULT (now() + interval '7 days'),
  offered_plan_revision_id   uuid,
  offered_price_paise        bigint CHECK (offered_price_paise > 0),
  offered_at                 timestamptz,
  offer_expires_at           timestamptz,
  offer_requires_acceptance  boolean NOT NULL DEFAULT false,
  accepted_price_paise       bigint CHECK (accepted_price_paise > 0),
  accepted_at                timestamptz,
  membership_id              uuid,
  decided_at                 timestamptz,
  created_at                 timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (plan_id, mess_id) REFERENCES app.plans (id, mess_id),
  FOREIGN KEY (requested_plan_revision_id, plan_id, mess_id)
    REFERENCES app.plan_revisions (id, plan_id, mess_id),
  FOREIGN KEY (offered_plan_revision_id, plan_id, mess_id)
    REFERENCES app.plan_revisions (id, plan_id, mess_id),
  FOREIGN KEY (membership_id, mess_id, customer_user_id)
    REFERENCES app.memberships (id, mess_id, customer_user_id),
  CHECK ((offered_at IS NULL AND offered_price_paise IS NULL AND offered_plan_revision_id IS NULL
          AND offer_expires_at IS NULL AND NOT offer_requires_acceptance)
      OR (offered_at IS NOT NULL AND offered_price_paise IS NOT NULL
          AND offered_plan_revision_id IS NOT NULL)),
  CHECK (NOT offer_requires_acceptance OR offer_expires_at IS NOT NULL),
  CHECK (offer_expires_at IS NULL OR offer_expires_at <= offered_at + interval '48 hours'),
  CHECK ((accepted_at IS NULL) = (accepted_price_paise IS NULL)),
  CHECK (status <> 'approved' OR
         (membership_id IS NOT NULL AND accepted_price_paise IS NOT NULL))
);
-- One plan per request: at most one pending request per customer and plan.
CREATE UNIQUE INDEX uq_join_requests_pending ON app.join_requests (mess_id, customer_user_id, plan_id)
  WHERE status = 'pending';
CREATE INDEX ix_join_requests_mess ON app.join_requests (mess_id, status);
CREATE INDEX ix_join_requests_customer ON app.join_requests (customer_user_id);

CREATE TABLE app.plan_subscriptions (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id          uuid NOT NULL,
  membership_id    uuid NOT NULL,
  plan_id          uuid NOT NULL,
  plan_revision_id uuid NOT NULL,
  status           text NOT NULL DEFAULT 'active' CHECK (status IN ('active','ended','cancelled')),
  started_at       timestamptz NOT NULL DEFAULT now(),
  ended_at         timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (membership_id, mess_id) REFERENCES app.memberships (id, mess_id),
  FOREIGN KEY (plan_id, mess_id) REFERENCES app.plans (id, mess_id),
  FOREIGN KEY (plan_revision_id, plan_id, mess_id)
    REFERENCES app.plan_revisions (id, plan_id, mess_id),
  UNIQUE (id, membership_id, mess_id),
  UNIQUE (id, membership_id, mess_id, plan_id),
  UNIQUE (id, membership_id, mess_id, plan_revision_id),
  CHECK ((status = 'active') = (ended_at IS NULL))
);
CREATE INDEX ix_plan_subscriptions_membership ON app.plan_subscriptions (mess_id, membership_id, status);

-- Append-only. Override duration is undecided, so there is deliberately no end date.
CREATE TABLE app.plan_subscription_price_versions (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id              uuid NOT NULL,
  membership_id        uuid NOT NULL,
  plan_subscription_id uuid NOT NULL,
  plan_id              uuid NOT NULL,
  plan_revision_id     uuid NOT NULL,
  price_paise          bigint NOT NULL CHECK (price_paise > 0),
  effective_from       date NOT NULL,
  created_by_user_id   uuid NOT NULL REFERENCES app.user_profiles (user_id),
  created_at           timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (plan_subscription_id, membership_id, mess_id, plan_id)
    REFERENCES app.plan_subscriptions (id, membership_id, mess_id, plan_id),
  FOREIGN KEY (plan_revision_id, plan_id, mess_id)
    REFERENCES app.plan_revisions (id, plan_id, mess_id)
);
CREATE INDEX ix_price_versions_sub
  ON app.plan_subscription_price_versions (plan_subscription_id, effective_from DESC, created_at DESC);

CREATE TABLE app.plan_subscription_slots (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id              uuid NOT NULL,
  membership_id        uuid NOT NULL,
  plan_subscription_id uuid NOT NULL,
  plan_revision_id     uuid NOT NULL,
  meal_slot_id         smallint NOT NULL,
  is_active            boolean NOT NULL DEFAULT true,
  released_at          timestamptz,
  FOREIGN KEY (plan_subscription_id, membership_id, mess_id, plan_revision_id)
    REFERENCES app.plan_subscriptions (id, membership_id, mess_id, plan_revision_id),
  FOREIGN KEY (plan_revision_id, mess_id, meal_slot_id)
    REFERENCES app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id),
  CHECK (is_active = (released_at IS NULL))
);
CREATE UNIQUE INDEX uq_active_membership_slot
  ON app.plan_subscription_slots (membership_id, meal_slot_id) WHERE is_active;
CREATE INDEX ix_subscription_slots_sub ON app.plan_subscription_slots (plan_subscription_id);

COMMIT;
