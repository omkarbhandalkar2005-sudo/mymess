'use strict';

const { z } = require('zod');
const queries = require('./queries');

const noQuery = z.strictObject({});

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

  async function listMine(req, res) {
    if (!noQuery.safeParse(req.query).success) return res.status(400).json({ error: 'bad_request' });
    const id = req.userId;
    const messes = await withUserContext(id, async (db) => {
      return (await db.query(queries.selectOwnedMesses, [id])).rows;
    });
    return res.json({ messes });
  }

  return { createMess, listMine };
}

module.exports = { createMessController, createBody, idempotencyKey };
