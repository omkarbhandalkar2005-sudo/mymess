'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createMessController } = require('./controller');

function createMessRoutes({ requireAuth, withUserContext }) {
  const { createMess, listMine } = createMessController(withUserContext);
  // Per user, not per IP, and only after the token is verified. Replays count too.
  const createLimit = rateLimit({
    windowMs: 10 * 60_000,
    limit: 10,
    keyGenerator: (req) => req.userId,
    standardHeaders: 'draft-8',
    legacyHeaders: false,
    message: { error: 'too_many_requests' },
  });

  const router = Router();
  router.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    next();
  });
  router.post('/', requireAuth, createLimit, createMess);
  router.get('/mine', requireAuth, listMine);
  return router;
}

module.exports = { createMessRoutes };
