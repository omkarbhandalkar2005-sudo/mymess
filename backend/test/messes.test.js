'use strict';

// Routing, validation and error mapping. The database is a fake.
// Replay, limit, isolation and parallel calls against real SQL are in messes.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const queries = require('../modules/messes/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const B = '99999999-2222-4333-8444-555555555555';
const KEY = 'key-12345678';
const MESS = { id: B, code: 'ABCDEF', name: 'Asha Mess', status: 'draft', createdAt: '2026-12-25T10:00:00.123456+00:00' };
const calls = [];
let harness, app, queryError, connectError;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      return { rows: sql === queries.createMess ? [{ mess: MESS }] : [] };
    },
  });
}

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
  for (const bearer of [undefined, 'abc.def.ghi']) {
    const post = await app.send('/messes', { bearer, method: 'POST' });
    const get = await app.send('/messes/mine', { bearer });
    assert.deepEqual([post.status, get.status], [401, 401]);
  }
  assert.equal(calls.length, 0);
});

test('create sends only the trimmed name and the key, as the token user', async () => {
  const res = await app.create(A, '  Asha Mess  ', KEY);
  assert.equal(res.status, 201);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(res.data, { ...MESS, createdAt: '2026-12-25T10:00:00.123Z' });
  assert.deepEqual(calls, [{ userId: A, sql: queries.createMess, params: ['Asha Mess', KEY] }]);
});

test('extra body keys, bad name or bad key: 400 and no database call', async () => {
  for (const extra of ['userId', 'messId', 'mess_id', 'status', 'code', 'ownerId']) {
    app = await harness.startApp(withUserContext);
    assert.equal((await app.create(A, 'x', KEY, { [extra]: B })).status, 400, extra);
  }
  app = await harness.startApp(withUserContext);
  for (const name of ['', '   ', 'x'.repeat(121), 'a\u0000b', 5, null, undefined]) {
    assert.equal((await app.create(A, name, KEY)).status, 400, String(name));
  }
  app = await harness.startApp(withUserContext);
  for (const key of [undefined, '', 'short', 'x'.repeat(201), 'tab\there-123', 'caf\u00e9-12345']) {
    assert.equal((await app.create(A, 'x', key)).status, 400, String(key));
  }
  const post = (path, headers, body) => app.send(path, { sub: A, method: 'POST', headers, body });
  const json = { 'Content-Type': 'application/json', 'Idempotency-Key': KEY };
  assert.equal((await post('/messes', { 'Idempotency-Key': KEY }, 'name=x')).status, 400);
  assert.equal((await post('/messes', json, '[]')).status, 400);
  assert.equal((await post(`/messes?userId=${B}`, json, '{"name":"x"}')).status, 400);
  assert.equal((await app.send(`/messes/mine?userId=${B}`, { sub: A })).status, 400);
  assert.equal(calls.length, 0);
});

test('a repeated Idempotency-Key header is refused', async () => {
  const bearer = await harness.token(A);
  const status = await new Promise((resolve, reject) => {
    const headers = { Authorization: `Bearer ${bearer}`, 'Content-Type': 'application/json', 'Idempotency-Key': [KEY, KEY] };
    http
      .request(`${app.url}/messes`, { method: 'POST', headers }, (res) => resolve(res.statusCode))
      .on('error', reject)
      .end('{"name":"x"}');
  });
  assert.equal(status, 400);
  assert.equal(calls.length, 0);
});

test('function errors map to safe responses; anything else is a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  const cases = [
    ['23514', 409, 'mess_limit_reached'],
    ['MM001', 409, 'idempotency_key_conflict'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
    ['23505', 500, 'internal_error'],
    ['42501', 500, 'internal_error'],
  ];
  for (const [code, status, error] of cases) {
    queryError = Object.assign(new Error('secret db detail'), { code });
    const res = await app.create(A, 'x', KEY);
    assert.deepEqual([res.status, res.data], [status, { error }], code);
  }
  queryError = undefined;
  connectError = Object.assign(new Error('role cannot log in'), { code: '28000' });
  assert.equal((await app.create(A, 'x', KEY)).status, 500);
});

test('list is scoped to the token user', async () => {
  const res = await app.mine(A);
  assert.deepEqual([res.status, res.data], [200, { messes: [] }]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.selectOwnedMesses, params: [A] }]);
});

test('create is rate limited per user', async () => {
  for (let i = 0; i < 10; i++) assert.equal((await app.create(A, 'x', KEY)).status, 201);
  assert.equal((await app.create(A, 'x', KEY)).status, 429);
  assert.equal((await app.create(B, 'x', KEY)).status, 201); // same IP, other user
});
