'use strict';

// Real ES256 keys served by a local JWKS server. No Supabase and no network needed.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const express = require('express');
const { SignJWT, generateKeyPair, exportJWK } = require('jose');
const { createRequireAuth } = require('../services/auth');
const { errorHandler } = require('../src/errors');

const SUB = '11111111-2222-4333-8444-555555555555';
const servers = [];
let base, issuer, privateKey, otherKey, url;

const listen = (handler) =>
  new Promise((resolve) => {
    const server = http.createServer(handler).listen(0, '127.0.0.1', () => {
      servers.push(server);
      resolve(`http://127.0.0.1:${server.address().port}`);
    });
  });

async function appFor(supabaseUrl) {
  const app = express();
  app.get('/private', createRequireAuth(supabaseUrl), (req, res) => res.json({ userId: req.userId }));
  app.use(errorHandler);
  return `${await listen(app)}/private`;
}

before(async () => {
  const pair = await generateKeyPair('ES256');
  privateKey = pair.privateKey;
  otherKey = (await generateKeyPair('ES256')).privateKey;
  const jwk = { ...(await exportJWK(pair.publicKey)), kid: 'k1', alg: 'ES256', use: 'sig' };
  base = await listen((req, res) => {
    res.writeHead(req.url === '/auth/v1/.well-known/jwks.json' ? 200 : 404, {
      'Content-Type': 'application/json',
    });
    res.end(JSON.stringify({ keys: [jwk] }));
  });
  issuer = `${base}/auth/v1`;
  url = await appFor(base);
});

after(() => servers.forEach((s) => s.close()));

const now = () => Math.floor(Date.now() / 1000);

// A claim set to undefined is left out of the token.
function sign(claims = {}, { key = privateKey, alg = 'ES256', kid = 'k1' } = {}) {
  const payload = {
    iss: issuer, aud: 'authenticated', sub: SUB, role: 'authenticated', exp: now() + 900, ...claims,
  };
  return new SignJWT(JSON.parse(JSON.stringify(payload))).setProtectedHeader({ alg, kid }).sign(key);
}

const get = (authorization, target = url) =>
  fetch(target, { headers: authorization ? { Authorization: authorization } : {} });

test('valid token: userId is the sub claim', async () => {
  const res = await get(`Bearer ${await sign()}`);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { userId: SUB });
});

test('every bad or missing token gets the same 401', async () => {
  const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
  const good = await sign();
  const [h, , s] = good.split('.');
  const claims = { iss: issuer, aud: 'authenticated', sub: SUB, role: 'authenticated', exp: now() + 900 };
  const cases = {
    missing: undefined,
    'not bearer': `Basic ${good}`,
    garbage: 'Bearer abc.def.ghi',
    'alg none': `Bearer ${b64({ alg: 'none' })}.${b64(claims)}.x`,
    HS256: `Bearer ${await sign({}, { alg: 'HS256', key: new TextEncoder().encode('s'.repeat(32)) })}`,
    'wrong key': `Bearer ${await sign({}, { key: otherKey })}`,
    'unknown kid': `Bearer ${await sign({}, { kid: 'nope' })}`,
    'edited payload': `Bearer ${h}.${b64({ ...claims, sub: SUB.replace('1', '9') })}.${s}`,
    expired: `Bearer ${await sign({ exp: now() - 60 })}`,
    'no exp': `Bearer ${await sign({ exp: undefined })}`,
    'wrong issuer': `Bearer ${await sign({ iss: 'https://evil.test/auth/v1' })}`,
    'wrong audience': `Bearer ${await sign({ aud: 'anon' })}`,
    'wrong role': `Bearer ${await sign({ role: 'service_role' })}`,
    anonymous: `Bearer ${await sign({ is_anonymous: true })}`,
    'no sub': `Bearer ${await sign({ sub: undefined })}`,
    'sub not uuid': `Bearer ${await sign({ sub: 'admin' })}`,
  };
  for (const [name, header] of Object.entries(cases)) {
    const res = await get(header);
    assert.equal(res.status, 401, name);
    assert.deepEqual(await res.json(), { error: 'unauthorized' }, name);
    assert.equal(res.headers.get('www-authenticate'), 'Bearer', name);
  }
});

test('key server failure fails closed with 500, not 401', async (t) => {
  t.mock.method(console, 'error', () => {});
  const broken = await listen((req, res) => res.writeHead(503).end());
  const res = await get(`Bearer ${await sign({ iss: `${broken}/auth/v1` })}`, await appFor(broken));
  assert.equal(res.status, 500);
  assert.deepEqual(await res.json(), { error: 'internal_error' });
});
