'use strict';

const express = require('express');
const helmet = require('helmet');
const cors = require('cors');
const { rateLimit } = require('express-rate-limit');
const healthRoutes = require('../modules/health/routes');
const { createAuthRoutes } = require('../modules/auth/routes');
const { createSmsHookRoutes } = require('../modules/sms-hook/routes');
const { createMessRoutes } = require('../modules/messes/routes');
const { createPlanRoutes } = require('../modules/plans/routes');
const { createJoinRoutes } = require('../modules/joins/routes');
const { createLookupRoutes } = require('../modules/lookup/routes');
const { createMenuRoutes } = require('../modules/menu/routes');
const { createTiffinRoutes } = require('../modules/tiffin/routes');
const { createMemberRoutes } = require('../modules/members/routes');
const { createBookingRoutes } = require('../modules/bookings/routes');
const { createExtraRoutes } = require('../modules/extras/routes');
const { createRequireAuth } = require('../services/auth');
const { notFound, errorHandler } = require('./errors');

function createApp(env, { withUserContext, smsProvider }) {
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
  // Before express.json: the hook needs the raw body. It is not mounted without a provider.
  if (smsProvider) app.use('/hooks/send-sms', createSmsHookRoutes({ key: env.SMS_HOOK_KEY, smsProvider }));
  app.use(express.json({ limit: '16kb' }));

  app.use('/health', healthRoutes);
  const requireAuth = createRequireAuth(env.SUPABASE_URL);
  app.use('/auth', createAuthRoutes({ requireAuth, withUserContext }));
  app.use('/messes/lookup', createLookupRoutes({ requireAuth, withUserContext }));
  app.use('/messes', createMessRoutes({ requireAuth, withUserContext }));
  app.use('/messes/:messId/plans', createPlanRoutes({ requireAuth, withUserContext }));
  app.use('/messes/:messId/menu', createMenuRoutes({ requireAuth, withUserContext }));
  app.use('/messes/:messId/tiffin-entries', createTiffinRoutes({ requireAuth, withUserContext }));
  app.use('/messes/:messId/bookings', createBookingRoutes({ requireAuth, withUserContext }));
  app.use('/messes/:messId/members', createMemberRoutes({ requireAuth, withUserContext }));
  const extras = createExtraRoutes({ requireAuth, withUserContext });
  app.use('/messes/:messId/extras', extras.catalogueRoutes);
  app.use('/messes/:messId/extra-charges', extras.chargeRoutes);
  const joins = createJoinRoutes({ requireAuth, withUserContext });
  app.use('/join-requests', joins.customerRoutes);
  app.use('/messes/:messId/join-requests', joins.ownerRoutes);

  app.use(notFound);
  app.use(errorHandler);
  return app;
}

module.exports = { createApp };
