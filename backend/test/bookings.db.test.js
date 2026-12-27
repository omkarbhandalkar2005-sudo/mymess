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

async function newUser(name) {
  const id = randomUUID();
  await pool.query('INSERT INTO auth.users (id) VALUES ($1)', [id]);
  if (name) await pool.query('UPDATE app.user_profiles SET display_name = $2 WHERE user_id = $1', [id, name]);
  return id;
}

// An IST calendar date, `ahead` days after today, as the database sees it.
const day = async (ahead = 0) =>
  (await one("SELECT to_char((now() AT TIME ZONE 'Asia/Kolkata')::date + $1::int, 'YYYY-MM-DD') AS d", [ahead])).d;

// A published mess made with admin SQL: the routes under test are only the booking ones.
async function newMess() {
  const owner = await newUser();
  const id = randomUUID();
  await pool.query(
    "INSERT INTO app.messes (id, code, name, status, published_at) VALUES ($1, $2, 'Booking test', 'published', now())",
    [id, `B${id.slice(0, 13)}`]
  );
  await pool.query('INSERT INTO app.mess_staff (mess_id, user_id) VALUES ($1, $2)', [id, owner]);
  return { id, owner };
}

async function addSubscription(mess, membership, { planType = 'per_tiffin', slot = 2, price = 7000 } = {}) {
  const [plan, revision, subscription] = [randomUUID(), randomUUID(), randomUUID()];
  const monthly = planType === 'monthly_fixed';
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
  return subscription;
}

// Ending a subscription also releases its meal slots, in the same transaction (010).
const endSubscription = (subscription) =>
  pool.query(
    `WITH ended AS (UPDATE app.plan_subscriptions SET status = 'ended', ended_at = now() WHERE id = $1)
     UPDATE app.plan_subscription_slots SET is_active = false, released_at = now() WHERE plan_subscription_id = $1`,
    [subscription]
  );

// A customer with an active subscription that started 30 days ago. slot: 2 = lunch, 3 = dinner.
async function subscriber(mess, plan) {
  const customer = await newUser('Cust');
  const membership = randomUUID();
  await pool.query(
    "INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at) VALUES ($1, $2, $3, 'active', now())",
    [membership, mess.id, customer]
  );
  return { customer, membership, subscription: await addSubscription(mess, membership, plan) };
}

// The routes cannot request a date whose window is closed, so such a booking is inserted directly.
async function pastBooking(subscription, serviceDate, slot = 2) {
  const id = randomUUID();
  await pool.query(
    `INSERT INTO app.bookings (id, mess_id, membership_id, plan_subscription_id, plan_revision_id, service_date, meal_slot_id)
     SELECT $1, mess_id, membership_id, id, plan_revision_id, $3::date, $4 FROM app.plan_subscriptions WHERE id = $2`,
    [id, subscription, serviceDate, slot]
  );
  return id;
}

const post = (app, sub, path, body, key = randomUUID()) =>
  app.send(path, {
    sub,
    method: 'POST',
    headers: { ...(body && { 'Content-Type': 'application/json' }), 'Idempotency-Key': key },
    body: body && JSON.stringify(body),
  });
// Dates from today + 2 have an open window at any time of day.
const request = async (app, mess, who, extra = {}, key) =>
  post(app, who.customer, `/messes/${mess.id}/bookings`,
    { subscriptionId: who.subscription, serviceDate: await day(2), mealSlot: 'lunch', ...extra }, key);
const act = (app, sub, messId, bookingId, action, key) =>
  post(app, sub, `/messes/${messId}/bookings/${bookingId}/${action}`, undefined, key);
const notFound = (res, label) => assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], label);
const refused = (res, error, label) => assert.deepEqual([res.status, res.data], [409, { error }], label);
const ledger = async (mess) =>
  one('SELECT count(*)::int AS n, COALESCE(sum(amount_paise), 0)::int AS total FROM app.ledger_entries WHERE mess_id = $1', [mess.id]);

test('per-tiffin: request, approve and cancel each happen once; the charge is reversed', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const key = randomUUID();

  const [first, parallel] = await Promise.all([request(app, mess, c, {}, key), request(app, mess, c, {}, key)]);
  assert.equal(first.status, 201);
  assert.deepEqual(parallel.data, first.data);
  assert.deepEqual(
    [first.data.membershipId, first.data.serviceDate, first.data.status, first.data.tiffinEntryId],
    [c.membership, await day(2), 'pending', null]
  );
  refused(await request(app, mess, c), 'booking_already_exists');
  refused(await request(app, mess, c, { serviceDate: await day(3) }, key), 'idempotency_key_conflict');
  const id = first.data.id;

  const approveKey = randomUUID();
  const approved = await act(app, mess.owner, mess.id, id, 'approve', approveKey);
  assert.deepEqual([approved.status, approved.data.status, approved.data.charge.amountPaise], [200, 'approved', 7000]);
  assert.deepEqual((await act(app, mess.owner, mess.id, id, 'approve', approveKey)).data, approved.data);
  refused(await act(app, mess.owner, mess.id, id, 'approve'), 'booking_state_conflict');
  refused(await act(app, mess.owner, mess.id, id, 'reject'), 'booking_state_conflict');
  assert.deepEqual(await ledger(mess), { n: 1, total: 7000 });

  const cancelKey = randomUUID();
  const cancelled = await act(app, c.customer, mess.id, id, 'cancel', cancelKey);
  assert.deepEqual([cancelled.status, cancelled.data.status, cancelled.data.reversal.amountPaise], [200, 'cancelled', -7000]);
  assert.deepEqual((await act(app, c.customer, mess.id, id, 'cancel', cancelKey)).data, cancelled.data);
  refused(await act(app, c.customer, mess.id, id, 'cancel'), 'booking_state_conflict');
  assert.deepEqual(await ledger(mess), { n: 2, total: 0 });

  const entries = (await app.send(`/messes/${mess.id}/tiffin-entries`, { sub: c.customer })).data.tiffinEntries;
  assert.equal(entries.length, 1);
  assert.equal(typeof entries[0].cancelledAt, 'string');
});

test('monthly-fixed has no charge; reject charges nothing and frees the slot', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess, { planType: 'monthly_fixed' });
  const first = (await request(app, mess, c)).data;
  const rejected = await act(app, mess.owner, mess.id, first.id, 'reject');
  assert.deepEqual([rejected.status, rejected.data.status], [200, 'rejected']);
  const second = (await request(app, mess, c)).data;
  assert.equal((await act(app, mess.owner, mess.id, second.id, 'approve')).data.charge, null);
  assert.equal((await act(app, mess.owner, mess.id, second.id, 'cancel')).data.reversal, null);
  assert.deepEqual(await ledger(mess), { n: 0, total: 0 });
});

test('after the cut-off only the owner can cancel; a recorded tiffin is linked, not charged again', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const serviceDate = await day(-1);
  const entry = await post(app, mess.owner, `/messes/${mess.id}/tiffin-entries`,
    { subscriptionId: c.subscription, serviceDate, mealSlot: 'lunch' });
  assert.equal(entry.status, 201);
  const id = await pastBooking(c.subscription, serviceDate);
  const approved = await act(app, mess.owner, mess.id, id, 'approve');
  assert.equal(approved.data.tiffinEntryId, entry.data.id);
  assert.deepEqual(await ledger(mess), { n: 1, total: 7000 });
  refused(await act(app, c.customer, mess.id, id, 'cancel'), 'booking_window_closed');
  assert.equal((await act(app, mess.owner, mess.id, id, 'cancel')).status, 200);
  assert.deepEqual(await ledger(mess), { n: 2, total: 0 });
});

test('each refused request or approval has its own 409', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);

  refused(await request(app, mess, c, { serviceDate: await day(8) }), 'booking_window_closed');
  refused(await request(app, mess, c, { serviceDate: await day(-1) }), 'booking_window_closed');
  refused(await request(app, mess, c, { mealSlot: 'dinner' }), 'meal_slot_not_in_subscription');
  const late = await pastBooking(c.subscription, await day(-8));
  refused(await act(app, mess.owner, mess.id, late, 'approve'), 'service_date_not_allowed');

  // A tiffin recorded on the old subscription blocks a booking of the new one for that meal.
  const serviceDate = await day(-1);
  await post(app, mess.owner, `/messes/${mess.id}/tiffin-entries`,
    { subscriptionId: c.subscription, serviceDate, mealSlot: 'lunch' });
  await endSubscription(c.subscription);
  const next = await addSubscription(mess, c.membership);
  refused(await act(app, mess.owner, mess.id, await pastBooking(next, serviceDate), 'approve'), 'tiffin_already_recorded');

  refused(await request(app, mess, c), 'subscription_not_active');
  await pool.query("UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = $1", [mess.id]);
  refused(await request(app, mess, { ...c, subscription: next }), 'mess_archived');
  assert.deepEqual(await ledger(mess), { n: 1, total: 7000 });
});

test('lists: newest date first, filters, pages; the owner sees a display name only', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const d = await subscriber(mess);
  const [d2, d3] = [await day(2), await day(3)];
  const early = (await request(app, mess, c, { serviceDate: d2 })).data;
  const later = (await request(app, mess, c, { serviceDate: d3 })).data;
  const other = (await request(app, mess, d, { serviceDate: d2 })).data;
  await act(app, mess.owner, mess.id, other.id, 'reject');
  const get = async (sub, path) => {
    const res = await app.send(`/messes/${mess.id}/bookings${path}`, { sub });
    assert.equal(res.status, 200, `${path}: ${res.data.error}`);
    return res.data.bookings;
  };
  const ids = async (sub, path) => (await get(sub, path)).map((b) => b.id);

  assert.deepEqual(await ids(mess.owner, ''), [later.id, other.id, early.id]);
  assert.deepEqual(await ids(mess.owner, '?status=pending'), [later.id, early.id]);
  assert.deepEqual(await ids(mess.owner, `?from=${d3}`), [later.id]);
  assert.deepEqual(await ids(mess.owner, `?to=${d2}`), [other.id, early.id]);
  assert.deepEqual(await ids(mess.owner, `?limit=1&before=${later.id}`), [other.id]);
  assert.deepEqual(await ids(c.customer, '/mine'), [later.id, early.id]);
  assert.deepEqual(await ids(c.customer, `/mine?limit=1&before=${later.id}`), [early.id]);
  const [row] = await get(mess.owner, '?limit=1');
  assert.deepEqual(row, { ...later, displayName: 'Cust' });

  for (const [sub, path] of [
    [mess.owner, `?from=${d3}&to=${d2}`],
    [mess.owner, `?before=${randomUUID()}`],
    [c.customer, `/mine?before=${other.id}`], // another customer's booking is not a valid cursor
  ]) {
    assert.equal((await app.send(`/messes/${mess.id}/bookings${path}`, { sub })).status, 400, path);
  }
});

test('tenant isolation: strangers, other customers and other owners cannot cross', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newMess();
  const b = await newMess();
  const inA = await subscriber(a);
  const other = await subscriber(a);
  const inB = await subscriber(b);
  const stranger = await newUser();
  const pending = (await request(app, a, inA)).data;
  const approved = (await request(app, a, inA, { serviceDate: await day(3) })).data;
  assert.equal((await act(app, a.owner, a.id, approved.id, 'approve')).status, 200);

  notFound(await request(app, a, { customer: stranger, subscription: inA.subscription }), 'stranger requests');
  notFound(await request(app, a, { customer: a.owner, subscription: inA.subscription }), 'owner requests');
  notFound(await request(app, a, { ...other, subscription: inA.subscription }), 'another member’s subscription');
  notFound(await request(app, b, { ...inB, subscription: inA.subscription }), 'subscription of A inside B');

  for (const [who, sub] of [['customer', inA.customer], ['other customer', other.customer], ['owner of B', b.owner], ['stranger', stranger]]) {
    for (const action of ['approve', 'reject']) notFound(await act(app, sub, a.id, pending.id, action), `${who} ${action}`);
  }
  for (const [who, sub] of [['other customer', other.customer], ['owner of B', b.owner], ['customer of B', inB.customer], ['stranger', stranger]]) {
    notFound(await act(app, sub, a.id, approved.id, 'cancel'), `${who} cancels`);
    notFound(await app.send(`/messes/${a.id}/bookings`, { sub }), `${who} lists`);
  }
  for (const action of ['approve', 'reject', 'cancel']) {
    notFound(await act(app, b.owner, b.id, pending.id, action), `A booking through B: ${action}`);
  }
  notFound(await app.send(`/messes/${a.id}/bookings`, { sub: inA.customer }), 'customer lists all');
  notFound(await app.send(`/messes/${a.id}/bookings/mine`, { sub: inB.customer }), 'customer of B reads mine in A');
  assert.deepEqual((await app.send(`/messes/${a.id}/bookings/mine`, { sub: other.customer })).data, { bookings: [] });
  assert.deepEqual((await app.send(`/messes/${b.id}/bookings`, { sub: b.owner })).data, { bookings: [] });
  assert.deepEqual(await ledger(b), { n: 0, total: 0 });
});
