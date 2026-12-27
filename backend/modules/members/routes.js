'use strict';

const { Router } = require('express');
const { createMemberController } = require('./controller');

// Mounted at /messes/:messId/members. Read only.
function createMemberRoutes({ requireAuth, withUserContext }) {
  const { listMembers } = createMemberController(withUserContext);
  const router = Router({ mergeParams: true });
  router.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    next();
  });
  router.get('/', requireAuth, listMembers);
  return router;
}

module.exports = { createMemberRoutes };
