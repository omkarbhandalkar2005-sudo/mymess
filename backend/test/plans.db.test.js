'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-012 applied and an admin login. It leaves rows behind (audit is append-only).
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { createPool, createWithUserContext } = require('../services/db');
const { createHarness } = require('../testing/messes-harness');

const url = process.env.TEST_DATABASE_URL;
const local = url && ['localhost', '127.0.0.1'].includes(new URL(url).hostname);
const options = { skip: local ? false : 'no local TEST_DATABASE_URL' };
const BODY = { name: 'Full', planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['dinner', 'lunch'] };

let harness, pool, withUserContext;

before(async () => {
  if (!local) return;
  harness = await createHarness();
  pool = createPool({ DATABASE_URL: url, DATABASE_SSL: false });
  const inContext = createWithUserContext(pool);
  // Same privileges and RLS as the server, without needing an app_backend password.
  withUserContext = (id, fn) =>
    inContext(id, async (db) => {
      await db.query('SET LOCAL ROLE app_backend');
      return fn(db);
    });
});

after(async () => {
  harness?.close();
  await pool?.end();
});

async function newOwner(app) {
  const id = randomUUID();
  await pool.query('INSERT INTO auth.users (id) VALUES ($1)', [id]);
  const mess = await app.create(id, 'Plans test', `mess-${id}`);
  assert.equal(mess.status, 201);
  return { id, messId: mess.data.id };
}

const api = (app) => ({
  create: (user, messId, key, body = BODY) =>
    app.send(`/messes/${messId}/plans`, {
      sub: user.id,
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key },
      body: JSON.stringify(body),
    }),
  publish: (user, messId, plan) =>
    app.send(`/messes/${messId}/plans/${plan.id}/revisions/${plan.revision.id}/publish`, {
      sub: user.id,
      method: 'POST',
    }),
  list: (user, messId) => app.send(`/messes/${messId}/plans`, { sub: user.id }),
});

test('create, publish and list; repeats write nothing new', options, async () => {
  const app = await harness.startApp(withUserContext);
  const { create, publish, list } = api(app);
  const a = await newOwner(app);
  const first = await create(a, a.messId, 'plan-key-1');
  const again = await create(a, a.messId, 'plan-key-1');
  assert.deepEqual([first.status, again.status], [201, 201]);
  assert.deepEqual(again.data, first.data);
  assert.deepEqual(first.data.revision.mealSlots, ['lunch', 'dinner']);
  const other = await create(a, a.messId, 'plan-key-1', { ...BODY, pricePaise: 1 });
  assert.deepEqual([other.status, other.data], [409, { error: 'idempotency_key_conflict' }]);
  const pub = await publish(a, a.messId, first.data);
  assert.equal(pub.status, 200);
  assert.deepEqual((await publish(a, a.messId, first.data)).data, pub.data);
  const listed = await list(a, a.messId);
  assert.equal(listed.data.plans.length, 1);
  assert.deepEqual(listed.data.plans[0].revisions, [pub.data]);
});

test('another owner gets 404 on every route', options, async () => {
  const app = await harness.startApp(withUserContext);
  const { create, publish, list } = api(app);
  const [a, b] = [await newOwner(app), await newOwner(app)];
  const plan = (await create(a, a.messId, 'plan-key-1')).data;
  for (const res of [
    await create(b, a.messId, 'plan-key-1'),
    await list(b, a.messId),
    await list(b, randomUUID()),
    await publish(b, a.messId, plan),
    await publish(b, b.messId, plan),
  ]) {
    assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }]);
  }
  assert.deepEqual((await list(b, b.messId)).data, { plans: [] });
});

test('parallel creates with one key make one plan', options, async () => {
  const app = await harness.startApp(withUserContext);
  const { create, list } = api(app);
  const a = await newOwner(app);
  const all = await Promise.all(Array.from({ length: 8 }, () => create(a, a.messId, 'parallel-key-1')));
  assert.deepEqual(all.map((r) => r.status), Array(8).fill(201));
  assert.equal(new Set(all.map((r) => r.data.id)).size, 1);
  assert.equal((await list(a, a.messId)).data.plans.length, 1);
});
