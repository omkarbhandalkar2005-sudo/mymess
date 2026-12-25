'use strict';

const { loadEnv } = require('./src/env');
const { createApp } = require('./src/app');
const { createPool, createWithUserContext } = require('./services/db');
const { createSmsProvider } = require('./services/sms');

process.on('unhandledRejection', (err) => {
  console.error('unhandledRejection:', err);
  process.exit(1);
});
process.on('uncaughtException', (err) => {
  console.error('uncaughtException:', err);
  process.exit(1);
});

// Local runs read ./.env if present. Variables already set in the environment win.
try {
  process.loadEnvFile();
} catch (err) {
  if (err.code !== 'ENOENT') throw err;
}

const env = loadEnv(process.env);
// The pool connects on the first query, not at startup.
const withUserContext = createWithUserContext(createPool(env));
const smsProvider = createSmsProvider(env);
const server = createApp(env, { withUserContext, smsProvider }).listen(env.PORT, (err) => {
  if (err) {
    console.error('Cannot start server:', err.code || err.message);
    process.exit(1);
  }
  console.log(`Listening on port ${server.address().port} (${env.NODE_ENV})`);
});
