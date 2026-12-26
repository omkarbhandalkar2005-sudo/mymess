'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-018 applied and an admin login. It leaves rows behind (audit is append-only).
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { createPool, createWithUserContext } = require('../services/db');
const { createHarness } = require('../testing/messes-harness');

const url = process.env.TEST_DATABASE_URL;
const local = url && ['localhost', '127.0.0.1'].includes(new URL(url).hostname);
const options = { skip: local ? false : 'no local TEST_DATABASE_URL' };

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

async function newUser() {
  const id = randomUUID();
  await pool.query('INSERT INTO auth.users (id, email, email_confirmed_at) VALUES ($1, $2, now())', [
    id,
    `${id}@example.invalid`,
  ]);
  return id;
}

// An owner with a draft mess, made through the route.
async function newMess(app) {
  const owner = await newUser();
  const made = await app.create(owner, 'Lookup test', `mess-${owner}`);
  assert.equal(made.status, 201);
  return { owner, id: made.data.id, code: made.data.code };
}

const publishMess = async (app, mess) =>
  assert.equal((await post(app, mess.owner, `/messes/${mess.id}/publish`, 'publish-key-1')).status, 200);

async function newPlan(app, mess, name, key, { publish = true } = {}) {
  const body = { name, planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['dinner', 'lunch'] };
  const made = await post(app, mess.owner, `/messes/${mess.id}/plans`, key, body);
  assert.equal(made.status, 201);
  const plan = { id: made.data.id, revisionId: made.data.revision.id };
  if (publish) {
    const path = `/messes/${mess.id}/plans/${plan.id}/revisions/${plan.revisionId}/publish`;
    assert.equal((await post(app, mess.owner, path)).status, 200);
  }
  return plan;
}

const lookup = (app, sub, code) => app.send(`/messes/lookup/${code}`, { sub });

test('a customer sees published plans and can join with the returned revision', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess(app);
  await publishMess(app, mess);
  const plan = await newPlan(app, mess, 'Full', 'plan-key-1');
  await newPlan(app, mess, 'Draft only', 'plan-key-2', { publish: false });
  const closed = await newPlan(app, mess, 'Closed', 'plan-key-3');
  await pool.query('UPDATE app.plans SET is_active = false WHERE id = $1', [closed.id]);
  const customer = await newUser();

  const res = await lookup(app, customer, mess.code.toLowerCase());
  assert.equal(res.status, 200);
  assert.deepEqual(res.data, {
    id: mess.id,
    code: mess.code,
    name: 'Lookup test',
    plans: [{
      id: plan.id, name: 'Full', planRevisionId: plan.revisionId, planType: 'monthly_fixed',
      pricePaise: 300000, mealSlots: ['lunch', 'dinner'],
    }],
  });
  const asked = await post(app, customer, '/join-requests', 'join-key-1', {
    messCode: res.data.code,
    planRevisionId: res.data.plans[0].planRevisionId,
  });
  assert.equal(asked.status, 201);
});

test('unknown, draft and archived codes give the same 404', options, async () => {
  const app = await harness.startApp(withUserContext);
  const draft = await newMess(app);
  const archived = await newMess(app);
  await publishMess(app, archived);
  await pool.query("UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = $1", [archived.id]);
  const customer = await newUser();

  // 0 is not in the code alphabet, so this code never exists.
  for (const [sub, code] of [[customer, 'ZZZZ00'], [customer, draft.code], [draft.owner, draft.code], [customer, archived.code]]) {
    const res = await lookup(app, sub, code);
    assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], code);
  }
});

test('a token for a user that does not exist is 403', options, async () => {
  const app = await harness.startApp(withUserContext);
  const res = await lookup(app, randomUUID(), 'ZZZZ00');
  assert.deepEqual([res.status, res.data], [403, { error: 'forbidden' }]);
});
