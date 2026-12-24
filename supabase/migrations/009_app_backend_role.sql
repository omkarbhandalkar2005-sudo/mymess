-- 009: least-privilege backend role, M1 grants and RLS policies
-- NOLOGIN and no password here (public repo). LOGIN and the password are set by hand later.
-- Request context: set_config('app.user_id', <verified JWT sub>, true) inside each transaction.
-- An unset or empty context becomes NULL and matches no rows.
BEGIN;

CREATE ROLE app_backend
  NOLOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE NOINHERIT;

GRANT USAGE ON SCHEMA app TO app_backend;
GRANT SELECT ON app.user_profiles, app.platform_admins, app.mess_staff,
                app.memberships, app.messes TO app_backend;
GRANT UPDATE (display_name) ON app.user_profiles TO app_backend;

CREATE POLICY backend_select_own ON app.user_profiles FOR SELECT TO app_backend
  USING (user_id = NULLIF(current_setting('app.user_id', true), '')::uuid);

CREATE POLICY backend_update_own ON app.user_profiles FOR UPDATE TO app_backend
  USING (user_id = NULLIF(current_setting('app.user_id', true), '')::uuid)
  WITH CHECK (user_id = NULLIF(current_setting('app.user_id', true), '')::uuid);

CREATE POLICY backend_select_own ON app.platform_admins FOR SELECT TO app_backend
  USING (user_id = NULLIF(current_setting('app.user_id', true), '')::uuid);

CREATE POLICY backend_select_own ON app.mess_staff FOR SELECT TO app_backend
  USING (user_id = NULLIF(current_setting('app.user_id', true), '')::uuid);

CREATE POLICY backend_select_own ON app.memberships FOR SELECT TO app_backend
  USING (customer_user_id = NULLIF(current_setting('app.user_id', true), '')::uuid);

-- Active owner, or pending/active customer. Revoked owners and former members see nothing in M1.
CREATE POLICY backend_select_related ON app.messes FOR SELECT TO app_backend
  USING (
    EXISTS (SELECT 1 FROM app.mess_staff s
            WHERE s.mess_id = messes.id AND s.status = 'active'
              AND s.user_id = NULLIF(current_setting('app.user_id', true), '')::uuid)
    OR EXISTS (SELECT 1 FROM app.memberships m
               WHERE m.mess_id = messes.id AND m.status IN ('pending','active')
                 AND m.customer_user_id = NULLIF(current_setting('app.user_id', true), '')::uuid)
  );

COMMIT;
