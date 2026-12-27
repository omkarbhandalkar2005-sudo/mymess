-- 021: the owner's member list. app_backend gets EXECUTE on one read function and no table
-- grant: app.plan_subscriptions stays unreadable to it. The user is app.user_id, never a parameter.
-- Of a customer, only the display name leaves this function: no phone, email or user id.
-- Newest membership first. p_before is the membership id of the last row of the previous page.
-- Errors: 28000 no user, P0002 not found (also for another owner's mess),
-- 22023 bad input (also a cursor outside this mess).
BEGIN;

-- The active subscriptions of one membership, with the meal slots they hold now.
-- Dates are IST business dates.
CREATE FUNCTION private.member_subscriptions_json(p_mess pg_catalog.uuid, p_membership pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'subscriptionId', s.id, 'planId', s.plan_id, 'planName', p.name, 'planType', r.plan_type,
           'planRevisionId', s.plan_revision_id,
           'mealSlots', ARRAY(SELECT ms.code FROM app.plan_subscription_slots ss
                                JOIN app.meal_slots ms ON ms.id = ss.meal_slot_id
                               WHERE ss.plan_subscription_id = s.id AND ss.mess_id = s.mess_id
                                 AND ss.is_active
                               ORDER BY ms.sort_order),
           'status', s.status,
           'startDate', pg_catalog.to_char(s.started_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
           'endDate', pg_catalog.to_char(s.ended_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'))
           ORDER BY s.started_at, s.id), '[]'::pg_catalog.jsonb)
    FROM app.plan_subscriptions s
    JOIN app.plans p ON p.id = s.plan_id AND p.mess_id = s.mess_id
    JOIN app.plan_revisions r ON r.id = s.plan_revision_id AND r.mess_id = s.mess_id
   WHERE s.mess_id = p_mess AND s.membership_id = p_membership AND s.status = 'active'
$$;

-- Active owner of p_mess only, in any mess status. No lock: this only reads.
CREATE FUNCTION app.list_mess_members(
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
     OR p_status NOT IN ('pending', 'active', 'left', 'closed') THEN
    RAISE EXCEPTION 'invalid list input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_before IS NOT NULL THEN
    SELECT created_at INTO v_before FROM app.memberships WHERE id = p_before AND mess_id = p_mess;
    IF v_before IS NULL THEN
      RAISE EXCEPTION 'invalid cursor' USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'membershipId', x.id, 'displayName', x.display_name, 'status', x.status,
             'joinedAt', x.joined_at,
             'subscriptions', private.member_subscriptions_json(p_mess, x.id))
             ORDER BY x.created_at DESC, x.id DESC), '[]'::pg_catalog.jsonb)
      FROM (SELECT m.id, m.status, m.joined_at, m.created_at, u.display_name
              FROM app.memberships m
              JOIN app.user_profiles u ON u.user_id = m.customer_user_id
             WHERE m.mess_id = p_mess
               AND (p_status IS NULL OR m.status = p_status)
               AND (p_before IS NULL OR (m.created_at, m.id) < (v_before, p_before))
             ORDER BY m.created_at DESC, m.id DESC
             LIMIT p_limit) x);
END $$;

REVOKE ALL ON FUNCTION private.member_subscriptions_json(pg_catalog.uuid, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated, app_backend;
REVOKE ALL ON FUNCTION
  app.list_mess_members(pg_catalog.uuid, pg_catalog.text, pg_catalog.int4, pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.list_mess_members(pg_catalog.uuid, pg_catalog.text, pg_catalog.int4, pg_catalog.uuid)
  TO app_backend;

COMMIT;
