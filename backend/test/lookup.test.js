'use strict';

// Routing, validation and error mapping for the mess lookup. The database is a fake.
// Which plans and messes are visible is tested against real SQL in lookup.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const queries = require('../modules/lookup/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const B = '22222222-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const PLAN = {
  id: M, name: 'Full', planRevisionId: M, planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['lunch'],
};
const ROW = { id: M, code: 'ABC123', name: 'Mess', plans: [PLAN] };
const calls = [];
let harness, app, mess, queryError, connectError;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      return { rows: [{ mess }] };
    },
  });
}

const lookup = (path = 'ABC123', { sub = A, headers } = {}) => app.send(`/messes/lookup/${path}`, { sub, headers });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  mess = ROW;
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token or a bad token: 401 and no database call', async () => {
  assert.equal((await lookup('ABC123', { sub: null })).status, 401);
  assert.equal((await lookup('ABC123', { sub: null, headers: { Authorization: 'Bearer a.b.c' } })).status, 401);
  assert.equal(calls.length, 0);
});

test('looks up the normalised code as the token user', async () => {
  const res = await lookup('%20abc123%20');
  assert.deepEqual([res.status, res.data], [200, ROW]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.lookupMess, params: ['ABC123'] }]);
});

test('only the named fields leave the server', async () => {
  mess = { ...ROW, ownerUserId: A, phone: '910000000001', plans: [{ ...PLAN, createdBy: A }] };
  assert.deepEqual((await lookup()).data, ROW);
  mess = { ...ROW, plans: [] };
  assert.deepEqual((await lookup()).data.plans, []);
});

test('a bad code or any query is 400 with no database call', async () => {
  for (const path of ['AB%2012', 'AB-12', 'A'.repeat(41), '%20', 'ABC123?userId=x', 'ABC123?x=1']) {
    const res = await lookup(path);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], path);
  }
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  for (const [code, status, error] of [
    ['P0002', 404, 'not_found'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
  ]) {
    queryError = pgError(code);
    const res = await lookup();
    assert.deepEqual([res.status, res.data], [status, { error }], code);
  }
});

test('other failures and an unsafe price are a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const failure of [
    () => (queryError = pgError('XX000')),
    () => (connectError = pgError('28000')), // a login failure, not a user error
    () => (mess = { ...ROW, plans: [{ ...PLAN, pricePaise: 1.5 }] }),
  ]) {
    queryError = connectError = undefined;
    mess = ROW;
    failure();
    const res = await lookup();
    assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
  }
});

test('the 21st lookup is 429, wrong codes included, per user and apart from other budgets', async () => {
  queryError = pgError('P0002');
  for (let i = 0; i < 20; i++) assert.equal((await lookup()).status, 404);
  queryError = undefined;
  const res = await lookup();
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
  assert.equal((await lookup('ABC123', { sub: B })).status, 200);
  assert.notEqual((await app.create(A, 'Mess', 'key-12345678')).status, 429);
});
