'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createMenuController } = require('./controller');

// Mounted at /messes/:messId/menu.
function createMenuRoutes({ requireAuth, withUserContext }) {
  const { setEntry, listMenu } = createMenuController(withUserContext);
  // Per user, not per IP, and only after the token is verified. A full week is 21 writes.
  const writeLimit = rateLimit({
    windowMs: 10 * 60_000,
    limit: 60,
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
  router.get('/', requireAuth, listMenu);
  router.put('/:dayOfWeek/:mealSlot', requireAuth, writeLimit, setEntry);
  return router;
}

module.exports = { createMenuRoutes };
