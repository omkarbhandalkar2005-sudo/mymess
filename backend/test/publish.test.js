'use strict';

// Routing, validation and error mapping for publish. The database is a fake.
// Replay, isolation and parallel calls against real SQL are in publish.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const http = require('node:http');
const assert = require('node:assert/strict');
const queries = require('../modules/messes/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const KEY = 'key-12345678';
const PATH = `/messes/${M}/publish`;
const ROW = { id: M, code: 'ABC123', name: 'Mess', status: 'published', publishedAt: '2026-12-26T10:00:00.123456+00:00' };
const calls = [];
let harness, app, queryError, connectError;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      return { rows: [{ mess: ROW }] };
    },
  });
}

const publish = ({ path = PATH, key = KEY, sub = A, headers = {}, body } = {}) =>
  app.send(path, {
    sub,
    method: 'POST',
    headers: { ...(key !== null && { 'Idempotency-Key': key }), ...headers },
    body,
  });
const json = (body) => ({ body: JSON.stringify(body), headers: { 'Content-Type': 'application/json' } });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token or a bad token: 401 and no database call', async () => {
  assert.equal((await publish({ sub: null })).status, 401);
  assert.equal((await publish({ sub: null, headers: { Authorization: 'Bearer a.b.c' } })).status, 401);
  assert.equal(calls.length, 0);
});

test('publishes as the token user and returns the mess', async () => {
  for (const extra of [{}, json({})]) {
    const res = await publish(extra);
    assert.deepEqual([res.status, res.data], [200, { ...ROW, publishedAt: '2026-12-26T10:00:00.123Z' }]);
    assert.equal(res.headers.get('cache-control'), 'no-store');
  }
  assert.deepEqual(calls[0], { userId: A, sql: queries.publishMess, params: [M, KEY] });
});

test('a bad key, body or query is 400 with no database call', async () => {
  for (const extra of [
    { key: null },
    { key: 'short' },
    { key: 'x'.repeat(201) },
    json({ status: 'published' }),
    json({ userId: A }),
    json([]),
    { path: `${PATH}?x=1` },
  ]) {
    const res = await publish(extra);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], JSON.stringify(extra));
  }
  assert.equal(calls.length, 0);
});

test('a repeated Idempotency-Key header is 400', async () => {
  const bearer = await harness.token(A);
  const status = await new Promise((resolve, reject) => {
    const req = http.request(app.url + PATH, { method: 'POST' }, (res) => {
      res.resume();
      resolve(res.statusCode);
    });
    req.on('error', reject);
    req.setHeader('Authorization', `Bearer ${bearer}`);
    req.setHeader('Idempotency-Key', [KEY, KEY]);
    req.end();
  });
  assert.equal(status, 400);
  assert.equal(calls.length, 0);
});

test('a malformed mess id is 404 with no database call', async () => {
  const res = await publish({ path: '/messes/not-a-uuid/publish' });
  assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }]);
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  for (const [code, status, error] of [
    ['P0002', 404, 'not_found'],
    ['MM002', 409, 'mess_archived'],
    ['MM013', 409, 'email_not_confirmed'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
  ]) {
    queryError = pgError(code);
    const res = await publish();
    assert.deepEqual([res.status, res.data], [status, { error }], code);
  }
});

test('other failures are a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const failure of [
    () => (queryError = pgError('XX000')),
    () => (connectError = pgError('28000')), // a login failure, not a user error
  ]) {
    queryError = connectError = undefined;
    failure();
    const res = await publish();
    assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
  }
});

test('31st publish in the window is 429 and does not use the create limit', async () => {
  for (let i = 0; i < 30; i++) assert.equal((await publish()).status, 200);
  const res = await publish();
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
  assert.notEqual((await app.create(A, 'Mess', KEY)).status, 429);
});
