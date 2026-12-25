'use strict';

// M1 end-to-end negative checks: the real app, local keys, a database stub that only counts calls.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { createHmac, randomBytes } = require('node:crypto');
const { gzipSync } = require('node:zlib');
const { SignJWT, generateKeyPair, exportJWK } = require('jose');
const { createApp } = require('../src/app');

const A = '11111111-2222-4333-8444-555555555555';
const B = '99999999-2222-4333-8444-555555555555';
const MARKER = 's3cret-marker';
const OTP = '482913';
const PHONE = '910000000001';
const key = randomBytes(32);
const servers = [];
const logged = [];
const dbCalls = [];
const sent = [];
let env, url, issuer, privateKey, publicJwk, dbError;

const listen = (handler) =>
  new Promise((resolve) => {
    const server = http.createServer(handler).listen(0, '127.0.0.1', () => {
      servers.push(server);
      resolve(`http://127.0.0.1:${server.address().port}`);
    });
  });

async function withUserContext(userId, fn) {
  if (dbError) throw dbError;
  return fn({
    async query(sql, params) {
      dbCalls.push({ userId, params });
      return { rows: [{ displayName: 'Asha' }] };
    },
  });
}

before(async () => {
  for (const method of ['log', 'warn', 'error']) {
    console[method] = (...args) => logged.push(args.map(String).join(' '));
  }
  const pair = await generateKeyPair('ES256');
  privateKey = pair.privateKey;
  publicJwk = { ...(await exportJWK(pair.publicKey)), kid: 'k1', alg: 'ES256', use: 'sig' };
  const supabase = await listen((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ keys: [publicJwk] }));
  });
  issuer = `${supabase}/auth/v1`;
  env = { SUPABASE_URL: supabase, CORS_ORIGINS: [], TRUST_PROXY: 0, SMS_HOOK_KEY: key };
});

// A new app for every test, so the 100 per minute rate limit never interferes.
beforeEach(async () => {
  logged.length = dbCalls.length = sent.length = 0;
  dbError = undefined;
  const smsProvider = { send: async (message) => void sent.push(message) };
  url = await listen(createApp(env, { withUserContext, smsProvider }));
});

after(() =>
  servers.forEach((s) => {
    s.closeAllConnections();
    s.close();
  })
);

const now = () => Math.floor(Date.now() / 1000);
const claims = (extra) => ({
  iss: issuer, aud: 'authenticated', sub: A, role: 'authenticated', exp: now() + 900, ...extra,
});
const sign = (extra, { alg = 'ES256', signingKey = privateKey } = {}) =>
  new SignJWT(claims(extra)).setProtectedHeader({ alg, kid: 'k1' }).sign(signingKey);
const b64 = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');

async function request(path, { method = 'GET', token, headers = {}, body } = {}) {
  const res = await fetch(url + path, {
    method,
    headers: { ...(token && { Authorization: `Bearer ${token}` }), ...headers },
    body,
  });
  const text = await res.text();
  return { status: res.status, headers: res.headers, text };
}

const json = { 'Content-Type': 'application/json' };
const patchMe = (token, body, { headers = json, query = '' } = {}) =>
  request(`/auth/me${query}`, { method: 'PATCH', token, headers, body });

function assertError(res, status, error, name) {
  assert.equal(res.status, status, name);
  assert.deepEqual(JSON.parse(res.text), { error }, name);
}

test('no, wrong-alg, tampered or expired token: GET and PATCH give 401, no database call', async () => {
  const good = await sign();
  const [header, , signature] = good.split('.');
  const rsa = (await generateKeyPair('RS256')).privateKey;
  // Algorithm confusion: the public key used as an HMAC secret.
  const hmac = new TextEncoder().encode(JSON.stringify(publicJwk));
  const tokens = {
    missing: undefined,
    'alg none': `${b64({ alg: 'none' })}.${b64(claims())}.x`,
    RS256: await sign({}, { alg: 'RS256', signingKey: rsa }),
    'HS256 with public key': await sign({}, { alg: 'HS256', signingKey: hmac }),
    'tampered sub': `${header}.${b64(claims({ sub: B }))}.${signature}`,
    expired: await sign({ exp: now() - 60 }),
    'not yet valid': await sign({ nbf: now() + 300 }),
  };
  for (const [name, token] of Object.entries(tokens)) {
    for (const res of [await request('/auth/me', { token }), await patchMe(token, '{"displayName":"x"}')]) {
      assertError(res, 401, 'unauthorized', name);
      assert.equal(res.headers.get('cache-control'), 'no-store', name);
    }
  }
  // A token is accepted only in the Authorization header.
  assertError(await request(`/auth/me?access_token=${good}`), 401, 'unauthorized', 'query token');
  assert.equal(dbCalls.length, 0);
});

test('a client cannot choose another user by body, query, path, header or claim', async () => {
  const token = await sign();
  for (const body of [
    { displayName: 'x', userId: B },
    { displayName: 'x', user_id: B },
    { displayName: 'x', id: B },
    { user: { id: B }, displayName: 'x' },
  ]) {
    assertError(await patchMe(token, JSON.stringify(body)), 400, 'bad_request', JSON.stringify(body));
  }
  for (const query of [`?user_id=${B}`, `?id=${B}`]) {
    assertError(await request(`/auth/me${query}`, { token }), 400, 'bad_request', query);
    assertError(await patchMe(token, '{"displayName":"x"}', { query }), 400, 'bad_request', query);
  }
  assertError(await request(`/auth/me/${B}`, { token }), 404, 'not_found', 'path');
  assert.equal(dbCalls.length, 0);

  // Extra headers and user_metadata are ignored: the database still sees only the sub claim.
  const withMetadata = await sign({ user_metadata: { sub: B, role: 'owner' } });
  const res = await request('/auth/me', { token: withMetadata, headers: { 'X-User-Id': B } });
  assert.equal(res.status, 200);
  assert.ok(dbCalls.length > 0);
  for (const call of dbCalls) assert.deepEqual([call.userId, call.params], [A, [A]]);
});

test('PATCH with a wrong Content-Type, charset or encoding changes nothing', async () => {
  const token = await sign();
  const body = '{"displayName":"x"}';
  for (const type of ['text/plain', 'application/x-www-form-urlencoded', 'multipart/form-data']) {
    assertError(await patchMe(token, body, { headers: { 'Content-Type': type } }), 400, 'bad_request', type);
  }
  for (const headers of [
    { 'Content-Type': 'application/json; charset=latin1' },
    { ...json, 'Content-Encoding': 'compress' },
  ]) {
    assertError(await patchMe(token, body, { headers }), 415, 'unsupported_media_type');
  }
  assert.equal(dbCalls.length, 0);
});

test('oversized JSON is refused, also when it arrives compressed', async () => {
  const token = await sign();
  const big = JSON.stringify({ displayName: 'x'.repeat(20_000) });
  assertError(await patchMe(token, big), 413, 'payload_too_large', 'plain');
  const headers = { ...json, 'Content-Encoding': 'gzip' };
  assertError(await patchMe(token, gzipSync(big), { headers }), 413, 'payload_too_large', 'gzip');
  assert.equal(dbCalls.length, 0);
});

const smsBody = JSON.stringify({ user: { phone: PHONE }, sms: { otp: OTP } });

function signed(payload, { id = 'msg_1', timestamp = now() } = {}) {
  const signature = createHmac('sha256', key).update(`${id}.${timestamp}.${payload}`).digest('base64');
  return {
    ...json,
    'webhook-id': id,
    'webhook-timestamp': String(timestamp),
    'webhook-signature': `v1,${signature}`,
  };
}

const hook = (headers, body = smsBody) => request('/hooks/send-sms', { method: 'POST', headers, body });

test('SMS hook: unsigned, stale, reused-signature and wrong-type requests send nothing', async () => {
  const old = now() - 301;
  const cases = {
    unsigned: json,
    stale: signed(smsBody, { timestamp: old }),
    'old signature with a new timestamp': {
      ...signed(smsBody, { timestamp: old }), 'webhook-timestamp': String(now()),
    },
    'signature reused with a new id': { ...signed(smsBody), 'webhook-id': 'msg_2' },
    'wrong content type': { ...signed(smsBody), 'Content-Type': 'text/plain' },
  };
  for (const [name, headers] of Object.entries(cases)) {
    const res = await hook(headers);
    assert.equal(res.status, 401, name);
    assert.deepEqual(JSON.parse(res.text), { error: { http_code: 401, message: 'invalid_signature' } }, name);
    assert.doesNotMatch(res.text, new RegExp(`${OTP}|${PHONE}`), name);
  }
  const compressed = { ...signed(smsBody), 'Content-Encoding': 'gzip' };
  assertError(await hook(compressed, gzipSync(smsBody)), 415, 'unsupported_media_type', 'gzip');
  assert.equal(sent.length, 0);
  assert.doesNotMatch(logged.join('\n'), new RegExp(`${OTP}|${PHONE}`));
});

test('unknown routes and methods give a plain 404', async () => {
  const token = await sign();
  for (const [method, path] of [
    ['GET', '/'],
    ['GET', '/.env'],
    ['GET', '/auth'],
    ['POST', '/auth/me'],
    ['DELETE', '/auth/me'],
    ['GET', '/hooks/send-sms'],
  ]) {
    const res = await request(path, { method, token });
    assertError(res, 404, 'not_found', `${method} ${path}`);
    assert.equal(res.headers.get('x-powered-by'), null);
  }
  assert.equal(dbCalls.length, 0);
});

test('errors never return a stack, path or input, and client errors are not logged', async () => {
  const token = await sign();
  const broken = `{"displayName":"${MARKER}", "otp":"${OTP}"`;
  const res = await patchMe(token, broken);
  assertError(res, 400, 'bad_request');
  assert.equal(logged.length, 0);

  // A server error is logged for us, but the client gets a fixed message.
  dbError = new Error(`password=${MARKER}`);
  const failed = await request('/auth/me', { token });
  assertError(failed, 500, 'internal_error');
  assert.doesNotMatch(res.text + failed.text, new RegExp(`${MARKER}|${OTP}|stack|node_modules`));
  assert.equal(logged.length, 1);
  assert.doesNotMatch(logged[0], new RegExp(token));
});
