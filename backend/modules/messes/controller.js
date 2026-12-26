'use strict';

const { z } = require('zod');
const queries = require('./queries');

const noQuery = z.strictObject({});
const noBody = z.strictObject({}).optional();
const uuid = z.guid();

// Only the name comes from the client. Length is counted in characters, as PostgreSQL does.
const createBody = z.strictObject({
  name: z
    .string()
    .trim()
    .refine((s) => s !== '' && [...s].length <= 120 && !/\p{Cc}/u.test(s)),
});

// Printable ASCII, no space at either end.
const idempotencyKey = z
  .string()
  .min(8)
  .max(200)
  .regex(/^[\x21-\x7e](?:[\x20-\x7e]*[\x21-\x7e])?$/);

// SQLSTATEs raised by app.create_mess (011).
const KNOWN_ERRORS = {
  23514: [409, 'mess_limit_reached'],
  MM001: [409, 'idempotency_key_conflict'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};

// SQLSTATEs raised by app.publish_mess (016).
const PUBLISH_ERRORS = {
  P0002: [404, 'not_found'],
  MM002: [409, 'mess_archived'],
  MM013: [409, 'email_not_confirmed'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};

// The user id comes only from the verified token (req.userId), never from the request.
function createMessController(withUserContext) {
  async function createMess(req, res) {
    const body = createBody.safeParse(req.body);
    // A repeated header would be joined into one value, so require exactly one.
    const keys = req.headersDistinct['idempotency-key'] || [];
    const key = idempotencyKey.safeParse(keys.length === 1 ? keys[0] : undefined);
    if (!body.success || !key.success || !noQuery.safeParse(req.query).success) {
      return res.status(400).json({ error: 'bad_request' });
    }

    let known;
    let mess;
    try {
      mess = await withUserContext(req.userId, async (db) => {
        try {
          return (await db.query(queries.createMess, [body.data.name, key.data])).rows[0].mess;
        } catch (err) {
          // Mapped only here: a connection failure can carry 28000 too and must stay a 500.
          known = Object.hasOwn(KNOWN_ERRORS, err.code) ? KNOWN_ERRORS[err.code] : undefined;
          throw err;
        }
      });
    } catch (err) {
      if (!known) throw err;
      return res.status(known[0]).json({ error: known[1] });
    }
    // 201 for a first call and for a replay: the response is the one stored by the first call.
    return res.status(201).json({ ...mess, createdAt: new Date(mess.createdAt).toISOString() });
  }

  // The mess id in the path is only a lookup value: the database checks ownership.
  async function publishMess(req, res) {
    // A malformed id gets the same 404 as an unknown one.
    if (!uuid.safeParse(req.params.messId).success) return res.status(404).json({ error: 'not_found' });
    // A repeated header would be joined into one value, so require exactly one.
    const keys = req.headersDistinct['idempotency-key'] || [];
    const key = idempotencyKey.safeParse(keys.length === 1 ? keys[0] : undefined);
    if (!noBody.safeParse(req.body).success || !key.success || !noQuery.safeParse(req.query).success) {
      return res.status(400).json({ error: 'bad_request' });
    }

    let known;
    let mess;
    try {
      mess = await withUserContext(req.userId, async (db) => {
        try {
          return (await db.query(queries.publishMess, [req.params.messId, key.data])).rows[0].mess;
        } catch (err) {
          // Mapped only here: a connection failure can carry 28000 too and must stay a 500.
          known = Object.hasOwn(PUBLISH_ERRORS, err.code) ? PUBLISH_ERRORS[err.code] : undefined;
          throw err;
        }
      });
    } catch (err) {
      if (!known) throw err;
      return res.status(known[0]).json({ error: known[1] });
    }
    const { id, code, name, status, publishedAt } = mess;
    return res.json({ id, code, name, status, publishedAt: new Date(publishedAt).toISOString() });
  }

  async function listMine(req, res) {
    if (!noQuery.safeParse(req.query).success) return res.status(400).json({ error: 'bad_request' });
    const id = req.userId;
    const messes = await withUserContext(id, async (db) => {
      return (await db.query(queries.selectOwnedMesses, [id])).rows;
    });
    return res.json({ messes });
  }

  return { createMess, publishMess, listMine };
}

module.exports = { createMessController, createBody, idempotencyKey };
