'use strict';

const { z } = require('zod');
const queries = require('./queries');
const { idempotencyKey } = require('../messes/controller');
const { toPaise } = require('../plans/controller');

const noQuery = z.strictObject({});
const noBody = z.strictObject({}).optional();
const uuid = z.guid();
// A real calendar date. PostgreSQL has no year 0000, so it is refused here.
const day = z.iso.date().refine((s) => !s.startsWith('0000'));

const bookingBody = z.strictObject({
  subscriptionId: uuid,
  serviceDate: day,
  mealSlot: z.enum(['breakfast', 'lunch', 'dinner']),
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
  status: z.enum(['pending', 'approved', 'rejected', 'cancelled']).optional(),
  from: day.optional(),
  to: day.optional(),
});

// SQLSTATEs raised by 022 and by the tiffin guard it replaces.
const LIST_ERRORS = {
  P0002: [404, 'not_found'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};
const WRITE_ERRORS = {
  ...LIST_ERRORS,
  MM001: [409, 'idempotency_key_conflict'],
  MM002: [409, 'mess_archived'],
  MM014: [409, 'service_date_not_allowed'],
  MM015: [409, 'tiffin_already_recorded'],
  MM018: [409, 'subscription_not_active'],
  MM019: [409, 'meal_slot_not_in_subscription'],
  MM020: [409, 'booking_window_closed'],
  MM021: [409, 'booking_already_exists'],
  MM022: [409, 'booking_state_conflict'],
};

const toIso = (value) => (value === null ? null : new Date(value).toISOString());

// Responses name every field, so a new database field never reaches a client by accident.
const toBooking = (b) => ({
  id: b.id,
  membershipId: b.membershipId,
  subscriptionId: b.subscriptionId,
  serviceDate: b.serviceDate,
  mealSlot: b.mealSlot,
  status: b.status,
  tiffinEntryId: b.tiffinEntryId,
  cutoffAt: toIso(b.cutoffAt),
  createdAt: toIso(b.createdAt),
  decidedAt: toIso(b.decidedAt),
  cancelledAt: toIso(b.cancelledAt),
});
// Of the customer, the owner gets the display name only.
const toForOwner = (b) => ({ ...toBooking(b), displayName: b.displayName });
// null for monthly_fixed: the tiffin is not priced.
const toApproved = (b) => ({
  ...toBooking(b),
  charge: b.charge && { ledgerEntryId: b.charge.ledgerEntryId, amountPaise: toPaise(b.charge.amountPaise) },
});
// A reversal is a negative ledger amount. null if there was no charge to reverse.
const toCancelled = (b) => ({
  ...toBooking(b),
  reversal: b.reversal && {
    ledgerEntryId: b.reversal.ledgerEntryId,
    amountPaise: -toPaise(-b.reversal.amountPaise),
  },
});

// The user id comes only from the verified token (req.userId). Ids from the client are only
// lookup values: the database functions check ownership or membership on every call.
function createBookingController(withUserContext) {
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

  async function requestBooking(req, res) {
    if (!validIds(req)) return notFound(res);
    const body = bookingBody.safeParse(req.body);
    const key = readKey(req);
    if (!body.success || !key.success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const { subscriptionId, serviceDate, mealSlot } = body.data;
    const params = [req.params.messId, subscriptionId, serviceDate, mealSlot, key.data];
    // 201 for a first call and for a replay: the response is the one stored by the first call.
    return callFunction(req, res, WRITE_ERRORS, queries.request, params, ({ booking }) =>
      res.status(201).json(toBooking(booking))
    );
  }

  async function listMine(req, res) {
    if (!validIds(req)) return notFound(res);
    const query = mineQuery.safeParse(req.query);
    if (!query.success) return badRequest(res);

    const { limit, before = null } = query.data;
    const params = [req.params.messId, limit, before];
    return callFunction(req, res, LIST_ERRORS, queries.listMine, params, ({ bookings }) =>
      res.json({ bookings: bookings.map(toBooking) })
    );
  }

  async function listForMess(req, res) {
    if (!validIds(req)) return notFound(res);
    const query = messQuery.safeParse(req.query);
    if (!query.success) return badRequest(res);

    const { status = null, from = null, to = null, limit, before = null } = query.data;
    const params = [req.params.messId, status, from, to, limit, before];
    return callFunction(req, res, LIST_ERRORS, queries.listForMess, params, ({ bookings }) =>
      res.json({ bookings: bookings.map(toForOwner) })
    );
  }

  // Approve, reject and cancel differ only in the function and the response.
  const change = (sql, toResponse) => async (req, res) => {
    if (!validIds(req)) return notFound(res);
    const key = readKey(req);
    if (!noBody.safeParse(req.body).success || !key.success || !noQuery.safeParse(req.query).success) {
      return badRequest(res);
    }

    const params = [req.params.messId, req.params.bookingId, key.data];
    return callFunction(req, res, WRITE_ERRORS, sql, params, ({ booking }) => res.json(toResponse(booking)));
  };

  return {
    requestBooking,
    listMine,
    listForMess,
    approve: change(queries.approve, toApproved),
    reject: change(queries.reject, toBooking),
    cancel: change(queries.cancel, toCancelled),
  };
}

module.exports = { createBookingController };
