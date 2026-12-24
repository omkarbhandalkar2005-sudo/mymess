-- 002: plans, immutable revisions, meal slots
BEGIN;

CREATE TABLE app.plans (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id    uuid NOT NULL REFERENCES app.messes (id),
  name       text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
  is_active  boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, mess_id)
);
CREATE INDEX ix_plans_mess ON app.plans (mess_id);

-- published_at NULL = draft. The current public revision is the highest published revision_no.
CREATE TABLE app.plan_revisions (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  plan_id               uuid NOT NULL,
  mess_id               uuid NOT NULL,
  revision_no           integer NOT NULL CHECK (revision_no > 0),
  plan_type             text NOT NULL CHECK (plan_type IN ('monthly_fixed','per_tiffin')),
  monthly_fee_paise     bigint,
  per_tiffin_fee_paise  bigint,
  published_at          timestamptz,
  created_at            timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (plan_id, mess_id) REFERENCES app.plans (id, mess_id),
  UNIQUE (plan_id, revision_no),
  UNIQUE (id, mess_id),
  UNIQUE (id, plan_id, mess_id),
  CHECK (
    (plan_type = 'monthly_fixed' AND monthly_fee_paise IS NOT NULL AND monthly_fee_paise > 0
       AND per_tiffin_fee_paise IS NULL) OR
    (plan_type = 'per_tiffin' AND per_tiffin_fee_paise IS NOT NULL AND per_tiffin_fee_paise > 0
       AND monthly_fee_paise IS NULL)
  )
);

CREATE TABLE app.meal_slots (
  id         smallint PRIMARY KEY,
  code       text NOT NULL UNIQUE,
  sort_order smallint NOT NULL
);
INSERT INTO app.meal_slots (id, code, sort_order)
VALUES (1,'breakfast',1), (2,'lunch',2), (3,'dinner',3)
ON CONFLICT DO NOTHING;

CREATE TABLE app.plan_meal_slots (
  plan_revision_id uuid NOT NULL,
  mess_id          uuid NOT NULL,
  meal_slot_id     smallint NOT NULL REFERENCES app.meal_slots (id),
  PRIMARY KEY (plan_revision_id, meal_slot_id),
  UNIQUE (plan_revision_id, mess_id, meal_slot_id),
  FOREIGN KEY (plan_revision_id, mess_id) REFERENCES app.plan_revisions (id, mess_id)
);

COMMIT;
