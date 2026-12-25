'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createPlanController } = require('./controller');

// Mounted at /messes/:messId/plans.
function createPlanRoutes({ requireAuth, withUserContext }) {
  const { createPlan, createRevision, updateRevision, publishRevision, listPlans } =
    createPlanController(withUserContext);
  // Per user, not per IP, and only after the token is verified. All plan writes share it.
  const writeLimit = rateLimit({
    windowMs: 10 * 60_000,
    limit: 30,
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
  router.post('/', requireAuth, writeLimit, createPlan);
  router.get('/', requireAuth, listPlans);
  router.post('/:planId/revisions', requireAuth, writeLimit, createRevision);
  router.patch('/:planId/revisions/:revisionId', requireAuth, writeLimit, updateRevision);
  router.post('/:planId/revisions/:revisionId/publish', requireAuth, writeLimit, publishRevision);
  return router;
}

module.exports = { createPlanRoutes };
