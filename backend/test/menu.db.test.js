'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-019 applied and an admin login. It leaves rows behind (audit is append-only).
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

async function newUser() {
  const id = randomUUID();
  await pool.query('INSERT INTO auth.users (id) VALUES ($1)', [id]);
  return id;
}

// An owner with a draft mess, made through the route.
async function newMess(app) {
  const owner = await newUser();
  const made = await app.create(owner, 'Menu test', `mess-${owner}`);
  assert.equal(made.status, 201);
  return { owner, id: made.data.id };
}

async function member(mess, status) {
  const id = await newUser();
  await pool.query(
    `INSERT INTO app.memberships (mess_id, customer_user_id, status, joined_at, left_at)
     VALUES ($1, $2, $3::text, CASE WHEN $3::text <> 'pending' THEN now() END,
             CASE WHEN $3::text = 'left' THEN now() END)`,
    [mess.id, id, status]
  );
  return id;
}

const put = (app, sub, messId, path, description, dietaryTag = 'veg') =>
  app.send(`/messes/${messId}/menu/${path}`, {
    sub,
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ description, dietaryTag }),
  });
const list = (app, sub, messId) => app.send(`/messes/${messId}/menu`, { sub });
const notFound = (res, label) => assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], label);

test('the owner sets and replaces entries; owner and active customer read them in order', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess(app);
  const customer = await member(mess, 'active');
  assert.deepEqual((await list(app, mess.owner, mess.id)).data, { menu: [] });

  await put(app, mess.owner, mess.id, '7/breakfast', 'Poha');
  await put(app, mess.owner, mess.id, '1/dinner', 'Chicken thali', 'non_veg');
  const first = await put(app, mess.owner, mess.id, '1/lunch', '  चपाती, भाजी  ');
  assert.equal(first.status, 200);
  assert.equal(first.data.description, 'चपाती, भाजी');
  assert.deepEqual((await put(app, mess.owner, mess.id, '1/lunch', 'चपाती, भाजी')).data, first.data);
  const replaced = await put(app, mess.owner, mess.id, '1/lunch', '🍛'.repeat(500), 'both');
  assert.equal(replaced.status, 200);

  const res = await list(app, mess.owner, mess.id);
  assert.equal(res.status, 200);
  assert.deepEqual(res.data.menu.map((e) => `${e.dayOfWeek} ${e.mealSlot}`), ['1 lunch', '1 dinner', '7 breakfast']);
  assert.deepEqual(res.data.menu[0], replaced.data);
  assert.deepEqual((await list(app, customer, mess.id)).data, res.data);
});

test('tenant isolation: strangers, customers and other owners cannot cross', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newMess(app);
  const b = await newMess(app);
  assert.equal((await put(app, a.owner, a.id, '1/lunch', 'Menu of A')).status, 200);
  const customer = await member(a, 'active');
  const left = await member(a, 'left');
  const pending = await member(a, 'pending');
  const stranger = await newUser();

  for (const [label, sub] of [['left', left], ['pending', pending], ['stranger', stranger], ['owner of B', b.owner]]) {
    notFound(await list(app, sub, a.id), `${label} reads`);
    notFound(await put(app, sub, a.id, '1/lunch', 'Intruder'), `${label} writes`);
  }
  notFound(await put(app, customer, a.id, '1/lunch', 'Intruder'), 'customer writes');
  notFound(await list(app, customer, b.id), 'customer of A reads B');
  notFound(await list(app, a.owner, b.id), 'owner of A reads B');
  notFound(await put(app, a.owner, b.id, '1/lunch', 'Intruder'), 'owner of A writes B');
  notFound(await list(app, a.owner, randomUUID()), 'unknown mess');

  assert.deepEqual((await list(app, a.owner, a.id)).data.menu.map((e) => e.description), ['Menu of A']);
  assert.deepEqual((await list(app, b.owner, b.id)).data, { menu: [] });
});

test('an archived mess is read only, and an unknown token user is 403', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess(app);
  assert.equal((await put(app, mess.owner, mess.id, '2/dinner', 'Khichdi')).status, 200);
  await pool.query("UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = $1", [mess.id]);

  const res = await put(app, mess.owner, mess.id, '2/dinner', 'Dal rice');
  assert.deepEqual([res.status, res.data], [409, { error: 'mess_archived' }]);
  assert.equal((await list(app, mess.owner, mess.id)).data.menu[0].description, 'Khichdi');

  const ghost = await list(app, randomUUID(), mess.id);
  assert.ok([403, 404].includes(ghost.status), `ghost user: ${ghost.status}`);
});
