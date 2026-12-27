'use strict';

// Routing, validation and response shape of the owner's member list. The database is a fake.
// Who may read is tested against real SQL in members.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const queries = require('../modules/members/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const E = '77777777-2222-4333-8444-555555555555';
const SUB = {
  subscriptionId: E, planId: A, planName: 'Full', planType: 'per_tiffin', planRevisionId: M,
  mealSlots: ['lunch', 'dinner'], status: 'active', startDate: '2026-12-01', endDate: null,
};
const MEMBER = {
  membershipId: E, displayName: 'Cust C', status: 'active', joinedAt: '2026-12-01T10:00:00.000Z', subscriptions: [SUB],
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

const path = `/messes/${M}/members`;
const list = (query = '', { sub = A, url = path } = {}) => app.send(url + query, { sub });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  row = { members: [MEMBER] };
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token: 401 and no database call', async () => {
  assert.equal((await list('', { sub: null })).status, 401);
  assert.equal(calls.length, 0);
});

test('list runs as the token user, with null filters and 20 as the default limit', async () => {
  const res = await list();
  assert.deepEqual([res.status, res.data], [200, { members: [MEMBER] }]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.listMembers, params: [M, null, 20, null] }]);
  await list(`?status=left&limit=100&before=${E}`);
  assert.deepEqual(calls[1].params, [M, 'left', 100, E]);
});

test('responses hold only the named fields', async () => {
  row = {
    members: [
      {
        ...MEMBER, joinedAt: '2026-12-01T15:30:00+05:30', userId: A, phone: '910000000002', email: 'c@x.test',
        subscriptions: [{ ...SUB, pricePaise: 7000, createdBy: A }],
      },
      { membershipId: A, displayName: null, status: 'pending', joinedAt: null, subscriptions: [] },
    ],
  };
  assert.deepEqual((await list()).data, {
    members: [MEMBER, { membershipId: A, displayName: null, status: 'pending', joinedAt: null, subscriptions: [] }],
  });
});

test('a bad query is 400 and a bad mess id is 404, with no database call', async () => {
  for (const query of [
    '?status=all', '?status=Active', '?status=active&status=left', '?limit=0', '?limit=101', '?limit=01',
    '?limit=abc', '?limit=1&limit=2', '?before=nope', `?userId=${A}`,
  ]) {
    const res = await list(query);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], query);
  }
  assert.equal((await list('', { url: '/messes/nope/members' })).status, 404);
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  for (const [code, status, error] of [
    ['P0002', 404, 'not_found'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
  ]) {
    queryError = pgError(code);
    const res = await list();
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
    const res = await list();
    assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
  }
});
