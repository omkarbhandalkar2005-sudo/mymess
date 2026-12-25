'use strict';

const { z } = require('zod');
const queries = require('./queries');

const noQuery = z.strictObject({});

// Length is counted in characters, as PostgreSQL does. Control characters are refused.
const profileBody = z.strictObject({
  displayName: z
    .string()
    .trim()
    .refine((s) => s !== '' && [...s].length <= 100 && !/\p{Cc}/u.test(s)),
});

const badRequest = (res) => res.status(400).json({ error: 'bad_request' });
const notFound = (res) => res.status(404).json({ error: 'not_found' });

// The user id comes only from the verified token (req.userId), never from the request.
function createAuthController(withUserContext) {
  async function getMe(req, res) {
    if (!noQuery.safeParse(req.query).success) return badRequest(res);
    const id = req.userId;
    const me = await withUserContext(id, async (db) => {
      const profile = (await db.query(queries.selectProfile, [id])).rows[0];
      if (!profile) return null;
      const ownedMesses = (await db.query(queries.selectOwnedMesses, [id])).rows;
      const memberships = (await db.query(queries.selectMemberships, [id])).rows;
      return { user: { id, displayName: profile.displayName }, ownedMesses, memberships };
    });
    return me ? res.json(me) : notFound(res);
  }

  async function updateMe(req, res) {
    const body = profileBody.safeParse(req.body);
    if (!body.success || !noQuery.safeParse(req.query).success) return badRequest(res);
    const id = req.userId;
    const profile = await withUserContext(id, async (db) => {
      const { rows } = await db.query(queries.updateDisplayName, [id, body.data.displayName]);
      return rows[0];
    });
    return profile ? res.json({ user: { id, displayName: profile.displayName } }) : notFound(res);
  }

  return { getMe, updateMe };
}

module.exports = { createAuthController };
