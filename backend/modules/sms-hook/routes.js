'use strict';

const express = require('express');
const { createSendSmsHandler } = require('./controller');

function createSmsHookRoutes({ key, smsProvider }) {
  const router = express.Router();
  // Raw bytes: the signature covers the body exactly as sent. 20kb is the Supabase hook limit.
  router.post(
    '/',
    express.raw({ type: 'application/json', limit: '20kb', inflate: false }),
    createSendSmsHandler({ key, smsProvider })
  );
  return router;
}

module.exports = { createSmsHookRoutes };
