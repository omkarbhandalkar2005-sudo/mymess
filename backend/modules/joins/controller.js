'use strict';

const { z } = require('zod');
const queries = require('./queries');
const { idempotencyKey } = require('../messes/controller');
const { toPaise } = require('../plans/controller');

const noQuery = z.strictObject({});
const noBody = z.strictObject({}).optional();
const uuid = z.guid();

const joinBody = z.strictObject({
  messCode: z
    .string()
    .trim()
    .regex(/^[A-Za-z0-9]{1,40}$/)
    .transform((s) => s.toUpperCase()),
  planRevisionId: uuid,
});

// Query values are strings. A repeated parameter arrives as an array and is refused.
const page = {
  limit: z
    .string()
    .regex(/^[1-9]\d{0,2}$/)
    .transform(Number)
    .pipe(z.int().max(100))
    .default(20),
  before: uuid.optional(), // id of the last row of the previous page
};
const mineQuery = z.strictObject(page);
const messQuery = z.strictObject({
  ...page,
  status: z.enum(['pending', 'approved', 'rejected', 'cancelled', 'expired']).optional(),
});

// SQLSTATEs raised by 015 and 017.
const COMMON_ERRORS = {
  P0002: [404, 'not_found'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};
const REQUEST_ERRORS = {
  ...COMMON_ERRORS,
  MM001: [409, 'idempotency_key_conflict'],
  MM007: [409, 'own_mess'],
  MM008: [409, 'plan_not_available'],
  MM009: [409, 'meal_slots_overlap'],
  MM010: [409, 'join_request_pending'],
};
const REJECT_ERRORS = {
  ...COMMON_ERRORS,
  MM001: [409, 'idempotency_key_conflict'],
  MM011: [409, 'request_already_decided'],
  MM012: [409, 'request_expired'],
};
const APPROVE_ERRORS = {
  ...REJECT_ERRORS,
  MM002: [409, 'mess_archived'],
  MM006: [409, 'mess_not_published'],
  MM008: [409, 'plan_not_available'],
  MM009: [409, 'meal_slots_overlap'],
};

const toIso = (value) => (value === null ? null : new Date(value).toISOString());

// Responses name every field, so a new database field never reaches a client by accident.
const toListed = (r) => ({
  id: r.id,
  planId: r.planId,
  planName: r.planName,
  planRevisionId: r.planRevisionId,
  planType: r.planType,
  mealSlots: r.mealSlots,
  pricePaise: toPaise(r.pricePaise),
  acceptedPricePaise: r.acceptedPricePaise === null ? null : toPaise(r.acceptedPricePaise),
  status: r.status,
  expiresAt: toIso(r.expiresAt),
  createdAt: toIso(r.createdAt),
  decidedAt: toIso(r.decidedAt),
});
const toMine = (r) => ({ ...toListed(r), messId: r.messId, messCode: r.messCode, messName: r.messName });
// Of the customer, the owner gets the display name only.
const toForOwner = (r) => ({ ...toListed(r), customerName: r.customerName });

const toRequested = (r) => ({
  id: r.id,
  messId: r.messId,
  planId: r.planId,
  planRevisionId: r.planRevisionId,
  pricePaise: toPaise(r.pricePaise),
  status: r.status,
  expiresAt: toIso(r.expiresAt),
  createdAt: toIso(r.createdAt),
});
const toApproved = (r) => ({
  id: r.id,
  status: r.status,
  membershipId: r.membershipId,
  subscriptionId: r.subscriptionId,
  planRevisionId: r.planRevisionId,
  pricePaise: toPaise(r.pricePaise),
  // null for per-tiffin, and for a pro-rata share that rounds to 0 paise.
  charge: r.charge && {
    ledgerEntryId: r.charge.ledgerEntryId,
    amountPaise: toPaise(r.charge.amountPaise),
    billingPeriod: r.charge.billingPeriod,
    daysBilled: r.charge.daysBilled,
    totalDaysInMonth: r.charge.totalDaysInMonth,
  },
});
const toRejected = (r) => ({ id: r.id, status: r.status });

// The user id comes only from the verified token (req.userId). Ids from the client are only
// lookup values: the database functions check ownership on every call.
function createJoinController(withUserContext) {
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

  // A repeated header would be joined into one value, so require exactly one.
  function readKey(req) {
    const keys = req.headersDistinct['idempotency-key'] || [];
    return idempotencyKey.safeParse(keys.length === 1 ? keys[0] : undefined);
  }

  async function requestJoin(req, res) {
    const body = joinBody.safeParse(req.body);
    const key = readKey(req);
    if (!body.success || !key.success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const params = [body.data.messCode, body.data.planRevisionId, key.data];
    // 201 for a first call and for a replay: the response is the one stored by the first call.
    return callFunction(req, res, REQUEST_ERRORS, queries.requestJoin, params, ({ joinRequest }) =>
      res.status(201).json(toRequested(joinRequest))
    );
  }

  async function listMine(req, res) {
    const query = mineQuery.safeParse(req.query);
    if (!query.success) return badRequest(res);

    const { limit, before = null } = query.data;
    return callFunction(req, res, COMMON_ERRORS, queries.listMine, [limit, before], ({ joinRequests }) =>
      res.json({ joinRequests: joinRequests.map(toMine) })
    );
  }

  async function listForMess(req, res) {
    if (!validIds(req)) return notFound(res);
    const query = messQuery.safeParse(req.query);
    if (!query.success) return badRequest(res);

    const { status = null, limit, before = null } = query.data;
    const params = [req.params.messId, status, limit, before];
    return callFunction(req, res, COMMON_ERRORS, queries.listForMess, params, ({ joinRequests }) =>
      res.json({ joinRequests: joinRequests.map(toForOwner) })
    );
  }

  // Approve and reject differ only in the function, its errors and the response.
  const decide = (sql, errors, toResponse) => async (req, res) => {
    if (!validIds(req)) return notFound(res);
    const key = readKey(req);
    if (!noBody.safeParse(req.body).success || !key.success || !noQuery.safeParse(req.query).success) {
      return badRequest(res);
    }

    const params = [req.params.messId, req.params.requestId, key.data];
    return callFunction(req, res, errors, sql, params, ({ joinRequest }) => res.json(toResponse(joinRequest)));
  };

  return {
    requestJoin,
    listMine,
    listForMess,
    approve: decide(queries.approve, APPROVE_ERRORS, toApproved),
    reject: decide(queries.reject, REJECT_ERRORS, toRejected),
  };
}

module.exports = { createJoinController };
