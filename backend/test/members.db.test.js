'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-021 applied and an admin login. It leaves rows behind (audit is append-only).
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
    "INSERT INTO app.messes (id, code, name, status, published_at) VALUES ($1, $2, 'Members test', 'published', now())",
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

const list = (app, sub, messId, query = '') => app.send(`/messes/${messId}/members${query}`, { sub });
const notFound = (res, label) => assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], label);
const setName = (userId, name) =>
  pool.query('UPDATE app.user_profiles SET display_name = $2 WHERE user_id = $1', [userId, name]);

test('the owner sees members with active subscriptions, and no contact detail or user id', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  assert.deepEqual((await list(app, mess.owner, mess.id)).data, { members: [] });
  const c = await subscriber(mess);
  await setName(c.customer, 'Cust C');

  const res = await list(app, mess.owner, mess.id);
  assert.equal(res.status, 200);
  assert.equal(res.data.members.length, 1);
  const [member] = res.data.members;
  assert.deepEqual(Object.keys(member).sort(), ['displayName', 'joinedAt', 'membershipId', 'status', 'subscriptions']);
  assert.deepEqual([member.membershipId, member.displayName, member.status], [c.membership, 'Cust C', 'active']);
  const [sub] = member.subscriptions;
  assert.deepEqual(
    [sub.subscriptionId, sub.planType, sub.mealSlots, sub.status, sub.startDate, sub.endDate],
    [c.subscription, 'per_tiffin', ['lunch'], 'active', await day(30), null]
  );
  assert.ok(!JSON.stringify(res.data).includes(c.customer), 'user id leaked');

  // The listed id is what the tiffin write route takes.
  const made = await app.send(`/messes/${mess.id}/tiffin-entries`, {
    sub: mess.owner,
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'Idempotency-Key': randomUUID() },
    body: JSON.stringify({ subscriptionId: sub.subscriptionId, serviceDate: await day(), mealSlot: sub.mealSlots[0] }),
  });
  assert.equal(made.status, 201);
});

test('status filter, pages, and ended subscriptions are left out', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await subscriber(mess);
  const d = await subscriber(mess);
  await pool.query("UPDATE app.memberships SET created_at = now() - interval '1 hour' WHERE id = $1", [c.membership]);
  const ids = async (query) => {
    const res = await list(app, mess.owner, mess.id, query);
    assert.equal(res.status, 200, `${query}: ${res.data.error}`);
    return res.data.members.map((m) => m.membershipId);
  };
  assert.deepEqual(await ids(''), [d.membership, c.membership]);
  assert.deepEqual(await ids('?limit=1'), [d.membership]);
  assert.deepEqual(await ids(`?limit=1&before=${d.membership}`), [c.membership]);
  assert.deepEqual(await ids(`?before=${c.membership}`), []);

  await pool.query(
    `WITH ended AS (UPDATE app.plan_subscriptions SET status = 'ended', ended_at = now() WHERE id = $1),
          released AS (UPDATE app.plan_subscription_slots SET is_active = false, released_at = now()
                        WHERE plan_subscription_id = $1)
     UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = $2`,
    [c.subscription, c.membership]
  );
  assert.deepEqual(await ids('?status=active'), [d.membership]);
  assert.deepEqual(await ids('?status=left'), [c.membership]);
  const left = (await list(app, mess.owner, mess.id, '?status=left')).data.members[0];
  assert.deepEqual(left.subscriptions, []);
  assert.equal((await list(app, mess.owner, mess.id, `?before=${randomUUID()}`)).status, 400);
});

test('tenant isolation: only the active owner of that mess can list', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newMess();
  const b = await newMess();
  const inA = await subscriber(a);
  const inB = await subscriber(b);

  notFound(await list(app, inA.customer, a.id), 'member of A');
  notFound(await list(app, b.owner, a.id), 'owner of B');
  notFound(await list(app, inB.customer, a.id), 'member of B');
  notFound(await list(app, await newUser(), a.id), 'stranger');
  notFound(await list(app, a.owner, b.id), 'owner of A reads B');
  notFound(await list(app, a.owner, randomUUID()), 'unknown mess');
  // A membership of B is not a cursor inside A.
  assert.equal((await list(app, a.owner, a.id, `?before=${inB.membership}`)).status, 400);
  assert.deepEqual((await list(app, b.owner, b.id)).data.members.map((m) => m.membershipId), [inB.membership]);

  await pool.query("UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE mess_id = $1", [a.id]);
  notFound(await list(app, a.owner, a.id), 'revoked owner');
});
