-- 006: audit and idempotency
BEGIN;

-- Append-only (008). metadata must be redacted by the caller:
-- never store OTPs, tokens, secrets, phone numbers or email addresses.
CREATE TABLE app.audit_events (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id       uuid REFERENCES app.messes (id),  -- NULL = platform event
  actor_user_id uuid REFERENCES app.user_profiles (user_id),
  action        text NOT NULL CHECK (btrim(action) <> ''),
  entity_type   text NOT NULL,
  entity_id     uuid,
  metadata      jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(metadata) = 'object'),
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ix_audit_mess ON app.audit_events (mess_id, created_at DESC);

CREATE TABLE app.idempotency_records (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scope_type      text NOT NULL CHECK (scope_type IN ('mess','actor','platform')),
  mess_id         uuid REFERENCES app.messes (id),
  actor_user_id   uuid REFERENCES app.user_profiles (user_id),
  scope_id        uuid NOT NULL GENERATED ALWAYS AS
    (COALESCE(mess_id, actor_user_id, '00000000-0000-0000-0000-000000000000'::uuid)) STORED,
  operation       text NOT NULL CHECK (btrim(operation) <> ''),
  idempotency_key text NOT NULL CHECK (char_length(idempotency_key) BETWEEN 8 AND 200),
  request_hash    text,
  response        jsonb,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (scope_type, scope_id, operation, idempotency_key),
  CHECK (CASE scope_type
    WHEN 'mess'  THEN mess_id IS NOT NULL AND actor_user_id IS NULL
    WHEN 'actor' THEN actor_user_id IS NOT NULL AND mess_id IS NULL
    ELSE mess_id IS NULL AND actor_user_id IS NULL END)
);

COMMIT;
