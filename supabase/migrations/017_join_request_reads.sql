-- 017: read access to join requests. app_backend gets EXECUTE on two read functions and no
-- table grant: app.join_requests stays unreadable to it. The user is app.user_id, never a parameter.
-- A pending request past expires_at is reported (and filtered) as expired; nothing is written.
-- Newest first. p_before is the id of the last row of the previous page.
-- Errors: 28000 no known user, P0002 not found (also for another owner's mess),
-- 22023 bad input (also a cursor outside the caller's list).
BEGIN;

CREATE FUNCTION private.join_status(p_status pg_catalog.text, p_expires pg_catalog.timestamptz)
RETURNS pg_catalog.text
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT CASE WHEN p_status = 'pending' AND p_expires <= pg_catalog.now() THEN 'expired' ELSE p_status END
$$;

-- The fields both lists share. It holds no user id.
CREATE FUNCTION private.join_request_json(p_request app.join_requests)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_request.id, 'planId', p_request.plan_id, 'planName', p.name,
    'planRevisionId', p_request.requested_plan_revision_id, 'planType', r.plan_type,
    'mealSlots', ARRAY(SELECT s.code FROM app.plan_meal_slots ps
                         JOIN app.meal_slots s ON s.id = ps.meal_slot_id
                        WHERE ps.plan_revision_id = r.id AND ps.mess_id = r.mess_id
                        ORDER BY s.sort_order),
    'pricePaise', p_request.requested_price_paise,
    'acceptedPricePaise', p_request.accepted_price_paise,
    'status', private.join_status(p_request.status, p_request.expires_at),
    'expiresAt', p_request.expires_at, 'createdAt', p_request.created_at,
    'decidedAt', p_request.decided_at)
  FROM app.plans p
  JOIN app.plan_revisions r ON r.plan_id = p.id AND r.mess_id = p.mess_id
  WHERE p.id = p_request.plan_id AND p.mess_id = p_request.mess_id
    AND r.id = p_request.requested_plan_revision_id
$$;

-- Active owner of p_mess only, in any mess status. No lock: this only reads.
CREATE FUNCTION app.list_mess_join_requests(
  p_mess pg_catalog.uuid, p_status pg_catalog.text, p_limit pg_catalog.int4, p_before pg_catalog.uuid)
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
     OR p_status NOT IN ('pending', 'approved', 'rejected', 'cancelled', 'expired') THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT created_at INTO v_before FROM app.join_requests WHERE id = p_before AND mess_id = p_mess;
    IF v_before IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  -- Of the customer, only the display name leaves this function.
  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             private.join_request_json(x.jr) || pg_catalog.jsonb_build_object('customerName', x.display_name)
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT jr, jr.id, jr.created_at, u.display_name
              FROM app.join_requests jr
              JOIN app.user_profiles u ON u.user_id = jr.customer_user_id
             WHERE jr.mess_id = p_mess
               AND (p_status IS NULL OR private.join_status(jr.status, jr.expires_at) = p_status)
               AND (p_before IS NULL OR (jr.created_at, jr.id) < (v_before, p_before))
             ORDER BY jr.created_at DESC, jr.id DESC
             LIMIT p_limit) x);
END $$;

-- The caller's own requests, in every mess.
CREATE FUNCTION app.list_my_join_requests(p_limit pg_catalog.int4, p_before pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
  v_before pg_catalog.timestamptz;
BEGIN
  IF v_user IS NULL OR NOT EXISTS (SELECT 1 FROM app.user_profiles WHERE user_id = v_user) THEN
    RAISE EXCEPTION 'no known user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT created_at INTO v_before FROM app.join_requests
     WHERE id = p_before AND customer_user_id = v_user;
    IF v_before IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(
             private.join_request_json(x.jr) || pg_catalog.jsonb_build_object(
               'messId', x.mess_id, 'messCode', x.code, 'messName', x.name)
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT jr, jr.id, jr.created_at, m.id AS mess_id, m.code, m.name
              FROM app.join_requests jr
              JOIN app.messes m ON m.id = jr.mess_id
             WHERE jr.customer_user_id = v_user
               AND (p_before IS NULL OR (jr.created_at, jr.id) < (v_before, p_before))
             ORDER BY jr.created_at DESC, jr.id DESC
             LIMIT p_limit) x);
END $$;

REVOKE ALL ON FUNCTION private.join_status(pg_catalog.text, pg_catalog.timestamptz),
                       private.join_request_json(app.join_requests)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.list_mess_join_requests(pg_catalog.uuid, pg_catalog.text, pg_catalog.int4, pg_catalog.uuid),
  app.list_my_join_requests(pg_catalog.int4, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.list_mess_join_requests(pg_catalog.uuid, pg_catalog.text, pg_catalog.int4, pg_catalog.uuid),
  app.list_my_join_requests(pg_catalog.int4, pg_catalog.uuid)
  TO app_backend;

COMMIT;
