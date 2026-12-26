'use strict';

const { z } = require('zod');
const queries = require('./queries');
const { toPaise } = require('../plans/controller');

const noQuery = z.strictObject({});
const messCode = z
  .string()
  .trim()
  .regex(/^[A-Za-z0-9]{1,40}$/)
  .transform((s) => s.toUpperCase());

// SQLSTATEs raised by app.lookup_mess (018). Unknown, draft and archived codes are all P0002.
const KNOWN_ERRORS = {
  P0002: [404, 'not_found'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};

// Every field is named, so a new database field never reaches a client by accident.
const toPlan = (p) => ({
  id: p.id,
  name: p.name,
  planRevisionId: p.planRevisionId,
  planType: p.planType,
  pricePaise: toPaise(p.pricePaise),
  mealSlots: p.mealSlots,
});

// The user id comes only from the verified token (req.userId). Any signed-in user may look up
// a mess: the database returns published messes only.
function createLookupController(withUserContext) {
  async function lookupMess(req, res) {
    const code = messCode.safeParse(req.params.code);
    if (!code.success || !noQuery.safeParse(req.query).success) {
      return res.status(400).json({ error: 'bad_request' });
    }

    let known;
    let mess;
    try {
      mess = await withUserContext(req.userId, async (db) => {
        try {
          return (await db.query(queries.lookupMess, [code.data])).rows[0].mess;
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
    const { id, name, plans } = mess;
    return res.json({ id, code: mess.code, name, plans: plans.map(toPlan) });
  }

  return { lookupMess };
}

module.exports = { createLookupController };
