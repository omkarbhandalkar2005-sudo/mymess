-- 001: schemas, identity and tenants
BEGIN;

CREATE SCHEMA app;
CREATE SCHEMA private;
REVOKE ALL ON SCHEMA app FROM PUBLIC;
REVOKE ALL ON SCHEMA private FROM PUBLIC;

CREATE TABLE app.user_profiles (
  user_id      uuid PRIMARY KEY REFERENCES auth.users (id) ON DELETE RESTRICT,
  display_name text CHECK (char_length(btrim(display_name)) BETWEEN 1 AND 100),
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.platform_admins (
  user_id    uuid PRIMARY KEY REFERENCES app.user_profiles (user_id),
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz
);

-- Mess code format is not specified yet, so only non-blank and uniqueness are enforced.
CREATE TABLE app.messes (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code         text NOT NULL UNIQUE CHECK (btrim(code) <> ''),
  name         text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
  status       text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','published','archived')),
  published_at timestamptz,
  archived_at  timestamptz,
  created_at   timestamptz NOT NULL DEFAULT now(),
  CHECK (status <> 'published' OR published_at IS NOT NULL),
  CHECK (status <> 'archived'  OR archived_at  IS NOT NULL)
);

CREATE TABLE app.mess_staff (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mess_id    uuid NOT NULL REFERENCES app.messes (id),
  user_id    uuid NOT NULL REFERENCES app.user_profiles (user_id),
  role       text NOT NULL DEFAULT 'owner' CHECK (role = 'owner'),
  status     text NOT NULL DEFAULT 'active' CHECK (status IN ('active','revoked')),
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz,
  CHECK ((status = 'revoked') = (revoked_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_mess_staff_one_active_owner ON app.mess_staff (mess_id)
  WHERE role = 'owner' AND status = 'active';
CREATE INDEX ix_mess_staff_user ON app.mess_staff (user_id, status);
CREATE INDEX ix_mess_staff_mess ON app.mess_staff (mess_id);

-- Active-mess limit. A missing row means the default of 5.
-- LOCK PROTOCOL (one READ COMMITTED transaction, also safe for a brand-new owner):
--   1. INSERT INTO app.owner_mess_limits (owner_user_id) VALUES ($1) ON CONFLICT DO NOTHING;
--   2. SELECT max_active_messes FROM app.owner_mess_limits WHERE owner_user_id = $1 FOR UPDATE;
--   3. Count the owner's non-archived messes, then insert messes and mess_staff.
-- The trigger in 008 runs the same protocol, so the limit holds even if code forgets.
CREATE TABLE app.owner_mess_limits (
  owner_user_id     uuid PRIMARY KEY REFERENCES app.user_profiles (user_id),
  max_active_messes integer NOT NULL DEFAULT 5 CHECK (max_active_messes >= 0),
  updated_at        timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION private.handle_new_auth_user() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO app.user_profiles (user_id) VALUES (NEW.id)
  ON CONFLICT (user_id) DO NOTHING;
  RETURN NEW;  -- no exception handler: a failure rolls back the signup
END $$;
REVOKE ALL ON FUNCTION private.handle_new_auth_user() FROM PUBLIC;

CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION private.handle_new_auth_user();

-- Backfill users that signed up before this migration.
INSERT INTO app.user_profiles (user_id) SELECT id FROM auth.users ON CONFLICT DO NOTHING;

COMMIT;
