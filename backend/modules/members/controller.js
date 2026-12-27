'use strict';

const { z } = require('zod');
const queries = require('./queries');

const uuid = z.guid();

// Query values are strings. A repeated parameter arrives as an array and is refused.
const listQuery = z.strictObject({
  status: z.enum(['pending', 'active', 'left', 'closed']).optional(),
  limit: z
    .string()
    .regex(/^[1-9]\d{0,2}$/)
    .transform(Number)
    .pipe(z.int().max(100))
    .default(20),
  before: uuid.optional(), // membership id of the last row of the previous page
});

// SQLSTATEs raised by 021. Anyone but the active owner gets P0002.
const LIST_ERRORS = {
  P0002: [404, 'not_found'],
  28000: [403, 'forbidden'],
  22023: [400, 'bad_request'],
};

// Every field is named, so a new database field never reaches a client by accident.
const toSubscription = (s) => ({
  subscriptionId: s.subscriptionId,
  planId: s.planId,
  planName: s.planName,
  planType: s.planType,
  planRevisionId: s.planRevisionId,
  mealSlots: s.mealSlots,
  status: s.status,
  startDate: s.startDate,
  endDate: s.endDate,
});
const toMember = (m) => ({
  membershipId: m.membershipId,
  displayName: m.displayName,
  status: m.status,
  joinedAt: m.joinedAt === null ? null : new Date(m.joinedAt).toISOString(),
  subscriptions: m.subscriptions.map(toSubscription),
});

// The user id comes only from the verified token (req.userId). The mess id in the path is
// only a lookup value: the database function checks ownership on every call.
function createMemberController(withUserContext) {
  async function listMembers(req, res) {
    // A malformed id gets the same 404 as an unknown one.
    if (!uuid.safeParse(req.params.messId).success) return res.status(404).json({ error: 'not_found' });
    const query = listQuery.safeParse(req.query);
    if (!query.success) return res.status(400).json({ error: 'bad_request' });

    const { status = null, limit, before = null } = query.data;
    let known;
    let members;
    try {
      members = await withUserContext(req.userId, async (db) => {
        try {
          return (await db.query(queries.listMembers, [req.params.messId, status, limit, before])).rows[0].members;
        } catch (err) {
          // Mapped only here: a connection failure can carry 28000 too and must stay a 500.
          known = Object.hasOwn(LIST_ERRORS, err.code) ? LIST_ERRORS[err.code] : undefined;
          throw err;
        }
      });
    } catch (err) {
      if (!known) throw err;
      return res.status(known[0]).json({ error: known[1] });
    }
    return res.json({ members: members.map(toMember) });
  }

  return { listMembers };
}

module.exports = { createMemberController };
