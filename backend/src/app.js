'use strict';

const express = require('express');
const helmet = require('helmet');
const cors = require('cors');
const { rateLimit } = require('express-rate-limit');
const healthRoutes = require('../modules/health/routes');
const { createAuthRoutes } = require('../modules/auth/routes');
const { createRequireAuth } = require('../services/auth');
const { notFound, errorHandler } = require('./errors');

function createApp(env, { withUserContext }) {
  const app = express();
  app.set('trust proxy', env.TRUST_PROXY);

  app.use(helmet());
  // Only listed origins get CORS headers. Auth will use the Authorization header, not cookies.
  app.use(cors({ origin: env.CORS_ORIGINS, credentials: false }));
  app.use(
    rateLimit({
      windowMs: 60_000,
      limit: 100,
      standardHeaders: 'draft-8',
      legacyHeaders: false,
      message: { error: 'too_many_requests' },
    })
  );
  app.use(express.json({ limit: '16kb' }));

  app.use('/health', healthRoutes);
  app.use('/auth', createAuthRoutes({ requireAuth: createRequireAuth(env.SUPABASE_URL), withUserContext }));

  app.use(notFound);
  app.use(errorHandler);
  return app;
}

module.exports = { createApp };
