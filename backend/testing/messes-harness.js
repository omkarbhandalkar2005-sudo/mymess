'use strict';

// Real app and token checks with local keys. Shared by the two /messes test files.
const http = require('node:http');
const { SignJWT, generateKeyPair, exportJWK } = require('jose');
const { createApp } = require('../src/app');

async function createHarness() {
  const servers = [];
  const listen = (handler) =>
    new Promise((resolve) => {
      const server = http.createServer(handler).listen(0, '127.0.0.1', () => {
        servers.push(server);
        resolve(`http://127.0.0.1:${server.address().port}`);
      });
    });
  const { privateKey, publicKey } = await generateKeyPair('ES256');
  const jwk = { ...(await exportJWK(publicKey)), kid: 'k1', alg: 'ES256', use: 'sig' };
  const supabase = await listen((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ keys: [jwk] }));
  });
  const env = { SUPABASE_URL: supabase, CORS_ORIGINS: [], TRUST_PROXY: 0 };

  const token = (sub) =>
    new SignJWT({ role: 'authenticated' })
      .setProtectedHeader({ alg: 'ES256', kid: 'k1' })
      .setIssuer(`${supabase}/auth/v1`)
      .setAudience('authenticated')
      .setSubject(sub)
      .setExpirationTime('5m')
      .sign(privateKey);

  // A new app each time, so rate limits never carry over between tests.
  async function startApp(withUserContext, envOverrides = {}) {
    const url = await listen(createApp({ ...env, ...envOverrides }, { withUserContext }));

    async function send(path, { sub, bearer, method = 'GET', headers = {}, body } = {}) {
      const auth = bearer || (sub && (await token(sub)));
      const res = await fetch(url + path, {
        method,
        headers: { ...(auth && { Authorization: `Bearer ${auth}` }), ...headers },
        body,
      });
      return { status: res.status, headers: res.headers, data: await res.json() };
    }

    const create = (sub, name, key, extra = {}) =>
      send('/messes', {
        sub,
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...(key !== undefined && { 'Idempotency-Key': key }) },
        body: JSON.stringify({ name, ...extra }),
      });
    const mine = (sub) => send('/messes/mine', { sub });
    return { url, send, create, mine };
  }

  const close = () =>
    servers.forEach((s) => {
      s.closeAllConnections();
      s.close();
    });
  return { startApp, token, close };
}

module.exports = { createHarness };
