'use strict';

// Live A vs B check of /auth/me against the DEV project: npm run test:me
// Signs in the two Supabase test numbers. Changes only their display_name.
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

  const pool = createPool(env, { max: 1 }); // one connection: a context leak would show
  const app = createApp(env, { withUserContext: createWithUserContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}/auth/me`;

  const call = async (token, body) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url, {
      method: body ? 'PATCH' : 'GET',
      headers,
      body: body && JSON.stringify(body),
    });
    return { status: res.status, data: await res.json() };
  };
  const me = async (token) => {
    const res = await call(token);
    assert.equal(res.status, 200);
    return res.data;
  };

  try {
    assert.equal((await call()).status, 401);
    ok('no token gets 401');

    const a = await me(tokenA);
    const b = await me(tokenB);
    assert.notEqual(a.user.id, b.user.id);
    ok('A and B read their own, different profiles');

    const stamp = Date.now();
    assert.equal((await call(tokenA, { displayName: `Test A ${stamp}` })).status, 200);
    assert.equal((await me(tokenA)).user.displayName, `Test A ${stamp}`);
    assert.equal((await me(tokenB)).user.displayName, b.user.displayName);
    ok('A updates A; B is unchanged');

    assert.equal((await call(tokenB, { displayName: `Test B ${stamp}` })).status, 200);
    assert.equal((await me(tokenA)).user.displayName, `Test A ${stamp}`);
    assert.equal((await me(tokenB)).user.displayName, `Test B ${stamp}`);
    ok('B updates B; A is unchanged');

    assert.equal((await call(tokenB, { displayName: 'x', userId: a.user.id })).status, 400);
    assert.equal((await me(tokenA)).user.displayName, `Test A ${stamp}`);
    ok('B cannot name A as the target');
    console.log('ME CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('ME CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
