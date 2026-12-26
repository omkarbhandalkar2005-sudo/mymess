'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-017 applied and an admin login. It leaves rows behind (audit is append-only).
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { createPool, createWithUserContext } = require('../services/db');
const { createHarness } = require('../testing/messes-harness');

const url = process.env.TEST_DATABASE_URL;
const local = url && ['localhost', '127.0.0.1'].includes(new URL(url).hostname);
const options = { skip: local ? false : 'no local TEST_DATABASE_URL' };
const PLAN = { name: 'Full', planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['lunch', 'dinner'] };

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

const post = (app, sub, path, key, body) =>
  app.send(path, {
    sub,
    method: 'POST',
    headers: { ...(key && { 'Idempotency-Key': key }), ...(body && { 'Content-Type': 'application/json' }) },
    body: body && JSON.stringify(body),
  });

async function newUser(name) {
  const id = randomUUID();
  await pool.query('INSERT INTO auth.users (id, email, email_confirmed_at) VALUES ($1, $2, now())', [
    id,
    `${id}@example.invalid`,
  ]);
  await pool.query('UPDATE app.user_profiles SET display_name = $2 WHERE user_id = $1', [id, name]);
  return id;
}

// An owner with a published mess and one published plan, all made through the routes.
async function newMess(app) {
  const owner = await newUser('Owner');
  const mess = await app.create(owner, 'Join test', `mess-${owner}`);
  const messId = mess.data.id;
  const published = await post(app, owner, `/messes/${messId}/publish`, 'publish-key-1');
  assert.equal(published.status, 200);
  const plan = await post(app, owner, `/messes/${messId}/plans`, 'plan-key-1', PLAN);
  assert.equal(plan.status, 201);
  const revisionId = plan.data.revision.id;
  const done = await post(app, owner, `/messes/${messId}/plans/${plan.data.id}/revisions/${revisionId}/publish`);
  assert.equal(done.status, 200);
  return { owner, messId, code: published.data.code, revisionId, base: `/messes/${messId}/join-requests` };
}

const join = (app, user, mess, key = 'join-key-1') =>
  post(app, user, '/join-requests', key, { messCode: mess.code, planRevisionId: mess.revisionId });
const count = async (table, messId) =>
  (await pool.query(`SELECT count(*)::int AS n FROM app.${table} WHERE mess_id = $1`, [messId])).rows[0].n;

test('request, list, approve and replay', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess(app);
  const customer = await newUser('Cust One');

  const asked = await join(app, customer, mess);
  assert.deepEqual([asked.status, asked.data.status, asked.data.pricePaise], [201, 'pending', 300000]);
  assert.deepEqual((await join(app, customer, mess)).data, asked.data);
  const again = await join(app, customer, mess, 'join-key-2');
  assert.deepEqual([again.status, again.data], [409, { error: 'join_request_pending' }]);

  const forOwner = await app.send(`${mess.base}?status=pending`, { sub: mess.owner });
  assert.equal(forOwner.status, 200);
  const [row] = forOwner.data.joinRequests;
  assert.deepEqual([row.id, row.customerName, row.mealSlots], [asked.data.id, 'Cust One', ['lunch', 'dinner']]);
  const text = JSON.stringify(forOwner.data);
  assert.ok(!text.includes(customer) && !text.includes('example.invalid'));

  const approve = (key) => post(app, mess.owner, `${mess.base}/${asked.data.id}/approve`, key);
  const [first, second] = await Promise.all([approve('approve-key-1'), approve('approve-key-1')]);
  assert.deepEqual([first.status, second.status], [200, 200]);
  assert.deepEqual(second.data, first.data);
  assert.ok(first.data.charge.amountPaise > 0 && first.data.charge.amountPaise <= 300000);
  const late = await approve('approve-key-2');
  assert.deepEqual([late.status, late.data], [409, { error: 'request_already_decided' }]);
  assert.equal(await count('memberships', mess.messId), 1);
  assert.equal(await count('ledger_entries', mess.messId), 1);

  const mine = await app.send('/join-requests/mine', { sub: customer });
  assert.deepEqual(
    mine.data.joinRequests.map((r) => [r.id, r.status, r.messCode, r.acceptedPricePaise]),
    [[asked.data.id, 'approved', mess.code, 300000]]
  );
  const overlap = await join(app, customer, mess, 'join-key-3');
  assert.deepEqual([overlap.status, overlap.data], [409, { error: 'meal_slots_overlap' }]);
});

test('reject, then ask again; pages are newest first', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess(app);
  const customer = await newUser('Cust Two');
  const first = await join(app, customer, mess);
  const reject = () => post(app, mess.owner, `${mess.base}/${first.data.id}/reject`, 'reject-key-1');
  const rejected = await reject();
  assert.deepEqual([rejected.status, rejected.data], [200, { id: first.data.id, status: 'rejected' }]);
  assert.deepEqual((await reject()).data, rejected.data);
  assert.equal(await count('memberships', mess.messId), 0);

  const second = await join(app, customer, mess, 'join-key-2');
  assert.equal(second.status, 201);
  const page = async (query) =>
    (await app.send(`/join-requests/mine?${query}`, { sub: customer })).data.joinRequests.map((r) => r.id);
  assert.deepEqual(await page('limit=1'), [second.data.id]);
  assert.deepEqual(await page(`limit=1&before=${second.data.id}`), [first.data.id]);
});

test('another owner, the customer and a stranger cannot reach a mess', options, async () => {
  const app = await harness.startApp(withUserContext);
  const [a, b] = [await newMess(app), await newMess(app)];
  const customer = await newUser('Cust Three');
  const asked = await join(app, customer, a);
  const id = asked.data.id;

  for (const res of [
    await app.send(a.base, { sub: b.owner }),
    await app.send(a.base, { sub: customer }),
    await post(app, b.owner, `${a.base}/${id}/approve`, 'other-key-1'),
    await post(app, customer, `${a.base}/${id}/approve`, 'other-key-2'),
    await post(app, b.owner, `${a.base}/${id}/reject`, 'other-key-3'),
    // Owner B's own mess, with A's request id.
    await post(app, b.owner, `${b.base}/${id}/approve`, 'other-key-4'),
    await post(app, b.owner, `${b.base}/${id}/reject`, 'other-key-5'),
    await post(app, customer, '/join-requests', 'other-key-6', { messCode: b.code, planRevisionId: a.revisionId }),
  ]) {
    assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }]);
  }
  const own = await join(app, a.owner, a, 'own-key-1');
  assert.deepEqual([own.status, own.data], [409, { error: 'own_mess' }]);
  assert.deepEqual((await app.send(a.base, { sub: a.owner })).data.joinRequests.map((r) => r.status), ['pending']);
  assert.equal((await app.send('/join-requests/mine', { sub: b.owner })).data.joinRequests.length, 0);
});

test('parallel join requests make one pending request', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess(app);
  const customer = await newUser('Cust Four');
  const all = await Promise.all(Array.from({ length: 6 }, (_, i) => join(app, customer, mess, `parallel-key-${i}`)));
  assert.equal(all.filter((r) => r.status === 201).length, 1);
  assert.equal(all.filter((r) => r.data.error === 'join_request_pending').length, 5);
  assert.equal(await count('join_requests', mess.messId), 1);
});
