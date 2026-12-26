-- 018: a signed-in user looks up a published mess by its code, to get a plan revision id for
-- app.request_join. app_backend gets EXECUTE on one read function and no new table grant.
-- Only active plans are listed, each with its highest published revision. No owner or staff
-- data leaves the function.
-- Errors: 28000 no known user, 22023 bad input, P0002 not found (the same answer for an unknown
-- code, a draft mess and an archived mess).
BEGIN;

-- One query after the checks: STABLE reads the caller's snapshot, so the mess and its plans
-- are consistent. No lock: request_join checks everything again.
CREATE FUNCTION app.lookup_mess(p_code pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_code pg_catalog.text := pg_catalog.upper(pg_catalog.btrim(p_code));
  v_response pg_catalog.jsonb;
BEGIN
  IF v_user IS NULL OR NOT EXISTS (SELECT 1 FROM app.user_profiles WHERE user_id = v_user) THEN
    RAISE EXCEPTION 'no known user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF v_code IS NULL OR pg_catalog.char_length(v_code) NOT BETWEEN 1 AND 40 THEN
    RAISE EXCEPTION 'invalid mess code' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', m.id, 'code', m.code, 'name', m.name,
    'plans', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', p.id, 'name', p.name, 'planRevisionId', r.id, 'planType', r.plan_type,
               'pricePaise', COALESCE(r.monthly_fee_paise, r.per_tiffin_fee_paise),
               'mealSlots', ARRAY(SELECT s.code FROM app.plan_meal_slots ps
                                    JOIN app.meal_slots s ON s.id = ps.meal_slot_id
                                   WHERE ps.plan_revision_id = r.id AND ps.mess_id = r.mess_id
                                   ORDER BY s.sort_order))
             ORDER BY p.created_at, p.id)
        FROM app.plans p
       CROSS JOIN LATERAL (SELECT pr.* FROM app.plan_revisions pr
                            WHERE pr.plan_id = p.id AND pr.mess_id = p.mess_id
                              AND pr.published_at IS NOT NULL
                            ORDER BY pr.revision_no DESC LIMIT 1) r
       WHERE p.mess_id = m.id AND p.is_active), '[]'::pg_catalog.jsonb))
    INTO v_response
    FROM app.messes m
   WHERE m.code = v_code AND m.status = 'published' AND m.archived_at IS NULL;

  IF v_response IS NULL THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;
  RETURN v_response;
END $$;

REVOKE ALL ON FUNCTION app.lookup_mess(pg_catalog.text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.lookup_mess(pg_catalog.text) TO app_backend;

COMMIT;
