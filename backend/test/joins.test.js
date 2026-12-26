'use strict';

// Routing, validation and error mapping for join requests. The database is a fake.
// Isolation, replay and parallel calls against real SQL are in joins.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const http = require('node:http');
const assert = require('node:assert/strict');
const queries = require('../modules/joins/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const R = '88888888-2222-4333-8444-555555555555';
const KEY = 'key-12345678';
const AT = '2026-12-26T10:00:00.123456+00:00';
const ISO = '2026-12-26T10:00:00.123Z';
const BASE = `/messes/${M}/join-requests`;
const REQUESTED = {
  id: R, messId: M, planId: M, planRevisionId: M, pricePaise: 300000, status: 'pending', expiresAt: AT, createdAt: AT,
};
const LISTED = {
  id: R, planId: M, planName: 'Full', planRevisionId: M, planType: 'monthly_fixed', mealSlots: ['lunch'],
  pricePaise: 300000, acceptedPricePaise: null, status: 'pending', expiresAt: AT, createdAt: AT, decidedAt: null,
};
const APPROVED = {
  id: R, status: 'approved', membershipId: M, subscriptionId: M, planRevisionId: M, pricePaise: 300000,
  charge: { ledgerEntryId: M, amountPaise: 58065, billingPeriod: '2026-12-01', daysBilled: 6, totalDaysInMonth: 31 },
};
const calls = [];
let harness, app, row, queryError, connectError;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      return { rows: [row] };
    },
  });
}

const send = (path, { method = 'GET', key, sub = A, headers = {}, body } = {}) =>
  app.send(path, {
    sub,
    method,
    headers: { ...(key !== undefined && { 'Idempotency-Key': key }), ...headers },
    body,
  });
const json = (value) => ({ body: JSON.stringify(value), headers: { 'Content-Type': 'application/json' } });
const JOIN = { messCode: 'ABC123', planRevisionId: M };
const join = (extra = {}) => send('/join-requests', { method: 'POST', key: KEY, ...json(JOIN), ...extra });
const decide = (action, extra = {}) => send(`${BASE}/${R}/${action}`, { method: 'POST', key: KEY, ...extra });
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

test('every join route needs a token', async () => {
  for (const res of [
    await join({ sub: null }),
    await send('/join-requests/mine', { sub: null }),
    await send(BASE, { sub: null }),
    await decide('approve', { sub: null }),
    await decide('reject', { sub: null }),
  ]) {
    assert.equal(res.status, 401);
  }
  assert.equal(calls.length, 0);
});

test('a join request runs as the token user with a normalised code', async () => {
  row = { joinRequest: REQUESTED };
  const res = await join(json({ messCode: ' abc123 ', planRevisionId: M }));
  assert.deepEqual([res.status, res.data], [201, { ...REQUESTED, expiresAt: ISO, createdAt: ISO }]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.requestJoin, params: ['ABC123', M, KEY] }]);
});

test('a bad join body, key or query is 400 with no database call', async () => {
  for (const extra of [
    { key: undefined },
    { key: 'short' },
    json({ messCode: 'ABC123' }),
    json({ planRevisionId: M }),
    json({ ...JOIN, messCode: 'AB 12' }),
    json({ ...JOIN, messCode: 'A'.repeat(41) }),
    json({ ...JOIN, planRevisionId: 'x' }),
    json({ ...JOIN, userId: A }),
    json({ ...JOIN, pricePaise: 1 }),
  ]) {
    const res = await join(extra);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], JSON.stringify(extra));
  }
  assert.equal((await send('/join-requests?x=1', { method: 'POST', key: KEY, ...json(JOIN) })).status, 400);
  assert.equal(calls.length, 0);
});

test('a repeated Idempotency-Key header is 400 on every write', async () => {
  const bearer = await harness.token(A);
  for (const path of ['/join-requests', `${BASE}/${R}/approve`, `${BASE}/${R}/reject`]) {
    const status = await new Promise((resolve, reject) => {
      const req = http.request(app.url + path, { method: 'POST' }, (res) => {
        res.resume();
        resolve(res.statusCode);
      });
      req.on('error', reject);
      req.setHeader('Authorization', `Bearer ${bearer}`);
      req.setHeader('Idempotency-Key', [KEY, KEY]);
      req.end();
    });
    assert.equal(status, 400, path);
  }
  assert.equal(calls.length, 0);
});

test('approve and reject pass the ids and key, and accept no body', async () => {
  row = { joinRequest: APPROVED };
  const approved = await decide('approve');
  assert.deepEqual([approved.status, approved.data], [200, APPROVED]);
  row = { joinRequest: { ...APPROVED, charge: null } };
  assert.equal((await decide('approve', json({}))).data.charge, null);
  row = { joinRequest: { id: R, status: 'rejected' } };
  const rejected = await decide('reject');
  assert.deepEqual([rejected.status, rejected.data], [200, { id: R, status: 'rejected' }]);
  assert.deepEqual(calls[0], { userId: A, sql: queries.approve, params: [M, R, KEY] });
  assert.deepEqual(calls[2], { userId: A, sql: queries.reject, params: [M, R, KEY] });

  calls.length = 0;
  for (const action of ['approve', 'reject']) {
    assert.equal((await decide(action, json({ price: 1 }))).status, 400);
    assert.equal((await decide(action, { key: undefined })).status, 400);
  }
  assert.equal(calls.length, 0);
});

test('a malformed mess or request id is 404 with no database call', async () => {
  for (const [path, method] of [
    ['/messes/x/join-requests', 'GET'],
    [`${BASE}/x/approve`, 'POST'],
    [`/messes/x/join-requests/${R}/reject`, 'POST'],
  ]) {
    const res = await send(path, { method, key: KEY });
    assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], path);
  }
  assert.equal(calls.length, 0);
});

test('the owner list never passes on a phone, email or user id', async () => {
  const extra = { customerName: 'Cust', phone: '910000000002', email: 'b@example.invalid', customerUserId: A };
  row = { joinRequests: [{ ...LISTED, ...extra }] };
  const res = await send(BASE);
  assert.deepEqual(res.data, {
    joinRequests: [{ ...LISTED, expiresAt: ISO, createdAt: ISO, customerName: 'Cust' }],
  });
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls[0], { userId: A, sql: queries.listForMess, params: [M, null, 20, null] });
  await send(`${BASE}?status=pending&limit=100&before=${R}`);
  assert.deepEqual(calls[1].params, [M, 'pending', 100, R]);
});

test('my list returns the mess and no customer field', async () => {
  const mess = { messId: M, messCode: 'ABC123', messName: 'Mess' };
  row = { joinRequests: [{ ...LISTED, ...mess }] };
  const res = await send(`/join-requests/mine?limit=1&before=${R}`);
  assert.deepEqual(res.data, { joinRequests: [{ ...LISTED, expiresAt: ISO, createdAt: ISO, ...mess }] });
  assert.deepEqual(calls[0], { userId: A, sql: queries.listMine, params: [1, R] });
});

test('a bad list query is 400 with no database call', async () => {
  for (const query of ['limit=0', 'limit=101', 'limit=1.5', 'limit=', 'before=x', 'x=1', 'limit=1&limit=2']) {
    assert.equal((await send(`${BASE}?${query}`)).status, 400, query);
    assert.equal((await send(`/join-requests/mine?${query}`)).status, 400, query);
  }
  assert.equal((await send(`${BASE}?status=all`)).status, 400);
  assert.equal((await send('/join-requests/mine?status=pending')).status, 400);
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  const common = [['P0002', 404, 'not_found'], ['28000', 403, 'forbidden'], ['22023', 400, 'bad_request']];
  const key = [['MM001', 409, 'idempotency_key_conflict']];
  const decided = [['MM011', 409, 'request_already_decided'], ['MM012', 409, 'request_expired']];
  const terms = [['MM008', 409, 'plan_not_available'], ['MM009', 409, 'meal_slots_overlap']];
  for (const [name, call, cases] of [
    ['request', join, [...common, ...key, ...terms, ['MM007', 409, 'own_mess'], ['MM010', 409, 'join_request_pending']]],
    ['approve', () => decide('approve'), [...common, ...key, ...decided, ...terms,
      ['MM002', 409, 'mess_archived'], ['MM006', 409, 'mess_not_published']]],
    ['reject', () => decide('reject'), [...common, ...key, ...decided]],
    ['mine', () => send('/join-requests/mine'), common],
    ['list', () => send(BASE), common],
  ]) {
    for (const [code, status, error] of cases) {
      app = await harness.startApp(withUserContext); // a fresh rate limit
      queryError = pgError(code);
      const res = await call();
      assert.deepEqual([res.status, res.data], [status, { error }], `${name} ${code}`);
    }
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
    for (const res of [await join(), await decide('approve'), await send(BASE)]) {
      assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
    }
  }
});

test('the 11th join request is 429', async () => {
  row = { joinRequest: REQUESTED };
  for (let i = 0; i < 10; i++) assert.equal((await join()).status, 201);
  const res = await join();
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
});

test('approve and reject share 30 writes, apart from the join budget', async () => {
  row = { joinRequest: { id: R, status: 'rejected' } };
  for (let i = 0; i < 30; i++) assert.equal((await decide('reject')).status, 200);
  assert.equal((await decide('approve')).status, 429);
  row = { joinRequest: REQUESTED };
  assert.equal((await join()).status, 201);
});
