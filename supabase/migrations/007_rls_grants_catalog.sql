-- 007: RLS, grants, public catalog
-- Deny by default: RLS on, no policies, no table grants. All app data goes through the backend.
-- The backend's database role is decided in M1. A role that owns the tables or has
-- BYPASSRLS skips RLS, so server-side authorization remains primary.
BEGIN;

DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'app' LOOP
    EXECUTE format('ALTER TABLE app.%I ENABLE ROW LEVEL SECURITY', t.tablename);
  END LOOP;
END $$;

REVOKE ALL ON SCHEMA app, private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA app FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon, authenticated;

-- Whitelisted discovery only. SECURITY DEFINER with empty search_path; no parameters.
-- A published plan with no rows here is simply not listed.
CREATE FUNCTION public.public_mess_catalog()
RETURNS TABLE (
  mess_id uuid, mess_code text, mess_name text,
  plan_id uuid, plan_name text, plan_revision_id uuid, plan_type text,
  monthly_fee_paise bigint, per_tiffin_fee_paise bigint, meal_slots text[]
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT m.id, m.code, m.name, p.id, p.name, r.id, r.plan_type,
         r.monthly_fee_paise, r.per_tiffin_fee_paise,
         ARRAY(SELECT s.code FROM app.plan_meal_slots ps
               JOIN app.meal_slots s ON s.id = ps.meal_slot_id
               WHERE ps.plan_revision_id = r.id ORDER BY s.sort_order)
  FROM app.messes m
  LEFT JOIN (app.plans p
    JOIN LATERAL (SELECT pr.* FROM app.plan_revisions pr
                  WHERE pr.plan_id = p.id AND pr.published_at IS NOT NULL
                  ORDER BY pr.revision_no DESC LIMIT 1) r ON true)
    ON p.mess_id = m.id AND p.is_active
  WHERE m.status = 'published' AND m.archived_at IS NULL
$$;
REVOKE ALL ON FUNCTION public.public_mess_catalog() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.public_mess_catalog() TO anon, authenticated;

COMMIT;
