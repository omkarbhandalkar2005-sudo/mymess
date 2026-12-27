'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createTiffinController } = require('./controller');

// Mounted at /messes/:messId/tiffin-entries.
function createTiffinRoutes({ requireAuth, withUserContext }) {
  const { recordEntry, listEntries } = createTiffinController(withUserContext);
  // Per user, not per IP, and only after the token is verified. Replays count too.
  // One entry per customer and meal, so an owner records many in a short time.
  const writeLimit = rateLimit({
    windowMs: 10 * 60_000,
    limit: 300,
    keyGenerator: (req) => req.userId,
    standardHeaders: 'draft-8',
    legacyHeaders: false,
    message: { error: 'too_many_requests' },
  });

  const router = Router({ mergeParams: true });
  router.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    next();
  });
  router.get('/', requireAuth, listEntries);
  router.post('/', requireAuth, writeLimit, recordEntry);
  return router;
}

module.exports = { createTiffinRoutes };
