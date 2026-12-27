'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-022 applied and an admin login. It leaves rows behind (audit is append-only).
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

const one = async (sql, params) => (await pool.query(sql, params)).rows[0];

async function newUser() {
  const id = randomUUID();
  await pool.query('INSERT INTO auth.users (id) VALUES ($1)', [id]);
  return id;
}

// An IST calendar date, `back` days before today, as the database sees it.
const day = async (back = 0) =>
  (await one("SELECT to_char((now() AT TIME ZONE 'Asia/Kolkata')::date - $1::int, 'YYYY-MM-DD') AS d", [back])).d;

// A published mess made with admin SQL: the routes under test are only the tiffin ones.
async function newMess() {
  const owner = await newUser();
  const id = randomUUID();
  await pool.query(
    "INSERT INTO app.messes (id, code, name, status, published_at) VALUES ($1, $2, 'Tiffin test', 'published', now())",
    [id, `T${id.slice(0, 13)}`]
  );
  await pool.query('INSERT INTO app.mess_staff (mess_id, user_id) VALUES ($1, $2)', [id, owner]);
  return { id, owner };
}

// A customer with an active subscription that started 30 days ago. slot: 2 = lunch, 3 = dinner.
async function subscriber(mess, { planType = 'per_tiffin', slot = 2, price = 7000 } = {}) {
  const customer = await newUser();
  const [membership, plan, revision, subscription] = [randomUUID(), randomUUID(), randomUUID(), randomUUID()];
  const monthly = planType === 'monthly_fixed';
  await pool.query(
    "INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at) VALUES ($1, $2, $3, 'active', now())",
    [membership, mess.id, customer]
  );
  await pool.query('INSERT INTO app.plans (id, mess_id, name) VALUES ($1, $2, $3)', [plan, mess.id, `P ${plan}`]);
  await pool.query(
    `INSERT INTO app.plan_revisions (id, plan_id, mess_id, revision_no, plan_type, monthly_fee_paise, per_tiffin_fee_paise)
     VALUES ($1, $2, $3, 1, $4, $5, $6)`,
    [revision, plan, mess.id, planType, monthly ? price : null, monthly ? null : price]
  );
  await pool.query('INSERT INTO app.plan_meal_slots (plan_revision_id, mess_id, meal_slot_id) VALUES ($1, $2, $3)', [
    revision, mess.id, slot,
  ]);
  await pool.query('UPDATE app.plan_revisions SET published_at = now() WHERE id = $1', [revision]);
  await pool.query(
    `INSERT INTO app.plan_subscriptions (id, mess_id, membership_id, plan_id, plan_revision_id, status, started_at)
     VALUES ($1, $2, $3, $4, $5, 'active', now() - interval '30 days')`,
    [subscription, mess.id, membership, plan, revision]
  );
  await pool.query(
    `INSERT INTO app.plan_subscription_slots (mess_id, membership_id, plan_subscription_id, plan_revision_id, meal_slot_id)
     VALUES ($1, $2, $3, $4, $5)`,
    [mess.id, membership, subscription, revision, slot]
  );
  return { customer, membership, subscription };
}

const record = (app, sub, messId, body, key = randomUUID()) =>
  app.send(`/messes/${messId}/tiffin-entries`, {
    sub,
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key },
    body: JSON.stringify({ mealSlot: 'lunch', ...body }),
  });
const list = (app, sub, messId, query = '') => app.send(`/messes/${messId}/tiffin-entries${query}`, { sub });
const notFound = (res, label) => assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], label);
const refused = (res, error, label) => assert.deepEqual([res.status, res.data], [409, { error }], label);
const charges = async (mess) =>
  Number((await one('SELECT count(*) AS n FROM app.ledger_entries WHERE mess_id = $1', [mess.id])).n);

test('per-tiffin: recorded and charged once; replay, parallel retry, duplicate and additional', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const body = { subscriptionId: c.subscription, serviceDate: await day() };
  const key = randomUUID();

  const [first, parallel] = await Promise.all([
    record(app, mess.owner, mess.id, body, key),
    record(app, mess.owner, mess.id, body, key),
  ]);
  assert.equal(first.status, 201);
  assert.deepEqual(parallel.data, first.data);
  assert.deepEqual(
    [first.data.membershipId, first.data.serviceDate, first.data.mealSlot, first.data.additional],
    [c.membership, body.serviceDate, 'lunch', false]
  );
  assert.equal(first.data.charge.amountPaise, 7000);
  assert.deepEqual((await record(app, mess.owner, mess.id, body, key)).data, first.data);
  assert.equal(await charges(mess), 1);

  refused(await record(app, mess.owner, mess.id, body), 'tiffin_already_recorded');
  refused(await record(app, mess.owner, mess.id, { ...body, additional: true }, key), 'idempotency_key_conflict');
  const extra = await record(app, mess.owner, mess.id, { ...body, additional: true });
  assert.deepEqual([extra.status, extra.data.additional, extra.data.charge.amountPaise], [201, true, 7000]);
  assert.equal(await charges(mess), 2);
});

test('each refused write has its own 409 and writes nothing', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const monthly = await subscriber(mess, { planType: 'monthly_fixed', slot: 3 });
  const today = await day();
  const base = { subscriptionId: c.subscription, serviceDate: today };

  const unpriced = await record(app, mess.owner, mess.id, {
    subscriptionId: monthly.subscription, serviceDate: today, mealSlot: 'dinner',
  });
  assert.deepEqual([unpriced.status, unpriced.data.charge], [201, null]);
  refused(
    await record(app, mess.owner, mess.id, {
      subscriptionId: monthly.subscription, serviceDate: today, mealSlot: 'dinner', additional: true,
    }),
    'additional_not_allowed'
  );
  refused(await record(app, mess.owner, mess.id, { ...base, serviceDate: await day(-1) }), 'service_date_not_allowed');
  refused(await record(app, mess.owner, mess.id, { ...base, serviceDate: await day(8) }), 'service_date_not_allowed');
  refused(await record(app, mess.owner, mess.id, { ...base, additional: true }), 'first_tiffin_required');
  refused(await record(app, mess.owner, mess.id, { ...base, mealSlot: 'dinner' }), 'meal_slot_not_in_subscription');

  // Ending a subscription also releases its meal slots, in the same transaction (010).
  await pool.query(
    `WITH ended AS (UPDATE app.plan_subscriptions SET status = 'ended', ended_at = now() WHERE id = $1)
     UPDATE app.plan_subscription_slots SET is_active = false, released_at = now() WHERE plan_subscription_id = $1`,
    [c.subscription]
  );
  refused(await record(app, mess.owner, mess.id, base), 'subscription_not_active');
  await pool.query("UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = $1", [mess.id]);
  refused(await record(app, mess.owner, mess.id, base), 'mess_archived');
  assert.equal(await charges(mess), 0);
});

test('list: newest first, pages, dates, and a customer sees only their own entries', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const d = await subscriber(mess);
  const [today, yesterday] = [await day(), await day(1)];
  const make = async (who, serviceDate) =>
    (await record(app, mess.owner, mess.id, { subscriptionId: who.subscription, serviceDate })).data;
  const old = await make(c, yesterday);
  const mine = await make(c, today);
  const other = await make(d, today);
  const ids = async (sub, query) => {
    const res = await list(app, sub, mess.id, query);
    assert.equal(res.status, 200, `${query}: ${res.data.error}`);
    return res.data.tiffinEntries.map((e) => e.id);
  };

  assert.deepEqual(await ids(mess.owner), [other.id, mine.id, old.id]);
  assert.deepEqual(await ids(mess.owner, `?membershipId=${c.membership}`), [mine.id, old.id]);
  assert.deepEqual(await ids(mess.owner, '?limit=2'), [other.id, mine.id]);
  assert.deepEqual(await ids(mess.owner, `?limit=2&before=${mine.id}`), [old.id]);
  assert.deepEqual(await ids(mess.owner, `?from=${today}`), [other.id, mine.id]);
  assert.deepEqual(await ids(mess.owner, `?to=${yesterday}`), [old.id]);
  assert.deepEqual(await ids(c.customer), [mine.id, old.id]);
  assert.deepEqual(await ids(c.customer, `?membershipId=${c.membership}`), [mine.id, old.id]);
  assert.deepEqual((await list(app, c.customer, mess.id)).data.tiffinEntries[0], mine);

  for (const query of [`?from=${today}&to=${yesterday}`, `?before=${randomUUID()}`]) {
    assert.equal((await list(app, mess.owner, mess.id, query)).status, 400, query);
  }
  // Another customer's entry is not a valid cursor.
  assert.equal((await list(app, c.customer, mess.id, `?before=${other.id}`)).status, 400);
});

test('tenant isolation: strangers, customers and other owners cannot cross', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newMess();
  const b = await newMess();
  const inA = await subscriber(a);
  const other = await subscriber(a);
  const inB = await subscriber(b);
  const today = await day();
  const body = { subscriptionId: inA.subscription, serviceDate: today };
  assert.equal((await record(app, a.owner, a.id, body)).status, 201);
  const stranger = await newUser();

  notFound(await record(app, inA.customer, a.id, body), 'customer writes');
  notFound(await record(app, stranger, a.id, body), 'stranger writes');
  notFound(await record(app, b.owner, a.id, body), 'owner of B writes to A');
  notFound(await record(app, a.owner, b.id, { ...body, subscriptionId: inB.subscription }), 'owner of A writes to B');
  notFound(await record(app, b.owner, b.id, body), 'owner of B uses a subscription of A');
  notFound(await record(app, a.owner, a.id, { ...body, subscriptionId: randomUUID() }), 'unknown subscription');

  notFound(await list(app, stranger, a.id), 'stranger reads');
  notFound(await list(app, b.owner, a.id), 'owner of B reads A');
  notFound(await list(app, inB.customer, a.id), 'customer of B reads A');
  notFound(await list(app, inA.customer, a.id, `?membershipId=${other.membership}`), 'customer reads another member');
  notFound(await list(app, a.owner, a.id, `?membershipId=${inB.membership}`), 'membership of B inside A');
  notFound(await list(app, a.owner, randomUUID()), 'unknown mess');

  await pool.query("UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = $1", [inA.membership]);
  notFound(await list(app, inA.customer, a.id), 'former member reads');
  assert.deepEqual((await list(app, b.owner, b.id)).data, { tiffinEntries: [] });
  assert.equal(await charges(b), 0);
});

test('a cancelled entry carries cancelledAt, and a new one for the same meal does not', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const body = { subscriptionId: c.subscription, serviceDate: await day(1) };
  const first = (await record(app, mess.owner, mess.id, body)).data;
  assert.equal(first.cancelledAt, null);

  // No route creates a past booking: insert it, then approve (links the entry) and cancel it.
  const booking = randomUUID();
  await pool.query(
    `INSERT INTO app.bookings (id, mess_id, membership_id, plan_subscription_id, plan_revision_id, service_date, meal_slot_id)
     SELECT $1, mess_id, membership_id, id, plan_revision_id, $3::date, 2 FROM app.plan_subscriptions WHERE id = $2`,
    [booking, c.subscription, body.serviceDate]
  );
  await withUserContext(mess.owner, async (db) => {
    await db.query('SELECT app.approve_booking($1, $2, $3)', [mess.id, booking, randomUUID()]);
    await db.query('SELECT app.cancel_booking($1, $2, $3)', [mess.id, booking, randomUUID()]);
  });
  const again = (await record(app, mess.owner, mess.id, body)).data;

  const entries = (await list(app, mess.owner, mess.id)).data.tiffinEntries;
  const byId = Object.fromEntries(entries.map((e) => [e.id, e.cancelledAt]));
  assert.match(byId[first.id], /^\d{4}-\d\d-\d\dT[\d:.]+Z$/);
  assert.equal(byId[again.id], null);
});
