'use strict';

// Live check of POST /messes and GET /messes/mine against the DEV project: node scripts/check-messes.js
// Each test user gets ONE permanent draft mess. The keys are fixed, so reruns replay it.
// Codes and tokens stay in memory and are never printed.
const assert = require('node:assert/strict');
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

  const pool = createPool(env, { max: 3 });
  const app = createApp(env, { withUserContext: createWithUserContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}/messes`;

  const call = async (path, token, { key, body } = {}) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    if (body) Object.assign(headers, { 'Content-Type': 'application/json', 'Idempotency-Key': key });
    const res = await fetch(url + path, {
      method: body ? 'POST' : 'GET',
      headers,
      body: body && JSON.stringify(body),
    });
    return { status: res.status, data: await res.json() };
  };
  const create = (token, key, name, extra) => call('', token, { key, body: { name, ...extra } });
  const mine = async (token) => {
    const res = await call('/mine', token);
    assert.equal(res.status, 200);
    return res.data.messes.map((m) => m.id);
  };

  try {
    assert.equal((await call('/mine')).status, 401);
    ok('no token gets 401');

    const a = await create(tokenA, 'live-check-a-v1', 'Live check A');
    const b = await create(tokenB, 'live-check-b-v1', 'Live check B');
    assert.equal(a.status, 201, `create A: ${a.data.error}`);
    assert.equal(b.status, 201, `create B: ${b.data.error}`);
    assert.notEqual(a.data.id, b.data.id);
    ok('A and B each have a draft mess');

    const again = await Promise.all([1, 2, 3].map(() => create(tokenA, 'live-check-a-v1', 'Live check A')));
    for (const r of again) assert.deepEqual([r.status, r.data.id], [201, a.data.id]);
    ok('parallel replays return the same mess');

    const conflict = await create(tokenA, 'live-check-a-v1', 'Another name');
    assert.deepEqual([conflict.status, conflict.data.error], [409, 'idempotency_key_conflict']);
    ok('same key with another name gets 409');

    assert.equal((await create(tokenA, 'live-check-a-v1', 'x', { userId: 'x' })).status, 400);
    ok('extra body key gets 400');

    const [listA, listB] = [await mine(tokenA), await mine(tokenB)];
    assert.ok(listA.includes(a.data.id) && !listA.includes(b.data.id));
    assert.ok(listB.includes(b.data.id) && !listB.includes(a.data.id));
    ok('A and B each see only their own mess');
    console.log('MESSES CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('MESSES CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
