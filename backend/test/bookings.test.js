'use strict';

// Routing, validation and error mapping for bookings. The database is a fake.
// Who may do what is tested against real SQL in bookings.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const queries = require('../modules/bookings/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const B = '22222222-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const S = '88888888-2222-4333-8444-555555555555';
const K = '66666666-2222-4333-8444-555555555555';
const AT = '2026-12-27T10:00:00.000Z';
const BOOKING = {
  id: K, membershipId: B, subscriptionId: S, serviceDate: '2026-12-29', mealSlot: 'lunch', status: 'pending',
  tiffinEntryId: null, cutoffAt: '2026-12-29T04:30:00.000Z', createdAt: AT, decidedAt: null, cancelledAt: null,
};
const BODY = { subscriptionId: S, serviceDate: '2026-12-29', mealSlot: 'lunch' };
const KEY = 'booking-key-1';
const ACTIONS = ['approve', 'reject', 'cancel'];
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

const path = `/messes/${M}/bookings`;
const send = (url, { sub = A, key = KEY, body, headers = {} } = {}) =>
  app.send(url, {
    sub,
    method: 'POST',
    headers: {
      ...(body !== undefined && { 'Content-Type': 'application/json' }),
      ...(key !== null && { 'Idempotency-Key': key }),
      ...headers,
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
const request = (body = BODY, opts = {}) => send(path, { body, ...opts });
const act = (action, opts = {}) => send(`${path}/${K}/${action}`, opts);
const get = (url, sub = A) => app.send(url, { sub });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });
const all = async () => [
  await request(),
  await get(path),
  await get(`${path}/mine`),
  await act('approve'),
  await act('reject'),
  await act('cancel'),
];

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  row = { booking: BOOKING, bookings: [BOOKING] };
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token: 401 and no database call', async () => {
  for (const res of [
    await request(BODY, { sub: null }),
    await get(path, null),
    await get(`${path}/mine`, null),
    ...(await Promise.all(ACTIONS.map((a) => act(a, { sub: null })))),
  ]) {
    assert.equal(res.status, 401);
  }
  assert.equal(calls.length, 0);
});

test('each route calls its function as the token user, with no-store', async () => {
  const results = await all();
  assert.deepEqual(results.map((r) => r.status), [201, 200, 200, 200, 200, 200]);
  for (const res of results) assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls.map((c) => [c.userId, c.sql, c.params]), [
    [A, queries.request, [M, S, '2026-12-29', 'lunch', KEY]],
    [A, queries.listForMess, [M, null, null, null, 20, null]],
    [A, queries.listMine, [M, 20, null]],
    [A, queries.approve, [M, K, KEY]],
    [A, queries.reject, [M, K, KEY]],
    [A, queries.cancel, [M, K, KEY]],
  ]);
  calls.length = 0;
  await get(`${path}?status=approved&from=2026-12-01&to=2026-12-31&limit=100&before=${K}`);
  await get(`${path}/mine?limit=1&before=${K}`);
  assert.deepEqual(calls.map((c) => c.params), [[M, 'approved', '2026-12-01', '2026-12-31', 100, K], [M, 1, K]]);
});

test('responses hold only the named fields; displayName is for the owner list only', async () => {
  const dirty = {
    ...BOOKING, createdAt: '2026-12-27T15:30:00+05:30', displayName: 'Cust', phone: '910000000000',
    charge: { ledgerEntryId: A, amountPaise: 7000, unitPricePaise: 1 },
    reversal: { ledgerEntryId: B, amountPaise: -7000, reason: 'x' },
  };
  row = { booking: dirty, bookings: [dirty] };
  const [requested, forOwner, mine, approved, rejected, cancelled] = (await all()).map((r) => r.data);
  assert.deepEqual(requested, BOOKING);
  assert.deepEqual(forOwner, { bookings: [{ ...BOOKING, displayName: 'Cust' }] });
  assert.deepEqual(mine, { bookings: [BOOKING] });
  assert.deepEqual(approved, { ...BOOKING, charge: { ledgerEntryId: A, amountPaise: 7000 } });
  assert.deepEqual(rejected, BOOKING);
  assert.deepEqual(cancelled, { ...BOOKING, reversal: { ledgerEntryId: B, amountPaise: -7000 } });

  row = { booking: { ...BOOKING, charge: null, reversal: null } };
  assert.equal((await act('approve')).data.charge, null);
  assert.equal((await act('cancel')).data.reversal, null);
});

test('a charge must be positive and a reversal negative, else 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const [action, field, amountPaise] of [['approve', 'charge', -1], ['approve', 'charge', 1.5], ['cancel', 'reversal', 7000], ['cancel', 'reversal', 0]]) {
    row = { booking: { ...BOOKING, [field]: { ledgerEntryId: A, amountPaise } } };
    assert.equal((await act(action)).status, 500, `${action} ${amountPaise}`);
  }
});

test('bad input is 400 and a malformed id is 404, with no database call', async () => {
  for (const body of [
    {},
    { ...BODY, subscriptionId: 'nope' },
    { ...BODY, serviceDate: '29-12-2026' },
    { ...BODY, serviceDate: '2026-02-29' },
    { ...BODY, serviceDate: '0000-01-01' },
    { ...BODY, serviceDate: 'infinity' },
    { ...BODY, mealSlot: 'snack' },
    { ...BODY, additional: false },
    { ...BODY, messId: M },
  ]) {
    const res = await request(body);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], JSON.stringify(body));
  }
  for (const key of [null, 'short', 'x'.repeat(201)]) {
    assert.equal((await request(BODY, { key })).status, 400, String(key));
    for (const a of ACTIONS) assert.equal((await act(a, { key })).status, 400, `${a} ${key}`);
  }
  for (const a of ACTIONS) {
    assert.equal((await act(a, { body: { reason: 'x' } })).status, 400, a);
    assert.equal((await send(`${path}/nope/${a}`)).status, 404, a);
    assert.equal((await send(`${path}/${K}/${a}?x=1`)).status, 400, a);
  }
  for (const query of ['?limit=0', '?limit=101', '?limit=1&limit=2', '?before=nope', '?status=expired', '?from=0000-01-01', '?to=2026-02-30', `?userId=${B}`]) {
    assert.equal((await get(path + query)).status, 400, query);
  }
  for (const query of ['?limit=101', '?status=pending', '?from=2026-12-01']) {
    assert.equal((await get(`${path}/mine${query}`)).status, 400, query);
  }
  assert.equal((await send(`${path}?x=1`, { body: BODY })).status, 400);
  assert.equal((await send('/messes/nope/bookings', { body: BODY })).status, 404);
  assert.equal((await get('/messes/nope/bookings')).status, 404);
  assert.equal((await get('/messes/nope/bookings/mine')).status, 404);
  assert.equal(calls.length, 0);
});

test('two Idempotency-Key headers are refused', async () => {
  const token = await harness.token(A);
  // fetch joins repeated headers, so send them with node:http.
  const status = await new Promise((resolve, reject) => {
    const req = require('node:http').request(
      `${app.url}${path}/${K}/cancel`,
      { method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Idempotency-Key': [KEY, 'booking-key-2'] } },
      (res) => {
        res.resume();
        resolve(res.statusCode);
      }
    );
    req.on('error', reject);
    req.end();
  });
  assert.equal(status, 400);
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  for (const [code, status, error] of [
    ['P0002', 404, 'not_found'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
  ]) {
    queryError = pgError(code);
    for (const res of await all()) assert.deepEqual([res.status, res.data], [status, { error }], code);
  }
  for (const [code, error] of [
    ['MM001', 'idempotency_key_conflict'],
    ['MM002', 'mess_archived'],
    ['MM014', 'service_date_not_allowed'],
    ['MM015', 'tiffin_already_recorded'],
    ['MM018', 'subscription_not_active'],
    ['MM019', 'meal_slot_not_in_subscription'],
    ['MM020', 'booking_window_closed'],
    ['MM021', 'booking_already_exists'],
    ['MM022', 'booking_state_conflict'],
  ]) {
    queryError = pgError(code);
    for (const res of [await request(), await act('approve'), await act('reject'), await act('cancel')]) {
      assert.deepEqual([res.status, res.data], [409, { error }], code);
    }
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
    for (const res of await all()) assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
  }
});

// A different client IP per request keeps the global per-IP limit out of the way.
async function limited(limit, write, ok) {
  let n = 0;
  const next = (sub) => write({ sub, headers: { 'X-Forwarded-For': `10.0.${n >> 8}.${n++ & 255}` } });
  for (let i = 0; i < limit; i++) assert.equal((await next(A)).status, ok, `write ${i + 1}`);
  const res = await next(A);
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
  assert.equal((await next(B)).status, ok);
  assert.equal((await get(path)).status, 200);
}

test('limits are per user: 60 requests, 60 cancels, 300 decisions shared', async () => {
  app = await harness.startApp(withUserContext, { TRUST_PROXY: 1 });
  await limited(60, (o) => request(BODY, o), 201);
  await limited(60, (o) => act('cancel', o), 200);
  let n = 0;
  await limited(300, (o) => act(n++ % 2 ? 'reject' : 'approve', o), 200);
});
