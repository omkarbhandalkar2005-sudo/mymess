'use strict';

// Routing, validation, error mapping and BIGINT conversion. The database is a fake.
// Replay, isolation and parallel calls against real SQL are in plans.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const http = require('node:http');
const assert = require('node:assert/strict');
const queries = require('../modules/plans/queries');
const { toPaise } = require('../modules/plans/controller');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const P = '22222222-2222-4333-8444-555555555555';
const R = '33333333-2222-4333-8444-555555555555';
const KEY = 'key-12345678';
const AT = '2026-12-25T10:00:00.123456+00:00';
const ISO = '2026-12-25T10:00:00.123Z';
const BODY = { name: ' Full ', planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['dinner', 'lunch'] };
const REVISION = { id: R, revisionNo: 1, planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['lunch', 'dinner'], publishedAt: null };
const PLAN = { id: P, name: 'Full', isActive: true, createdAt: AT, revision: REVISION };
const PUBLISH = `/messes/${M}/plans/${P}/revisions/${R}/publish`;
const REVISIONS = `/messes/${M}/plans/${P}/revisions`;
const DRAFT = `${REVISIONS}/${R}`;
const TERMS = { planType: 'per_tiffin', pricePaise: 8000, mealSlots: ['lunch'] };
const calls = [];
let harness, app, queryError, connectError, owned, planRows;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      if (sql === queries.createPlan) return { rows: [{ plan: PLAN }] };
      if (sql === queries.createRevision || sql === queries.updateRevision) return { rows: [{ revision: REVISION }] };
      if (sql === queries.publishRevision) return { rows: [{ revision: { ...REVISION, publishedAt: AT } }] };
      if (sql === queries.selectOwnership) return { rows: owned ? [{}] : [] };
      return { rows: planRows };
    },
  });
}

const create = (body = BODY, { key = KEY, path = `/messes/${M}/plans`, sub = A } = {}) =>
  app.send(path, {
    sub,
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(key !== null && { 'Idempotency-Key': key }) },
    body: JSON.stringify(body),
  });
const publish = (path = PUBLISH, extra = {}) => app.send(path, { sub: A, method: 'POST', ...extra });
const revise = (body = TERMS, { key = KEY, path = REVISIONS, sub = A } = {}) =>
  create(body, { key, path, sub });
const edit = (body = TERMS, { path = DRAFT, sub = A } = {}) =>
  app.send(path, { sub, method: 'PATCH', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
const list = (path = `/messes/${M}/plans`) => app.send(path, { sub: A });
const fresh = async () => (app = await harness.startApp(withUserContext));

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  owned = true;
  planRows = [];
  await fresh();
});
after(() => harness.close());

test('no token: 401 and no database call', async () => {
  for (const [path, method] of [[`/messes/${M}/plans`, 'POST'], [`/messes/${M}/plans`, 'GET'], [PUBLISH, 'POST'], [REVISIONS, 'POST'], [DRAFT, 'PATCH']]) {
    assert.equal((await app.send(path, { method })).status, 401);
  }
  assert.equal(calls.length, 0);
});

test('create passes the validated values as the token user', async () => {
  const res = await create();
  assert.equal(res.status, 201);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(res.data, { ...PLAN, createdAt: ISO });
  assert.deepEqual(calls, [
    { userId: A, sql: queries.createPlan, params: [M, 'Full', 'monthly_fixed', 300000, ['dinner', 'lunch'], KEY] },
  ]);
});

test('bad body, key or query: 400 and no database call', async () => {
  const bad = [
    { name: '' }, { name: '   ' }, { name: 'x'.repeat(121) }, { planType: 'weekly' },
    { pricePaise: 0 }, { pricePaise: -1 }, { pricePaise: 1.5 }, { pricePaise: '100' }, { pricePaise: null },
    { pricePaise: 10_000_001 }, { pricePaise: 2 ** 53 },
    { mealSlots: [] }, { mealSlots: ['lunch', 'lunch'] }, { mealSlots: ['brunch'] }, { mealSlots: 'lunch' },
    { mealSlots: undefined }, { messId: M }, { userId: A },
  ];
  for (const change of bad) {
    await fresh();
    assert.equal((await create({ ...BODY, ...change })).status, 400, JSON.stringify(change));
  }
  await fresh();
  for (const key of [null, '', 'short', 'x'.repeat(201)]) {
    assert.equal((await create(BODY, { key })).status, 400, String(key));
  }
  assert.equal((await create(BODY, { path: `/messes/${M}/plans?x=1` })).status, 400);
  assert.equal((await list(`/messes/${M}/plans?x=1`)).status, 400);
  const json = { headers: { 'Content-Type': 'application/json' }, body: '{"publishedAt":"2020-01-01"}' };
  assert.equal((await publish(PUBLISH, json)).status, 400);
  assert.equal(calls.length, 0);
});

test('both ends of the price range are accepted', async () => {
  for (const pricePaise of [1, 10_000_000]) assert.equal((await create({ ...BODY, pricePaise })).status, 201);
});

test('a malformed id is 404 and no database call', async () => {
  assert.equal((await create(BODY, { path: '/messes/abc/plans' })).status, 404);
  assert.equal((await list('/messes/abc/plans')).status, 404);
  assert.equal((await publish(`/messes/${M}/plans/abc/revisions/${R}/publish`)).status, 404);
  assert.equal((await publish(`/messes/${M}/plans/${P}/revisions/1/publish`)).status, 404);
  assert.equal(calls.length, 0);
});

test('publish returns the revision', async () => {
  const res = await publish();
  assert.deepEqual([res.status, res.data], [200, { ...REVISION, publishedAt: ISO }]);
  assert.deepEqual(calls, [{ userId: A, sql: queries.publishRevision, params: [M, P, R] }]);
});

test('new revision and draft edit pass the validated values as the token user', async () => {
  const made = await revise();
  const edited = await edit();
  assert.deepEqual([made.status, made.data], [201, REVISION]);
  assert.deepEqual([edited.status, edited.data], [200, REVISION]);
  assert.equal(edited.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [
    { userId: A, sql: queries.createRevision, params: [M, P, 'per_tiffin', 8000, ['lunch'], KEY] },
    { userId: A, sql: queries.updateRevision, params: [M, P, R, 'per_tiffin', 8000, ['lunch']] },
  ]);
});

test('new revision and draft edit: bad input or ids never reach the database', async () => {
  const bad = [
    { planType: 'weekly' }, { planType: undefined }, { pricePaise: 0 }, { pricePaise: 1.5 },
    { pricePaise: '100' }, { pricePaise: 10_000_001 }, { pricePaise: 2 ** 53 }, { pricePaise: undefined },
    { mealSlots: [] }, { mealSlots: ['lunch', 'lunch'] }, { mealSlots: ['brunch'] }, { mealSlots: undefined },
    { name: 'x' }, { publishedAt: AT }, { revisionNo: 9 },
  ];
  for (const change of bad) {
    await fresh();
    for (const call of [revise, edit]) {
      const res = await call({ ...TERMS, ...change });
      assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], JSON.stringify(change));
    }
  }
  await fresh();
  for (const key of [null, '', 'short', 'x'.repeat(201)]) {
    assert.equal((await revise(TERMS, { key })).status, 400, String(key));
  }
  // fetch joins repeated headers, so send two real header lines.
  const repeated = await new Promise((resolve, reject) => {
    harness.token(A).then((token) => {
      const req = http.request(app.url + REVISIONS, {
        method: 'POST',
        headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json', 'Idempotency-Key': [KEY, KEY] },
      });
      req.on('response', (res) => resolve(res.resume().statusCode));
      req.on('error', reject);
      req.end(JSON.stringify(TERMS));
    }, reject);
  });
  assert.equal(repeated, 400);
  assert.equal((await revise(TERMS, { path: `${REVISIONS}?x=1` })).status, 400);
  assert.equal((await edit(TERMS, { path: `${DRAFT}?x=1` })).status, 400);
  assert.equal((await revise(TERMS, { path: `/messes/${M}/plans/abc/revisions` })).status, 404);
  assert.equal((await edit(TERMS, { path: `${REVISIONS}/1` })).status, 404);
  assert.equal(calls.length, 0);
});

test('new revision and draft edit map function errors to safe responses', async (t) => {
  t.mock.method(console, 'error', () => {});
  const shared = [
    ['P0002', 404, 'not_found'], ['MM002', 409, 'mess_archived'], ['28000', 401, 'unauthorized'],
    ['22023', 400, 'bad_request'], ['42501', 500, 'internal_error'], ['23505', 500, 'internal_error'],
  ];
  const cases = [
    [revise, [...shared, ['MM001', 409, 'idempotency_key_conflict'], ['MM005', 409, 'plan_has_draft_revision']]],
    [edit, [...shared, ['MM004', 409, 'revision_already_published']]],
  ];
  for (const [call, rows] of cases) {
    for (const [code, status, error] of rows) {
      queryError = Object.assign(new Error('secret db detail'), { code });
      const res = await call();
      assert.deepEqual([res.status, res.data], [status, { error }], code);
    }
  }
});

test('list groups revisions by plan, names the slots and converts BIGINT strings', async () => {
  const row = { id: P, name: 'Full', isActive: true, createdAt: new Date(AT), planType: 'per_tiffin' };
  planRows = [
    { ...row, revisionId: R, revisionNo: 1, pricePaise: '7000', mealSlotIds: [1, 3], publishedAt: new Date(AT) },
    { ...row, revisionId: M, revisionNo: 2, pricePaise: '8000', mealSlotIds: [2], publishedAt: null },
  ];
  const res = await list();
  assert.equal(res.status, 200);
  assert.deepEqual(res.data.plans.length, 1);
  assert.deepEqual(res.data.plans[0].revisions, [
    { id: R, revisionNo: 1, planType: 'per_tiffin', pricePaise: 7000, mealSlots: ['breakfast', 'dinner'], publishedAt: ISO },
    { id: M, revisionNo: 2, planType: 'per_tiffin', pricePaise: 8000, mealSlots: ['lunch'], publishedAt: null },
  ]);
  assert.deepEqual(calls.map((c) => c.params), [[M, A], [M]]);
});

test('list of a mess the user does not own is 404 and reads no plans', async () => {
  owned = false;
  const res = await list();
  assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }]);
  assert.equal(calls.length, 1);
});

test('toPaise refuses anything that is not an exact positive integer', () => {
  assert.equal(toPaise('10000000'), 10_000_000);
  for (const value of ['9007199254740993', '1.5', '1e3', '', '0', '-1', 0, 1.5, null, undefined]) {
    assert.throws(() => toPaise(value), RangeError, String(value));
  }
});

test('function errors map to safe responses; anything else is a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  const shared = [
    ['P0002', 404, 'not_found'], ['MM002', 409, 'mess_archived'], ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'], ['42501', 500, 'internal_error'],
  ];
  const cases = [
    [create, [...shared, ['MM001', 409, 'idempotency_key_conflict'], ['23514', 500, 'internal_error']]],
    [publish, [...shared, ['MM003', 409, 'revision_superseded'], ['23514', 409, 'revision_has_no_meal_slots']]],
  ];
  for (const [call, rows] of cases) {
    for (const [code, status, error] of rows) {
      queryError = Object.assign(new Error('secret db detail'), { code });
      const res = await call();
      assert.deepEqual([res.status, res.data], [status, { error }], code);
    }
  }
  queryError = undefined;
  connectError = Object.assign(new Error('role cannot log in'), { code: '28000' });
  assert.equal((await create()).status, 500);
});

test('writes are rate limited per user; reads are not', async () => {
  for (let i = 0; i < 30; i++) assert.equal((await create()).status, 201);
  assert.equal((await create()).status, 429);
  assert.equal((await publish()).status, 429);
  assert.equal((await revise()).status, 429);
  assert.equal((await edit()).status, 429);
  assert.equal((await list()).status, 200);
  assert.equal((await create(BODY, { sub: M })).status, 201);
});
