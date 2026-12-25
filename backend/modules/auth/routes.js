'use strict';

const { Router } = require('express');
const { createAuthController } = require('./controller');

function createAuthRoutes({ requireAuth, withUserContext }) {
  const { getMe, updateMe } = createAuthController(withUserContext);
  const router = Router();
  // Personal data must not be cached.
  router.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    next();
  });
  router.get('/me', requireAuth, getMe);
  router.patch('/me', requireAuth, updateMe);
  return router;
}

module.exports = { createAuthRoutes };
