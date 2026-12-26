-- 019: weekly repeating menu (decision A). No date-wise overrides.
-- app_backend gets no table grant: it writes and reads only through the two functions below.
BEGIN;

-- day_of_week is ISO: 1 = Monday ... 7 = Sunday.
CREATE TABLE app.menu_entries (
  id           uuid NOT NULL DEFAULT gen_random_uuid() UNIQUE,
  mess_id      uuid NOT NULL REFERENCES app.messes (id),
  day_of_week  smallint NOT NULL CHECK (day_of_week BETWEEN 1 AND 7),
  meal_slot_id smallint NOT NULL REFERENCES app.meal_slots (id),
  description  text NOT NULL CHECK (char_length(description) BETWEEN 1 AND 500
                 AND description = btrim(description) AND description !~ '[[:cntrl:]]'),
  dietary_tag  text NOT NULL CHECK (dietary_tag IN ('veg','non_veg','both')),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (mess_id, day_of_week, meal_slot_id)
);
-- No policy: with RLS on, a role that is ever granted the table by mistake still sees no row.
ALTER TABLE app.menu_entries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.menu_entries FROM PUBLIC, anon, authenticated, app_backend;

CREATE FUNCTION app.set_menu_entry(
  p_mess pg_catalog.uuid, p_day pg_catalog.int4, p_meal_slot pg_catalog.text,
  p_description pg_catalog.text, p_dietary_tag pg_catalog.text)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := private.require_active_owner(p_mess);
  v_text pg_catalog.text := pg_catalog.btrim(p_description, E' \t\r\n');
  v_slot pg_catalog.int2;
  v_entry app.menu_entries;
BEGIN
  SELECT id INTO v_slot FROM app.meal_slots WHERE code = p_meal_slot;
  IF p_day IS NULL OR p_day NOT BETWEEN 1 AND 7 OR v_slot IS NULL
     OR v_text IS NULL OR pg_catalog.char_length(v_text) NOT BETWEEN 1 AND 500 OR v_text ~ '[[:cntrl:]]'
     OR p_dietary_tag IS NULL OR p_dietary_tag NOT IN ('veg', 'non_veg', 'both') THEN
    RAISE EXCEPTION 'invalid menu input' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  PERFORM private.require_open_mess(p_mess);

  -- An unchanged entry is not rewritten, so a retry adds no audit event.
  INSERT INTO app.menu_entries AS m (mess_id, day_of_week, meal_slot_id, description, dietary_tag)
  VALUES (p_mess, p_day, v_slot, v_text, p_dietary_tag)
  ON CONFLICT (mess_id, day_of_week, meal_slot_id) DO UPDATE
     SET description = EXCLUDED.description, dietary_tag = EXCLUDED.dietary_tag,
         updated_at = pg_catalog.now()
   WHERE (m.description, m.dietary_tag) IS DISTINCT FROM (EXCLUDED.description, EXCLUDED.dietary_tag)
  RETURNING * INTO v_entry;

  IF v_entry.id IS NULL THEN
    SELECT * INTO v_entry FROM app.menu_entries
     WHERE mess_id = p_mess AND day_of_week = p_day AND meal_slot_id = v_slot;
  ELSE
    INSERT INTO app.audit_events (mess_id, actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (p_mess, v_user, 'menu.entry_set', 'menu_entry', v_entry.id,
      pg_catalog.jsonb_build_object('dayOfWeek', p_day, 'mealSlot', p_meal_slot));
  END IF;

  RETURN pg_catalog.jsonb_build_object('dayOfWeek', v_entry.day_of_week, 'mealSlot', p_meal_slot,
    'description', v_entry.description, 'dietaryTag', v_entry.dietary_tag, 'updatedAt', v_entry.updated_at);
END $$;

CREATE FUNCTION app.list_weekly_menu(p_mess pg_catalog.uuid)
RETURNS pg_catalog.jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user pg_catalog.uuid := NULLIF(pg_catalog.current_setting('app.user_id', true), '')::pg_catalog.uuid;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'no user in this transaction' USING ERRCODE = 'invalid_authorization_specification';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM app.mess_staff
                  WHERE mess_id = p_mess AND user_id = v_user AND role = 'owner' AND status = 'active')
     AND NOT EXISTS (SELECT 1 FROM app.memberships
                      WHERE mess_id = p_mess AND customer_user_id = v_user AND status = 'active') THEN
    RAISE EXCEPTION 'not found' USING ERRCODE = 'no_data_found';
  END IF;

  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'dayOfWeek', e.day_of_week, 'mealSlot', s.code, 'description', e.description,
             'dietaryTag', e.dietary_tag, 'updatedAt', e.updated_at)
           ORDER BY e.day_of_week, s.sort_order), '[]'::pg_catalog.jsonb)
      FROM app.menu_entries e
      JOIN app.meal_slots s ON s.id = e.meal_slot_id
     WHERE e.mess_id = p_mess);
END $$;

REVOKE ALL ON FUNCTION
  app.set_menu_entry(pg_catalog.uuid, pg_catalog.int4, pg_catalog.text, pg_catalog.text, pg_catalog.text),
  app.list_weekly_menu(pg_catalog.uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  app.set_menu_entry(pg_catalog.uuid, pg_catalog.int4, pg_catalog.text, pg_catalog.text, pg_catalog.text),
  app.list_weekly_menu(pg_catalog.uuid)
  TO app_backend;

COMMIT;
