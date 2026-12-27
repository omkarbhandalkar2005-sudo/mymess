'use strict';

const { z } = require('zod');
const queries = require('./queries');
const { idempotencyKey } = require('../messes/controller');
const { toPaise } = require('../plans/controller');

const noQuery = z.strictObject({});
const uuid = z.guid();
// A real calendar date. PostgreSQL has no year 0000, so it is refused here.
const day = z.iso.date().refine((s) => !s.startsWith('0000'));

const entryBody = z.strictObject({
  subscriptionId: uuid,
  serviceDate: day,
  mealSlot: z.enum(['breakfast', 'lunch', 'dinner']),
  // A second tiffin for the same date and slot must ask for it, so a double tap never charges twice.
  additional: z.boolean().default(false),
});

// Query values are strings. A repeated parameter arrives as an array and is refused.
const listQuery = z.strictObject({
  membershipId: uuid.optional(),
  from: day.optional(),
  to: day.optional(),
  limit: z
    .string()
    .regex(/^[1-9]\d{0,2}$/)
    .transform(Number)
    .pipe(z.int().max(100))
    .default(20),
  before: uuid.optional(), // id of the last row of the previous page
});

// SQLSTATEs raised by 020. A non-owner writer and a non-member reader both get P0002.
const LIST_ERRORS = {
  P0002: [404, 'not_found'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};
const RECORD_ERRORS = {
  ...LIST_ERRORS,
  MM001: [409, 'idempotency_key_conflict'],
  MM002: [409, 'mess_archived'],
  MM014: [409, 'service_date_not_allowed'],
  MM015: [409, 'tiffin_already_recorded'],
  MM016: [409, 'additional_not_allowed'],
  MM017: [409, 'first_tiffin_required'],
  MM018: [409, 'subscription_not_active'],
  MM019: [409, 'meal_slot_not_in_subscription'],
};

// Every field is named, so a new database field never reaches a client by accident.
const toEntry = (e) => ({
  id: e.id,
  membershipId: e.membershipId,
  subscriptionId: e.subscriptionId,
  serviceDate: e.serviceDate,
  mealSlot: e.mealSlot,
  additional: e.additional,
  // null for monthly_fixed: the tiffin is recorded but not priced.
  charge: e.charge && {
    ledgerEntryId: e.charge.ledgerEntryId,
    amountPaise: toPaise(e.charge.amountPaise),
  },
  // null for a live entry, and in a stored idempotency response from before 022 (no such field).
  cancelledAt: e.cancelledAt == null ? null : new Date(e.cancelledAt).toISOString(),
  createdAt: new Date(e.createdAt).toISOString(),
});

// The user id comes only from the verified token (req.userId). Ids from the client are only
// lookup values: the database functions check ownership or membership on every call.
function createTiffinController(withUserContext) {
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
  const notFound = (res) => res.status(404).json({ error: 'not_found' });
  const badRequest = (res) => res.status(400).json({ error: 'bad_request' });

  async function recordEntry(req, res) {
    if (!uuid.safeParse(req.params.messId).success) return notFound(res);
    const body = entryBody.safeParse(req.body);
    // A repeated header would be joined into one value, so require exactly one.
    const keys = req.headersDistinct['idempotency-key'] || [];
    const key = idempotencyKey.safeParse(keys.length === 1 ? keys[0] : undefined);
    if (!body.success || !key.success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const { subscriptionId, serviceDate, mealSlot, additional } = body.data;
    const params = [req.params.messId, subscriptionId, serviceDate, mealSlot, additional, key.data];
    // 201 for a first call and for a replay: the response is the one stored by the first call.
    return callFunction(req, res, RECORD_ERRORS, queries.recordTiffin, params, ({ entry }) =>
      res.status(201).json(toEntry(entry))
    );
  }

  async function listEntries(req, res) {
    if (!uuid.safeParse(req.params.messId).success) return notFound(res);
    const query = listQuery.safeParse(req.query);
    if (!query.success) return badRequest(res);

    const { membershipId = null, from = null, to = null, limit, before = null } = query.data;
    const params = [req.params.messId, membershipId, from, to, limit, before];
    return callFunction(req, res, LIST_ERRORS, queries.listTiffin, params, ({ entries }) =>
      res.json({ tiffinEntries: entries.map(toEntry) })
    );
  }

  return { recordEntry, listEntries };
}

module.exports = { createTiffinController };
