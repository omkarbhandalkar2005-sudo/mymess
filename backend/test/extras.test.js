'use strict';

// Routing, validation and error mapping for extras and extra charges. The database is a fake.
// Who may do what is tested against real SQL in extras.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const queries = require('../modules/extras/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const B = '22222222-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const X = '88888888-2222-4333-8444-555555555555';
const L = '66666666-2222-4333-8444-555555555555';
const R = '55555555-2222-4333-8444-555555555555';
const AT = '2026-12-28T10:00:00.000Z';
const EXTRA = { id: X, name: 'Curd', pricePaise: 1000, active: true, createdAt: AT };
const CHARGE = {
  ledgerEntryId: L, membershipId: B, extraId: X, extraName: 'Curd', quantity: 2, unitPricePaise: 1000,
  amountPaise: 2000, serviceDate: '2026-12-28', note: null, createdAt: AT,
};
const LIVE = { ...CHARGE, reversedAt: null, reversalLedgerEntryId: null };
const REVERSED = {
  ...CHARGE, reversedAt: AT, reversalLedgerEntryId: R, reversal: { ledgerEntryId: R, amountPaise: -2000 },
};
const KEY = 'extras-key-1';
const CREATE = { name: 'Curd', pricePaise: 1000 };
const ORDER = { membershipId: B, extraId: X, quantity: 2 };
const REASON = { reason: 'wrong member' };
const calls = [];
let harness, app, row, queryError, connectError;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      // reverse and record both name their result "charge".
      return { rows: [sql === queries.reverse && row.reversed ? { charge: row.reversed } : row] };
    },
  });
}

const extrasPath = `/messes/${M}/extras`;
const chargesPath = `/messes/${M}/extra-charges`;
const send = (url, { method = 'POST', sub = A, key = KEY, body, headers = {} } = {}) =>
  app.send(url, {
    sub,
    method,
    headers: {
      ...(body !== undefined && { 'Content-Type': 'application/json' }),
      ...(key !== null && { 'Idempotency-Key': key }),
      ...headers,
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
const WRITES = {
  create: (body = CREATE, o = {}) => send(extrasPath, { body, ...o }),
  update: (body = { pricePaise: 1200 }, o = {}) => send(`${extrasPath}/${X}`, { method: 'PATCH', body, ...o }),
  charge: (body = ORDER, o = {}) => send(chargesPath, { body, ...o }),
  reverse: (body = REASON, o = {}) => send(`${chargesPath}/${L}/reverse`, { body, ...o }),
};
const get = (url, sub = A) => app.send(url, { sub });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });
const writes = async (o) => [
  await WRITES.create(undefined, o),
  await WRITES.update(undefined, o),
  await WRITES.charge(undefined, o),
  await WRITES.reverse(undefined, o),
];
const all = async () => [...(await writes()), await get(extrasPath), await get(chargesPath)];

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  row = { extra: EXTRA, extras: [EXTRA], charge: CHARGE, charges: [{ ...LIVE, displayName: 'Cust' }], reversed: REVERSED };
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token: 401 and no database call', async () => {
  const results = [...(await writes({ sub: null })), await get(extrasPath, null), await get(chargesPath, null)];
  for (const res of results) assert.equal(res.status, 401);
  assert.equal(calls.length, 0);
});

test('each route calls its function as the token user, with no-store', async () => {
  const results = await all();
  assert.deepEqual(results.map((r) => r.status), [201, 200, 201, 200, 200, 200]);
  for (const res of results) assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls.map((c) => [c.userId, c.sql, c.params]), [
    [A, queries.create, [M, 'Curd', 1000, KEY]],
    [A, queries.update, [M, X, null, 1200, null, KEY]],
    [A, queries.charge, [M, B, X, 2, null, null, KEY]],
    [A, queries.reverse, [M, L, 'wrong member', KEY]],
    [A, queries.list, [M, 20, null]],
    [A, queries.listCharges, [M, null, null, null, 20, null]],
  ]);

  calls.length = 0;
  await WRITES.create({ name: '  Curd  ', pricePaise: 10_000_000 });
  await WRITES.update({ name: ' Dahi ', active: false });
  await WRITES.charge({ ...ORDER, quantity: 100, serviceDate: '2026-12-27', note: '  with lunch ' });
  await WRITES.reverse({ reason: '  twice  ' });
  await get(`${extrasPath}?limit=1&before=${X}`);
  await get(`${chargesPath}?membershipId=${B}&from=2026-12-01&to=2026-12-31&limit=100&before=${L}`);
  assert.deepEqual(calls.map((c) => c.params), [
    [M, 'Curd', 10_000_000, KEY],
    [M, X, 'Dahi', null, false, KEY],
    [M, B, X, 100, '2026-12-27', 'with lunch', KEY],
    [M, L, 'twice', KEY],
    [M, 1, X],
    [M, B, '2026-12-01', '2026-12-31', 100, L],
  ]);
});

test('responses hold only the named fields', async () => {
  const extra = { phone: '910000000000', email: 'x@example.invalid', userId: A };
  const at = '2026-12-28T15:30:00+05:30';
  const dirtyCharge = { ...CHARGE, createdAt: at, displayName: 'Cust', ...extra };
  row = {
    extra: { ...EXTRA, createdAt: at, messId: M },
    extras: [{ ...EXTRA, messId: M }],
    charge: dirtyCharge,
    charges: [{ ...LIVE, displayName: 'Cust', ...extra }],
    reversed: { ...REVERSED, displayName: 'Cust', ...extra, reversal: { ...REVERSED.reversal, reason: 'x' } },
  };
  const [created, updated, charged, reversed, extras, charges] = (await all()).map((r) => r.data);
  assert.deepEqual(created, EXTRA);
  assert.deepEqual(updated, EXTRA);
  assert.deepEqual(charged, CHARGE);
  assert.deepEqual(reversed, REVERSED);
  assert.deepEqual(extras, { extras: [EXTRA] });
  assert.deepEqual(charges, { extraCharges: [{ ...LIVE, displayName: 'Cust' }] });
});

test('an extra made before 023 has a null price', async () => {
  row = { extras: [{ ...EXTRA, pricePaise: null }], extra: { ...EXTRA, pricePaise: null, active: false } };
  assert.equal((await get(extrasPath)).data.extras[0].pricePaise, null);
  assert.equal((await WRITES.update({ active: false })).data.pricePaise, null);
});

test('a charge must be positive and a reversal negative, else 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const amountPaise of [2000, 0, -1.5, null]) {
    row = { reversed: { ...REVERSED, reversal: { ledgerEntryId: R, amountPaise } } };
    assert.equal((await WRITES.reverse()).status, 500, `reversal ${amountPaise}`);
  }
  row = { reversed: { ...REVERSED, reversal: null } };
  assert.equal((await WRITES.reverse()).status, 500, 'no reversal');
  for (const bad of [{ amountPaise: -2000 }, { amountPaise: 0 }, { unitPricePaise: 1.5 }]) {
    row = { charge: { ...CHARGE, ...bad }, charges: [{ ...LIVE, ...bad }] };
    assert.equal((await WRITES.charge()).status, 500, JSON.stringify(bad));
    assert.equal((await get(chargesPath)).status, 500, JSON.stringify(bad));
  }
  row = { extra: { ...EXTRA, pricePaise: -1 } };
  assert.equal((await WRITES.create()).status, 500);
});

test('bad input is 400 and a malformed id is 404, with no database call', async () => {
  const badText = ['a\nb', 'a\u0000b', 'a\u2028b', '\ud800'];
  const bodies = {
    create: [
      {}, { name: 'Curd' }, { pricePaise: 1 }, { ...CREATE, name: '   ' }, { ...CREATE, name: 'x'.repeat(81) },
      ...badText.map((name) => ({ ...CREATE, name })),
      ...[0, -1, 1.5, '1000', 10_000_001, null].map((pricePaise) => ({ ...CREATE, pricePaise })),
      { ...CREATE, active: true }, { ...CREATE, messId: M },
    ],
    update: [
      {}, { name: '' }, { name: null }, { pricePaise: null }, { pricePaise: 0 }, { active: null },
      { active: 'false' }, { id: X },
    ],
    charge: [
      {}, { ...ORDER, membershipId: 'nope' }, { ...ORDER, extraId: undefined },
      ...[0, 101, 1.5, '2'].map((quantity) => ({ ...ORDER, quantity })),
      ...['28-12-2026', '2026-02-29', '0000-01-01', 'infinity', null].map((serviceDate) => ({ ...ORDER, serviceDate })),
      { ...ORDER, note: 'x'.repeat(201) }, { ...ORDER, note: null },
      ...badText.map((note) => ({ ...ORDER, note })),
      { ...ORDER, amountPaise: 1 }, { ...ORDER, unitPricePaise: 1 },
    ],
    reverse: [
      {}, { reason: '  ' }, { reason: 'x'.repeat(201) }, ...badText.map((reason) => ({ reason })),
      { ...REASON, amountPaise: -1 },
    ],
  };
  for (const [name, list] of Object.entries(bodies)) {
    for (const body of list) {
      const res = await WRITES[name](body);
      assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], `${name} ${JSON.stringify(body)}`);
    }
  }
  assert.equal(calls.length, 0);
  // Characters are counted as PostgreSQL counts them: 80 emoji are 160 UTF-16 units.
  assert.equal((await WRITES.create({ ...CREATE, name: '🥛'.repeat(80) })).status, 201);
  calls.length = 0;

  for (const [name, write] of Object.entries(WRITES)) {
    for (const key of [null, 'short', 'x'.repeat(201)]) {
      assert.equal((await write(undefined, { key })).status, 400, `${name} ${key}`);
    }
  }
  for (const query of ['?limit=0', '?limit=101', '?limit=1&limit=2', '?before=nope', `?userId=${B}`]) {
    assert.equal((await get(extrasPath + query)).status, 400, query);
    assert.equal((await get(chargesPath + query)).status, 400, query);
  }
  assert.equal((await get(`${extrasPath}?membershipId=${B}`)).status, 400);
  for (const query of ['?membershipId=nope', '?from=0000-01-01', '?to=2026-02-30', `?membershipId=${B}&membershipId=${B}`]) {
    assert.equal((await get(chargesPath + query)).status, 400, query);
  }
  assert.equal((await send(`${extrasPath}?x=1`, { body: CREATE })).status, 400);
  assert.equal((await send(`${extrasPath}/nope`, { method: 'PATCH', body: { active: true } })).status, 404);
  assert.equal((await send(`${chargesPath}/nope/reverse`, { body: REASON })).status, 404);
  assert.equal((await send('/messes/nope/extras', { body: CREATE })).status, 404);
  assert.equal((await send('/messes/nope/extra-charges', { body: ORDER })).status, 404);
  assert.equal((await get('/messes/nope/extras')).status, 404);
  assert.equal((await get('/messes/nope/extra-charges')).status, 404);
  assert.equal(calls.length, 0);
});

test('two Idempotency-Key headers are refused on every write', async () => {
  const token = await harness.token(A);
  // fetch joins repeated headers, so send them with node:http.
  const twice = (method, path, body) =>
    new Promise((resolve, reject) => {
      const headers = {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        'Idempotency-Key': [KEY, 'extras-key-2'],
      };
      const req = require('node:http').request(app.url + path, { method, headers }, (res) => {
        res.resume();
        resolve(res.statusCode);
      });
      req.on('error', reject);
      req.end(JSON.stringify(body));
    });
  for (const [method, path, body] of [
    ['POST', extrasPath, CREATE],
    ['PATCH', `${extrasPath}/${X}`, { active: false }],
    ['POST', chargesPath, ORDER],
    ['POST', `${chargesPath}/${L}/reverse`, REASON],
  ]) {
    assert.equal(await twice(method, path, body), 400, `${method} ${path}`);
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
    for (const res of await all()) assert.deepEqual([res.status, res.data], [status, { error }], code);
  }
  for (const [code, error] of [
    ['MM001', 'idempotency_key_conflict'],
    ['MM002', 'mess_archived'],
    ['MM014', 'service_date_not_allowed'],
    ['MM023', 'extra_not_available'],
    ['MM024', 'membership_not_active'],
    ['MM025', 'extra_name_taken'],
    ['MM026', 'charge_already_reversed'],
  ]) {
    queryError = pgError(code);
    for (const res of await writes()) assert.deepEqual([res.status, res.data], [409, { error }], code);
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
async function limited(limit, write, ...ok) {
  let n = 0;
  const next = (sub) => write({ sub, headers: { 'X-Forwarded-For': `10.0.${n >> 8}.${n++ & 255}` } });
  for (let i = 0; i < limit; i++) assert.ok(ok.includes((await next(A)).status), `write ${i + 1}`);
  const res = await next(A);
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
  assert.ok(ok.includes((await next(B)).status));
  assert.equal((await get(extrasPath)).status, 200);
  assert.equal((await get(chargesPath)).status, 200);
}

test('limits are per user: 60 catalogue writes shared, 300 charges, 60 reversals', async () => {
  app = await harness.startApp(withUserContext, { TRUST_PROXY: 1 });
  let n = 0;
  await limited(60, (o) => (n++ % 2 ? WRITES.update(undefined, o) : WRITES.create(undefined, o)), 200, 201);
  await limited(300, (o) => WRITES.charge(undefined, o), 201);
  await limited(60, (o) => WRITES.reverse(undefined, o), 200);
});
