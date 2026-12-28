'use strict';

const { z } = require('zod');
const queries = require('./queries');
const { idempotencyKey } = require('../messes/controller');
const { toPaise } = require('../plans/controller');

const MAX_PRICE_PAISE = 10_000_000; // Rs 1,00,000. 023 enforces the same cap.

const noQuery = z.strictObject({});
const uuid = z.guid();
// A real calendar date. PostgreSQL has no year 0000, so it is refused here.
const day = z.iso.date().refine((s) => !s.startsWith('0000'));

// One line, counted in characters as PostgreSQL counts them. Control characters, Unicode line and
// paragraph separators and unpaired surrogates are refused.
const line = (min, max) =>
  z
    .string()
    .trim()
    .refine((s) => [...s].length >= min && [...s].length <= max && !/[\p{Cc}\p{Zl}\p{Zp}\p{Cs}]/u.test(s));

const name = line(1, 80);
const pricePaise = z.int().min(1).max(MAX_PRICE_PAISE);
const createBody = z.strictObject({ name, pricePaise });
// A missing field keeps its value. There is nothing to set to null.
const updateBody = z
  .strictObject({ name: name.optional(), pricePaise: pricePaise.optional(), active: z.boolean().optional() })
  .refine((body) => Object.keys(body).length > 0);
const chargeBody = z.strictObject({
  membershipId: uuid,
  extraId: uuid,
  quantity: z.int().min(1).max(100),
  serviceDate: day.optional(), // the database uses today (IST)
  note: line(0, 200).optional(), // an empty note is stored as none
});
const reverseBody = z.strictObject({ reason: line(1, 200) });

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
const listQuery = z.strictObject(page);
const chargeQuery = z.strictObject({
  ...page,
  membershipId: uuid.optional(),
  from: day.optional(),
  to: day.optional(),
});

// SQLSTATEs raised by 023 and 024. A non-owner writer and a non-member reader both get P0002.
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
  MM023: [409, 'extra_not_available'],
  MM024: [409, 'membership_not_active'],
  MM025: [409, 'extra_name_taken'],
  MM026: [409, 'charge_already_reversed'],
};

const toIso = (value) => (value === null ? null : new Date(value).toISOString());

// Responses name every field, so a new database field never reaches a client by accident.
const toExtra = (e) => ({
  id: e.id,
  name: e.name,
  // null only for an extra made before 023. Only the owner sees one.
  pricePaise: e.pricePaise === null ? null : toPaise(e.pricePaise),
  active: e.active,
  createdAt: toIso(e.createdAt),
});
const toCharge = (c) => ({
  ledgerEntryId: c.ledgerEntryId,
  membershipId: c.membershipId,
  extraId: c.extraId,
  extraName: c.extraName,
  quantity: c.quantity,
  unitPricePaise: toPaise(c.unitPricePaise),
  amountPaise: toPaise(c.amountPaise),
  serviceDate: c.serviceDate,
  note: c.note,
  createdAt: toIso(c.createdAt),
});
const toReversible = (c) => ({
  ...toCharge(c),
  reversedAt: toIso(c.reversedAt),
  reversalLedgerEntryId: c.reversalLedgerEntryId,
});
// Of the customer, only the display name.
const toListed = (c) => ({ ...toReversible(c), displayName: c.displayName });
// A reversal is a negative ledger amount. Anything else is a server error.
const toReversed = (c) => ({
  ...toReversible(c),
  reversal: {
    ledgerEntryId: c.reversal.ledgerEntryId,
    amountPaise: -toPaise(-c.reversal.amountPaise),
  },
});

// The user id comes only from the verified token (req.userId). Ids from the client are only
// lookup values: the database functions check ownership or membership on every call.
function createExtraController(withUserContext) {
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

  // toParams gets the parsed body, the path ids and the key, in the order of the database function.
  const write = (schema, sql, toParams, respond) => async (req, res) => {
    if (!validIds(req)) return notFound(res);
    const body = schema.safeParse(req.body);
    // A repeated header would be joined into one value, so require exactly one.
    const keys = req.headersDistinct['idempotency-key'] || [];
    const key = idempotencyKey.safeParse(keys.length === 1 ? keys[0] : undefined);
    if (!body.success || !key.success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const params = toParams(body.data, req.params, key.data);
    return callFunction(req, res, WRITE_ERRORS, sql, params, (row) => respond(res, row));
  };

  const read = (schema, sql, toParams, respond) => async (req, res) => {
    if (!validIds(req)) return notFound(res);
    const query = schema.safeParse(req.query);
    if (!query.success) return badRequest(res);

    const params = toParams(query.data, req.params);
    return callFunction(req, res, LIST_ERRORS, sql, params, (row) => respond(res, row));
  };

  return {
    // 201 for a first call and for a replay: the response is the one stored by the first call.
    createExtra: write(
      createBody,
      queries.create,
      (b, p, key) => [p.messId, b.name, b.pricePaise, key],
      (res, { extra }) => res.status(201).json(toExtra(extra))
    ),
    updateExtra: write(
      updateBody,
      queries.update,
      (b, p, key) => [p.messId, p.extraId, b.name ?? null, b.pricePaise ?? null, b.active ?? null, key],
      (res, { extra }) => res.json(toExtra(extra))
    ),
    listExtras: read(
      listQuery,
      queries.list,
      (q, p) => [p.messId, q.limit, q.before ?? null],
      (res, { extras }) => res.json({ extras: extras.map(toExtra) })
    ),
    chargeExtra: write(
      chargeBody,
      queries.charge,
      (b, p, key) => [p.messId, b.membershipId, b.extraId, b.quantity, b.serviceDate ?? null, b.note ?? null, key],
      (res, { charge }) => res.status(201).json(toCharge(charge))
    ),
    listCharges: read(
      chargeQuery,
      queries.listCharges,
      (q, p) => [p.messId, q.membershipId ?? null, q.from ?? null, q.to ?? null, q.limit, q.before ?? null],
      (res, { charges }) => res.json({ extraCharges: charges.map(toListed) })
    ),
    reverseCharge: write(
      reverseBody,
      queries.reverse,
      (b, p, key) => [p.messId, p.ledgerEntryId, b.reason, key],
      (res, { charge }) => res.json(toReversed(charge))
    ),
  };
}

module.exports = { createExtraController };
