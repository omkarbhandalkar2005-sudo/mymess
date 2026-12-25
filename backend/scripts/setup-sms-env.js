'use strict';

// Adds the two SMS variables to the local ./.env if missing: npm run setup:sms
// Never prints values. The generated secret is for local development only.
const fs = require('node:fs');
const { randomBytes } = require('node:crypto');
const { parseEnv } = require('node:util');

const text = fs.readFileSync('.env', 'utf8');
const current = parseEnv(text.replace(/^\uFEFF/, ''));
if (current.NODE_ENV !== 'development') {
  console.error('Refused: .env must have NODE_ENV=development');
  process.exit(1);
}

const wanted = {
  SMS_PROVIDER: 'fake',
  SMS_HOOK_SECRET: `v1,whsec_${randomBytes(32).toString('base64')}`,
};
const missing = Object.keys(wanted).filter((name) => current[name] === undefined);
if (missing.length) {
  const lines = missing.map((name) => `${name}=${wanted[name]}\n`).join('');
  fs.appendFileSync('.env', (text.endsWith('\n') ? '' : '\n') + lines);
}
console.log(missing.length ? `Added: ${missing.join(', ')}` : 'Nothing to add');
