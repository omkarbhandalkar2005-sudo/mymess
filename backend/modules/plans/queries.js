'use strict';

const createPlan = 'SELECT app.create_plan($1, $2, $3, $4, $5, $6) AS plan';
const publishRevision = 'SELECT app.publish_plan_revision($1, $2, $3) AS revision';
const updateRevision = 'SELECT app.update_plan_revision($1, $2, $3, $4, $5, $6) AS revision';
const createRevision = 'SELECT app.create_plan_revision($1, $2, $3, $4, $5, $6) AS revision';

// RLS would answer a stranger with an empty list, so ownership is checked first to give 404.
const selectOwnership = `
  SELECT 1 FROM app.mess_staff
  WHERE mess_id = $1 AND user_id = $2 AND role = 'owner' AND status = 'active'`;

// app_backend has no grant on app.meal_slots, so the slot ids are named in the controller.
const selectPlans = `
  SELECT p.id, p.name, p.is_active AS "isActive", p.created_at AS "createdAt",
         r.id AS "revisionId", r.revision_no AS "revisionNo", r.plan_type AS "planType",
         COALESCE(r.monthly_fee_paise, r.per_tiffin_fee_paise) AS "pricePaise",
         ARRAY(SELECT s.meal_slot_id FROM app.plan_meal_slots s
                WHERE s.plan_revision_id = r.id AND s.mess_id = r.mess_id
                ORDER BY s.meal_slot_id) AS "mealSlotIds",
         r.published_at AS "publishedAt"
  FROM app.plans p
  JOIN app.plan_revisions r ON r.plan_id = p.id AND r.mess_id = p.mess_id
  WHERE p.mess_id = $1
  ORDER BY p.created_at, p.id, r.revision_no`;

module.exports = { createPlan, publishRevision, updateRevision, createRevision, selectOwnership, selectPlans };
