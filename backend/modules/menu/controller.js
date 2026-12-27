'use strict';

const { z } = require('zod');
const queries = require('./queries');

const noQuery = z.strictObject({});
const uuid = z.guid();

// ISO day: 1 = Monday ... 7 = Sunday.
const slotParams = z.strictObject({
  messId: uuid,
  dayOfWeek: z.string().regex(/^[1-7]$/).transform(Number),
  mealSlot: z.enum(['breakfast', 'lunch', 'dinner']),
});
// One line of 1-500 characters, counted as PostgreSQL counts them. Control characters,
// Unicode line and paragraph separators and unpaired surrogates are refused.
const entryBody = z.strictObject({
  description: z
    .string()
    .trim()
    .refine((s) => s !== '' && [...s].length <= 500 && !/[\p{Cc}\p{Zl}\p{Zp}\p{Cs}]/u.test(s)),
  dietaryTag: z.enum(['veg', 'non_veg', 'both']),
});

// SQLSTATEs raised by 019. A non-owner writer and a non-member reader both get P0002.
const LIST_ERRORS = {
  P0002: [404, 'not_found'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};
const SET_ERRORS = { ...LIST_ERRORS, MM002: [409, 'mess_archived'] };

// Every field is named, so a new database field never reaches a client by accident.
const toEntry = (e) => ({
  dayOfWeek: e.dayOfWeek,
  mealSlot: e.mealSlot,
  description: e.description,
  dietaryTag: e.dietaryTag,
  updatedAt: new Date(e.updatedAt).toISOString(),
});

// The user id comes only from the verified token (req.userId). The mess id in the path is
// only a lookup value: the database functions check ownership or membership on every call.
function createMenuController(withUserContext) {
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

  async function setEntry(req, res) {
    if (!uuid.safeParse(req.params.messId).success) return notFound(res);
    const path = slotParams.safeParse(req.params);
    const body = entryBody.safeParse(req.body);
    if (!path.success || !body.success || !noQuery.safeParse(req.query).success) return badRequest(res);

    const { messId, dayOfWeek, mealSlot } = path.data;
    const params = [messId, dayOfWeek, mealSlot, body.data.description, body.data.dietaryTag];
    return callFunction(req, res, SET_ERRORS, queries.setEntry, params, ({ entry }) => res.json(toEntry(entry)));
  }

  async function listMenu(req, res) {
    if (!uuid.safeParse(req.params.messId).success) return notFound(res);
    if (!noQuery.safeParse(req.query).success) return badRequest(res);

    return callFunction(req, res, LIST_ERRORS, queries.listMenu, [req.params.messId], ({ menu }) =>
      res.json({ menu: menu.map(toEntry) })
    );
  }

  return { setEntry, listMenu };
}

module.exports = { createMenuController };
