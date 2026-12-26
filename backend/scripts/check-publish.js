'use strict';

// Live check of POST /messes/:messId/publish against the DEV project: node scripts/check-publish.js
// PERMANENT: publishes test user A's "Live check A" mess. There is no unpublish.
// A needs a confirmed email in auth.users (see the SQL printed on failure).
// The keys are fixed, so reruns replay them. Codes and tokens stay in memory and are never printed.
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const readline = require('node:readline');
const { Writable } = require('node:stream');
const { loadEnv } = require('../src/env');
const { createApp } = require('../src/app');
const { createPool, createWithUserContext } = require('../services/db');

try {
  process.loadEnvFile();
} catch (err) {
  if (err.code !== 'ENOENT') throw err;
}

const ok = (text) => console.log(`ok - ${text}`);

// Typed text is not echoed.
function askHidden(question) {
  process.stdout.write(question);
  const silent = new Writable({ write: (chunk, encoding, done) => done() });
  const rl = readline.createInterface({ input: process.stdin, output: silent, terminal: true });
  return new Promise((resolve) => {
    rl.question('', (answer) => {
      rl.close();
      process.stdout.write('\n');
      resolve(answer.trim());
    });
  });
}

async function signIn(supabaseUrl, apikey, phone, code) {
  const post = (path, body) =>
    fetch(`${supabaseUrl}/auth/v1/${path}`, {
      method: 'POST',
      headers: { apikey, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
  const sent = await post('otp', { phone });
  if (!sent.ok) throw new Error(`OTP request failed with status ${sent.status}`);
  const verified = await post('verify', { type: 'sms', phone, token: code });
  if (!verified.ok) throw new Error(`OTP verify failed with status ${verified.status}`);
  return (await verified.json()).access_token;
}

async function main() {
  const env = loadEnv(process.env);
  if (env.NODE_ENV !== 'development') throw new Error('Run only with NODE_ENV=development');

  const apikey = await askHidden('Publishable key (sb_publishable_..., not the secret key): ');
  if (!apikey.startsWith('sb_publishable_')) throw new Error('Only a publishable key is accepted');
  const codeA = await askHidden('Test code for 910000000001: ');
  const codeB = await askHidden('Test code for 910000000002: ');

  const tokenA = await signIn(env.SUPABASE_URL, apikey, '910000000001', codeA);
  const tokenB = await signIn(env.SUPABASE_URL, apikey, '910000000002', codeB);
  ok('both test users signed in');

  // Asked before B tries to publish: with a confirmed email that call would publish B's mess.
  const me = await fetch(`${env.SUPABASE_URL}/auth/v1/user`, {
    headers: { apikey, Authorization: `Bearer ${tokenB}` },
  });
  assert.equal(me.status, 200, 'could not read user B');
  const bConfirmed = Boolean((await me.json()).email_confirmed_at);

  const pool = createPool(env, { max: 3 });
  const app = createApp(env, { withUserContext: createWithUserContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}/messes`;

  const call = async (path, token, { method = 'GET', key, body } = {}) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    if (key) headers['Idempotency-Key'] = key;
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url + path, { method, headers, body: body && JSON.stringify(body) });
    return { status: res.status, data: await res.json() };
  };
  const ownMess = async (token, key, name) => {
    const res = await call('', token, { method: 'POST', key, body: { name } });
    assert.equal(res.status, 201, `create mess: ${res.data.error}`);
    return res.data.id;
  };
  const publish = (token, messId, key = 'live-publish-a-v1', body) =>
    call(`/${messId}/publish`, token, { method: 'POST', key, body });

  try {
    const messA = await ownMess(tokenA, 'live-check-a-v1', 'Live check A');
    const messB = await ownMess(tokenB, 'live-check-b-v1', 'Live check B');

    assert.equal((await publish(undefined, messA)).status, 401);
    ok('no token gets 401');

    assert.equal((await publish(tokenA, messA, null)).status, 400);
    assert.equal((await publish(tokenA, messA, 'live-publish-a-v1', { status: 'published' })).status, 400);
    ok('missing key and extra body get 400');

    for (const res of [await publish(tokenB, messA), await publish(tokenB, randomUUID())]) {
      assert.deepEqual([res.status, res.data.error], [404, 'not_found']);
    }
    ok('owner B gets 404 for A');

    if (bConfirmed) {
      console.log('skip - B has a confirmed email, so email_not_confirmed is not checked');
    } else {
      const refused = await publish(tokenB, messB, 'live-publish-b-v1');
      assert.deepEqual([refused.status, refused.data.error], [409, 'email_not_confirmed']);
      ok('owner without a confirmed email gets 409');
    }

    const [first, second] = await Promise.all([publish(tokenA, messA), publish(tokenA, messA, 'live-publish-a-v2')]);
    if (first.data.error === 'email_not_confirmed') {
      console.log('Run this once in the SQL Editor of mymess-dev, then run the check again:');
      console.log(
        "UPDATE auth.users SET email = 'owner-a@example.com', email_confirmed_at = now() WHERE phone = '910000000001' AND email_confirmed_at IS NULL;"
      );
    }
    assert.deepEqual([first.status, second.status], [200, 200], `publish: ${first.data.error || second.data.error}`);
    assert.equal(first.data.status, 'published');
    assert.deepEqual(second.data, first.data);
    ok('parallel publishes give one published mess');

    const replay = await publish(tokenA, messA);
    assert.deepEqual([replay.status, replay.data], [200, first.data]);
    ok('replay returns the same response');

    const mine = await call('/mine', tokenA);
    assert.equal(mine.data.messes.find((m) => m.id === messA)?.status, 'published');
    ok('owner A sees the published mess');
    console.log('PUBLISH CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('PUBLISH CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
