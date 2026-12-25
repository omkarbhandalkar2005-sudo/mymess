'use strict';

// Real app and token checks with local keys; the database is a fake that records queries.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { SignJWT, generateKeyPair, exportJWK } = require('jose');
const { createApp } = require('../src/app');
const queries = require('../modules/auth/queries');

const A = '11111111-2222-4333-8444-555555555555';
const B = '99999999-2222-4333-8444-555555555555';
const servers = [];
const calls = [];
const profiles = new Map([[A, 'Asha'], [B, 'Bala']]);
let url, issuer, privateKey;

const listen = (handler) =>
  new Promise((resolve) => {
    const server = http.createServer(handler).listen(0, '127.0.0.1', () => {
      servers.push(server);
      resolve(`http://127.0.0.1:${server.address().port}`);
    });
  });

async function withUserContext(userId, fn) {
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      const id = params[0];
      if (sql === queries.updateDisplayName && profiles.has(id)) profiles.set(id, params[1]);
      if (sql === queries.selectProfile || sql === queries.updateDisplayName) {
        return { rows: profiles.has(id) ? [{ displayName: profiles.get(id) }] : [] };
      }
      return { rows: [] };
    },
  });
}

before(async () => {
  const pair = await generateKeyPair('ES256');
  privateKey = pair.privateKey;
  const jwk = { ...(await exportJWK(pair.publicKey)), kid: 'k1', alg: 'ES256', use: 'sig' };
  const supabase = await listen((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ keys: [jwk] }));
  });
  issuer = `${supabase}/auth/v1`;
  const env = { SUPABASE_URL: supabase, CORS_ORIGINS: ['http://allowed.test'], TRUST_PROXY: 0 };
  url = `${await listen(createApp(env, { withUserContext }))}/auth/me`;
});

after(() => servers.forEach((s) => s.close()));

const token = (sub) =>
  new SignJWT({ role: 'authenticated' })
    .setProtectedHeader({ alg: 'ES256', kid: 'k1' })
    .setIssuer(issuer)
    .setAudience('authenticated')
    .setSubject(sub)
    .setExpirationTime('5m')
    .sign(privateKey);

async function call(sub, { method = 'GET', body, query = '' } = {}) {
  const headers = sub ? { Authorization: `Bearer ${await token(sub)}` } : {};
  if (body !== undefined) headers['Content-Type'] = 'application/json';
  return fetch(url + query, { method, headers, body });
}

const patch = (sub, data) => call(sub, { method: 'PATCH', body: JSON.stringify(data) });

test('no token: 401 and no database query', async () => {
  calls.length = 0;
  assert.equal((await call()).status, 401);
  assert.equal((await patch(undefined, { displayName: 'x' })).status, 401);
  assert.equal(calls.length, 0);
});

test('each user gets only their own data, scoped by the token id', async () => {
  calls.length = 0;
  const res = await call(A);
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await res.json(), {
    user: { id: A, displayName: 'Asha' },
    ownedMesses: [],
    memberships: [],
  });
  assert.equal(calls.length, 3);
  for (const c of calls) assert.deepEqual([c.userId, c.params], [A, [A]]);
});

test('update trims the name and changes only the caller', async () => {
  const res = await patch(A, { displayName: '  Asha Patil  ' });
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { user: { id: A, displayName: 'Asha Patil' } });
  assert.equal(profiles.get(B), 'Bala');
  assert.equal((await patch(A, { displayName: '😀'.repeat(100) })).status, 200);
});

test('unknown, malformed or client-chosen identity input is refused before the database', async () => {
  calls.length = 0;
  const bad = [
    {},
    { displayName: '' },
    { displayName: '   ' },
    { displayName: 'x'.repeat(101) },
    { displayName: 'a\u0000b' },
    { displayName: 5 },
    { displayName: null },
    { displayName: 'ok', userId: B },
    { displayName: 'ok', role: 'owner' },
    [],
  ];
  for (const data of bad) assert.equal((await patch(A, data)).status, 400, JSON.stringify(data));
  assert.equal((await call(A, { method: 'PATCH' })).status, 400);
  assert.equal((await call(A, { query: `?userId=${B}` })).status, 400);
  assert.equal(calls.length, 0);
});

test('a token for a user with no profile gets 404', async () => {
  const gone = '00000000-2222-4333-8444-555555555555';
  assert.equal((await call(gone)).status, 404);
  assert.equal((await patch(gone, { displayName: 'x' })).status, 404);
});

test('a database error is a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  t.mock.method(profiles, 'has', () => {
    throw new Error('db secret detail');
  });
  const res = await call(A);
  assert.equal(res.status, 500);
  assert.deepEqual(await res.json(), { error: 'internal_error' });
});
