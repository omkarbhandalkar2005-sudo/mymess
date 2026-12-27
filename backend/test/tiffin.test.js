'use strict';

// Routing, validation and error mapping for tiffin entries. The database is a fake.
// Who may read and write is tested against real SQL in tiffin.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const queries = require('../modules/tiffin/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const B = '22222222-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const S = '88888888-2222-4333-8444-555555555555';
const E = '77777777-2222-4333-8444-555555555555';
const ENTRY = {
  id: E, membershipId: B, subscriptionId: S, serviceDate: '2026-12-27', mealSlot: 'lunch', additional: false,
  charge: { ledgerEntryId: A, amountPaise: 7000 }, cancelledAt: null, createdAt: '2026-12-27T10:00:00.000Z',
};
const BODY = { subscriptionId: S, serviceDate: '2026-12-27', mealSlot: 'lunch' };
const KEY = 'tiffin-key-1';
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

const path = `/messes/${M}/tiffin-entries`;
const post = (body = BODY, { sub = A, url = path, key = KEY, headers = {} } = {}) =>
  app.send(url, {
    sub,
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(key !== null && { 'Idempotency-Key': key }), ...headers },
    body: JSON.stringify(body),
  });
const list = (query = '', { sub = A, url = path } = {}) => app.send(url + query, { sub });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  row = { entry: ENTRY, entries: [ENTRY] };
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token: 401 and no database call', async () => {
  assert.equal((await post(BODY, { sub: null })).status, 401);
  assert.equal((await list('', { sub: null })).status, 401);
  assert.equal(calls.length, 0);
});

test('record passes the mess, body and key as the token user; additional defaults to false', async () => {
  const res = await post();
  assert.deepEqual([res.status, res.data], [201, ENTRY]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.recordTiffin, params: [M, S, '2026-12-27', 'lunch', false, KEY] }]);
  await post({ ...BODY, additional: true });
  assert.equal(calls[1].params[4], true);
});

test('responses hold only the named fields; an unpriced entry has a null charge', async () => {
  const dirty = {
    ...ENTRY, createdAt: '2026-12-27T15:30:00+05:30', createdBy: A,
    charge: { ...ENTRY.charge, unitPricePaise: 1 },
  };
  row = { entry: dirty, entries: [dirty, { ...ENTRY, charge: null }] };
  assert.deepEqual((await post()).data, ENTRY);
  assert.deepEqual((await list()).data, { tiffinEntries: [ENTRY, { ...ENTRY, charge: null }] });
});

test('cancelledAt is an ISO string or null, also when an old stored response lacks it', async () => {
  const { cancelledAt, ...old } = ENTRY;
  row = { entry: old, entries: [{ ...ENTRY, cancelledAt: '2026-12-27T16:00:00+05:30' }] };
  assert.equal((await post()).data.cancelledAt, null);
  assert.equal((await list()).data.tiffinEntries[0].cancelledAt, '2026-12-27T10:30:00.000Z');
});

test('an amount that is not an exact positive integer is a 500, never rounded', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const amountPaise of [70.5, 0, -1, '9007199254740993', null]) {
    row = { entry: { ...ENTRY, charge: { ledgerEntryId: A, amountPaise } } };
    assert.equal((await post()).status, 500, String(amountPaise));
  }
});

test('list passes null for absent filters and 20 as the default limit', async () => {
  const res = await list();
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.listTiffin, params: [M, null, null, null, 20, null] }]);
  await list(`?membershipId=${B}&from=2026-12-01&to=2026-12-27&limit=100&before=${E}`);
  assert.deepEqual(calls[1].params, [M, B, '2026-12-01', '2026-12-27', 100, E]);
});

test('a bad write is 400 and a bad mess id is 404, with no database call', async () => {
  const bodies = [
    {},
    { ...BODY, subscriptionId: undefined },
    { ...BODY, subscriptionId: 'nope' },
    { ...BODY, serviceDate: undefined },
    { ...BODY, serviceDate: '27-12-2026' },
    { ...BODY, serviceDate: '2026-02-29' },
    { ...BODY, serviceDate: '2026-13-01' },
    { ...BODY, serviceDate: '0000-01-01' },
    { ...BODY, serviceDate: '2026-12-27T00:00:00Z' },
    { ...BODY, mealSlot: 'snack' },
    { ...BODY, mealSlot: 'Lunch' },
    { ...BODY, additional: 'true' },
    { ...BODY, additional: null },
    { ...BODY, amountPaise: 1 },
    { ...BODY, messId: M },
  ];
  for (const body of bodies) {
    const res = await post(body);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], JSON.stringify(body));
  }
  for (const key of [null, 'short', 'x'.repeat(201)]) {
    assert.equal((await post(BODY, { key })).status, 400, String(key));
  }
  assert.equal((await post(BODY, { url: `${path}?x=1` })).status, 400);
  assert.equal((await post(BODY, { url: '/messes/nope/tiffin-entries' })).status, 404);
  assert.equal(calls.length, 0);
});

test('two Idempotency-Key headers are refused', async () => {
  const headers = new Headers({ 'Content-Type': 'application/json' });
  headers.append('Authorization', `Bearer ${await harness.token(A)}`);
  // fetch joins repeated headers, so send them with node:http.
  const status = await new Promise((resolve, reject) => {
    const req = require('node:http').request(
      app.url + path,
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: headers.get('authorization'),
          'Idempotency-Key': ['tiffin-key-1', 'tiffin-key-2'],
        },
      },
      (res) => {
        res.resume();
        resolve(res.statusCode);
      }
    );
    req.on('error', reject);
    req.end(JSON.stringify(BODY));
  });
  assert.equal(status, 400);
  assert.equal(calls.length, 0);
});

test('a bad list query is 400 and a bad mess id is 404, with no database call', async () => {
  for (const query of [
    '?limit=0', '?limit=101', '?limit=01', '?limit=abc', '?limit=1&limit=2', '?before=nope', '?membershipId=nope',
    '?from=2026-02-30', '?to=yesterday', '?from=0000-01-01', `?userId=${B}`,
  ]) {
    assert.equal((await list(query)).status, 400, query);
  }
  assert.equal((await list('', { url: '/messes/nope/tiffin-entries' })).status, 404);
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  for (const [code, status, error] of [
    ['P0002', 404, 'not_found'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
  ]) {
    queryError = pgError(code);
    for (const res of [await post(), await list()]) {
      assert.deepEqual([res.status, res.data], [status, { error }], code);
    }
  }
  for (const [code, error] of [
    ['MM001', 'idempotency_key_conflict'],
    ['MM002', 'mess_archived'],
    ['MM014', 'service_date_not_allowed'],
    ['MM015', 'tiffin_already_recorded'],
    ['MM016', 'additional_not_allowed'],
    ['MM017', 'first_tiffin_required'],
    ['MM018', 'subscription_not_active'],
    ['MM019', 'meal_slot_not_in_subscription'],
  ]) {
    queryError = pgError(code);
    const res = await post();
    assert.deepEqual([res.status, res.data], [409, { error }], code);
  }
});

test('other failures are a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const failure of [
    () => (queryError = pgError('XX000')),
    () => (queryError = pgError('23514')),
    () => (connectError = pgError('28000')), // a login failure, not a user error
  ]) {
    queryError = connectError = undefined;
    failure();
    for (const res of [await post(), await list()]) {
      assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
    }
  }
});

test('the 301st write is 429, per user; reads are not counted', async () => {
  // A different client IP per request keeps the global per-IP limit out of the way.
  app = await harness.startApp(withUserContext, { TRUST_PROXY: 1 });
  let n = 0;
  const write = (sub) => post(BODY, { sub, headers: { 'X-Forwarded-For': `10.0.${n >> 8}.${n++ & 255}` } });
  for (let i = 0; i < 300; i++) assert.equal((await write(A)).status, 201, `write ${i + 1}`);
  const res = await write(A);
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
  assert.equal((await write(B)).status, 201);
  assert.equal((await list()).status, 200);
});
