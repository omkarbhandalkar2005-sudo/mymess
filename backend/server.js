'use strict';

const { loadEnv } = require('./src/env');
const { createApp } = require('./src/app');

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
const server = createApp(env).listen(env.PORT, (err) => {
  if (err) {
    console.error('Cannot start server:', err.code || err.message);
    process.exit(1);
  }
  console.log(`Listening on port ${server.address().port} (${env.NODE_ENV})`);
});
