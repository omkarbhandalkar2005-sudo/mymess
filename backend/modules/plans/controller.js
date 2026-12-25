'use strict';

const { z } = require('zod');
const queries = require('./queries');
const { createBody: messBody, idempotencyKey } = require('../messes/controller');

// Ids 1, 2, 3 are seeded by migration 002; tests/verify_012.sql checks this mapping.
const MEAL_SLOTS = { 1: 'breakfast', 2: 'lunch', 3: 'dinner' };
const MAX_PRICE_PAISE = 10_000_000; // Rs 1,00,000. app.create_plan enforces the same cap.

const noQuery = z.strictObject({});
const noBody = z.strictObject({}).optional();
const uuid = z.guid();

const createBody = z.strictObject({
  name: messBody.shape.name, // same rule as a mess name
  planType: z.enum(['monthly_fixed', 'per_tiffin']),
  pricePaise: z.int().min(1).max(MAX_PRICE_PAISE),
  mealSlots: z
    .array(z.enum(Object.values(MEAL_SLOTS)))
    .min(1)
    .max(3)
    .refine((slots) => new Set(slots).size === slots.length),
});

// SQLSTATEs raised by 012 and the 010 guards.
const COMMON_ERRORS = {
  P0002: [404, 'not_found'],
  MM002: [409, 'mess_archived'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};
const CREATE_ERRORS = { ...COMMON_ERRORS, MM001: [409, 'idempotency_key_conflict'] };
const PUBLISH_ERRORS = {
  ...COMMON_ERRORS,
  MM003: [409, 'revision_superseded'],
  23514: [409, 'revision_has_no_meal_slots'],
};

// PostgreSQL BIGINT arrives as a string from a column and as a number inside jsonb.
// Anything that is not an exact positive integer is a server error, never a rounded price.
function toPaise(value) {
  const paise = typeof value === 'string' && /^\d+$/.test(value) ? Number(value) : value;
  if (!Number.isSafeInteger(paise) || paise <= 0) throw new RangeError('unsafe paise value');
  return paise;
}

const toIso = (value) => (value === null ? null : new Date(value).toISOString());

function toSlotName(id) {
  if (!Object.hasOwn(MEAL_SLOTS, id)) throw new RangeError('unknown meal slot id');
  return MEAL_SLOTS[id];
}

const toRevision = (r) => ({
  id: r.id,
  revisionNo: r.revisionNo,
  planType: r.planType,
  pricePaise: toPaise(r.pricePaise),
  mealSlots: r.mealSlots,
  publishedAt: toIso(r.publishedAt),
});

// The user id comes only from the verified token (req.userId). The mess id in the path is
// only a lookup value: ownership is checked in the database on every request.
function createPlanController(withUserContext) {
  // Runs one database function and turns its known errors into responses.
  async function callFunction(req, res, errors, sql, params, send) {
    let known;
    let row;
    try {
      row = await withUserContext(req.userId, async (db) => {
        try {
          return (await db.query(sql, params)).rows[0];
        } catch (err) {
          // Mapped only here: a connection failure can carry 28000 too and must stay a 500.
          known = Object.hasOwn(errors, err.code) ? errors[err.code] : undefined;
          throw err;
        }
      });
    } catch (err) {
      if (!known) throw err;
      return res.status(known[0]).json({ error: known[1] });
    }
    return send(row);
  }

  // A malformed id gets the same 404 as an unknown one.
  const validIds = (req) => Object.values(req.params).every((id) => uuid.safeParse(id).success);
  const notFound = (res) => res.status(404).json({ error: 'not_found' });
  const badRequest = (res) => res.status(400).json({ error: 'bad_request' });

  async function createPlan(req, res) {
    if (!validIds(req)) return notFound(res);
    const body = createBody.safeParse(req.body);
    // A repeated header would be joined into one value, so require exactly one.
    const keys = req.headersDistinct['idempotency-key'] || [];
    const key = idempotencyKey.safeParse(keys.length === 1 ? keys[0] : undefined);
    if (!body.success || !key.success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const { name, planType, pricePaise, mealSlots } = body.data;
    const params = [req.params.messId, name, planType, pricePaise, mealSlots, key.data];
    // 201 for a first call and for a replay: the response is the one stored by the first call.
    return callFunction(req, res, CREATE_ERRORS, queries.createPlan, params, ({ plan }) =>
      res.status(201).json({
        id: plan.id,
        name: plan.name,
        isActive: plan.isActive,
        createdAt: toIso(plan.createdAt),
        revision: toRevision(plan.revision),
      })
    );
  }

  async function publishRevision(req, res) {
    if (!validIds(req)) return notFound(res);
    if (!noBody.safeParse(req.body).success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const { messId, planId, revisionId } = req.params;
    const params = [messId, planId, revisionId];
    return callFunction(req, res, PUBLISH_ERRORS, queries.publishRevision, params, ({ revision }) =>
      res.json(toRevision(revision))
    );
  }

  async function listPlans(req, res) {
    if (!validIds(req)) return notFound(res);
    if (!noQuery.safeParse(req.query).success) return badRequest(res);

    const { messId } = req.params;
    const rows = await withUserContext(req.userId, async (db) => {
      const owned = await db.query(queries.selectOwnership, [messId, req.userId]);
      if (owned.rows.length === 0) return null;
      return (await db.query(queries.selectPlans, [messId])).rows;
    });
    if (rows === null) return notFound(res);

    // One row per revision, already in plan order.
    const plans = new Map();
    for (const row of rows) {
      if (!plans.has(row.id)) {
        const { id, name, isActive, createdAt } = row;
        plans.set(id, { id, name, isActive, createdAt: toIso(createdAt), revisions: [] });
      }
      plans.get(row.id).revisions.push(
        toRevision({ ...row, id: row.revisionId, mealSlots: row.mealSlotIds.map(toSlotName) })
      );
    }
    return res.json({ plans: [...plans.values()] });
  }

  return { createPlan, publishRevision, listPlans };
}

module.exports = { createPlanController, toPaise };
