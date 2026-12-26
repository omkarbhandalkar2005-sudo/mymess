'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createJoinController } = require('./controller');

// Per user, not per IP, and only after the token is verified. Replays count too.
const perUser = (limit) =>
  rateLimit({
    windowMs: 10 * 60_000,
    limit,
    keyGenerator: (req) => req.userId,
    standardHeaders: 'draft-8',
    legacyHeaders: false,
    message: { error: 'too_many_requests' },
  });

function noStore(req, res, next) {
  res.set('Cache-Control', 'no-store');
  next();
}

// customerRoutes is mounted at /join-requests, ownerRoutes at /messes/:messId/join-requests.
function createJoinRoutes({ requireAuth, withUserContext }) {
  const { requestJoin, listMine, listForMess, approve, reject } = createJoinController(withUserContext);
  // A join request answers 404 for a wrong code, so its budget is small to slow down guessing.
  const joinLimit = perUser(10);
  const decideLimit = perUser(30); // approve and reject share it

  const customerRoutes = Router();
  customerRoutes.use(noStore);
  customerRoutes.post('/', requireAuth, joinLimit, requestJoin);
  customerRoutes.get('/mine', requireAuth, listMine);

  const ownerRoutes = Router({ mergeParams: true });
  ownerRoutes.use(noStore);
  ownerRoutes.get('/', requireAuth, listForMess);
  ownerRoutes.post('/:requestId/approve', requireAuth, decideLimit, approve);
  ownerRoutes.post('/:requestId/reject', requireAuth, decideLimit, reject);

  return { customerRoutes, ownerRoutes };
}

module.exports = { createJoinRoutes };
