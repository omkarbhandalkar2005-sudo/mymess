'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createLookupController } = require('./controller');

// Mounted at /messes/lookup.
function createLookupRoutes({ requireAuth, withUserContext }) {
  const { lookupMess } = createLookupController(withUserContext);
  // Its own budget per user, so that mess codes cannot be guessed. Wrong codes count too.
  const lookupLimit = rateLimit({
    windowMs: 10 * 60_000,
    limit: 20,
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
  router.get('/:code', requireAuth, lookupLimit, lookupMess);
  return router;
}

module.exports = { createLookupRoutes };
