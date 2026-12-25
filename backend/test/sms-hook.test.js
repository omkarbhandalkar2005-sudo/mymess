'use strict';

// Locally signed requests against the real app. No Supabase, no SMS, no database.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { createHmac, randomBytes } = require('node:crypto');
const { createApp } = require('../src/app');
const { createSmsProvider } = require('../services/sms');
const { createFakeProvider } = require('../services/sms/fake');

const key = randomBytes(32);
const sent = [];
const smsProvider = { send: async (message) => void sent.push(message) };
let server, url;

const body = JSON.stringify({ user: { id: 'x', phone: '910000000001' }, sms: { otp: '123456' } });
const now = () => Math.floor(Date.now() / 1000);

function signed(payload, { timestamp = now(), secret = key } = {}) {
  const signature = createHmac('sha256', secret).update(`msg_1.${timestamp}.${payload}`).digest('base64');
  return {
    'content-type': 'application/json',
    'webhook-id': 'msg_1',
    'webhook-timestamp': String(timestamp),
    'webhook-signature': `v1,${signature}`,
  };
}

const post = (payload, headers = signed(payload)) => fetch(url, { method: 'POST', headers, body: payload });

async function expectError(res, code, message) {
  assert.equal(res.status, code);
  assert.match(res.headers.get('content-type'), /application\/json/);
  assert.deepEqual(await res.json(), { error: { http_code: code, message } });
  assert.equal(sent.length, 0);
}

before(async () => {
  const env = { SUPABASE_URL: 'http://127.0.0.1:1', CORS_ORIGINS: [], TRUST_PROXY: 0, SMS_HOOK_KEY: key };
  const app = createApp(env, { withUserContext: null, smsProvider });
  server = await new Promise((resolve) => {
    const s = http.createServer(app).listen(0, '127.0.0.1', () => resolve(s));
  });
  url = `http://127.0.0.1:${server.address().port}/hooks/send-sms`;
});
after(() => server.close());
beforeEach(() => (sent.length = 0));

test('a valid signed request reaches the provider once', async () => {
  const headers = signed(body);
  headers['webhook-signature'] = `v1,${randomBytes(32).toString('base64')} ${headers['webhook-signature']}`;
  const res = await post(body, headers);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), {});
  assert.deepEqual(sent, [{ phone: '910000000001', otp: '123456' }]);
});

test('bad signature, wrong secret and modified body get 401', async () => {
  await expectError(await post(body, signed(body, { secret: randomBytes(32) })), 401, 'invalid_signature');
  await expectError(await post(body.replace('123456', '654321'), signed(body)), 401, 'invalid_signature');
  for (const value of ['v1,abc', 'v2,abc', 'garbage']) {
    await expectError(await post(body, { ...signed(body), 'webhook-signature': value }), 401, 'invalid_signature');
  }
  // The signature is checked before the body is parsed.
  await expectError(await post('{bad', signed(body)), 401, 'invalid_signature');
});

test('stale, future and non-numeric timestamps get 401', async () => {
  for (const timestamp of [now() - 400, now() + 400, 'abc']) {
    await expectError(await post(body, signed(body, { timestamp })), 401, 'invalid_signature');
  }
});

test('each missing header gets 401', async () => {
  for (const name of ['webhook-id', 'webhook-timestamp', 'webhook-signature', 'content-type']) {
    const headers = signed(body);
    delete headers[name];
    await expectError(await post(Buffer.from(body), headers), 401, 'invalid_signature');
  }
});

test('a signed but malformed payload gets 400', async () => {
  const bad = [
    '{bad',
    '[]',
    'null',
    '{}',
    JSON.stringify({ user: { phone: '910000000001' } }),
    JSON.stringify({ user: { phone: 'abc' }, sms: { otp: '123456' } }),
    JSON.stringify({ user: { phone: '910000000001' }, sms: { otp: 123456 } }),
  ];
  for (const payload of bad) await expectError(await post(payload), 400, 'invalid_payload');
});

test('a body over 20kb is refused', async () => {
  const res = await post('a'.repeat(21_000));
  assert.equal(res.status, 413);
  assert.equal(sent.length, 0);
});

test('a provider failure is a plain 500 and logs no code or phone', async (t) => {
  const logged = [];
  t.mock.method(console, 'error', (...args) => logged.push(args.join(' ')));
  t.mock.method(smsProvider, 'send', async () => {
    throw new Error('rejected 910000000001 123456');
  });
  await expectError(await post(body), 500, 'sms_send_failed');
  assert.doesNotMatch(logged.join(), /123456|910000000001/);
});

test('fake provider logs neither the code nor the full phone', async () => {
  const logged = [];
  await createFakeProvider((line) => logged.push(line)).send({ phone: '910000000001', otp: '123456' });
  assert.equal(logged.length, 1);
  assert.doesNotMatch(logged[0], /123456|910000000001/);
});

test('unknown provider, and fake in production, are refused', () => {
  assert.throws(() => createSmsProvider({ SMS_PROVIDER: 'nope', NODE_ENV: 'development' }), /Unknown/);
  assert.throws(() => createSmsProvider({ SMS_PROVIDER: 'fake', NODE_ENV: 'production' }), /production/);
});
