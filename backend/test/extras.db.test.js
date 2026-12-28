'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-024 applied and an admin login. It leaves rows behind (audit is append-only).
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

// A published mess made with admin SQL: the routes under test are only the extras ones.
async function newMess() {
  const owner = await newUser();
  const id = randomUUID();
  await pool.query(
    "INSERT INTO app.messes (id, code, name, status, published_at) VALUES ($1, $2, 'Extras test', 'published', now())",
    [id, `X${id.slice(0, 13)}`]
  );
  await pool.query('INSERT INTO app.mess_staff (mess_id, user_id) VALUES ($1, $2)', [id, owner]);
  return { id, owner };
}

// An active member who joined 30 days ago.
async function member(mess, name = 'Cust') {
  const customer = await newUser(name);
  const id = randomUUID();
  await pool.query(
    `INSERT INTO app.memberships (id, mess_id, customer_user_id, status, joined_at)
     VALUES ($1, $2, $3, 'active', now() - interval '30 days')`,
    [id, mess.id, customer]
  );
  return { customer, id };
}

const write = (app, sub, path, body, key = randomUUID(), method = 'POST') =>
  app.send(path, {
    sub,
    method,
    headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key },
    body: JSON.stringify(body),
  });
const create = (app, mess, body = {}, key, sub = mess.owner) =>
  write(app, sub, `/messes/${mess.id}/extras`, { name: 'Curd', pricePaise: 1000, ...body }, key);
const update = (app, mess, extraId, body, key, sub = mess.owner) =>
  write(app, sub, `/messes/${mess.id}/extras/${extraId}`, body, key, 'PATCH');
const charge = (app, mess, body, key, sub = mess.owner) =>
  write(app, sub, `/messes/${mess.id}/extra-charges`, { quantity: 1, ...body }, key);
const reverse = (app, mess, ledgerEntryId, key, sub = mess.owner, reason = 'wrong entry') =>
  write(app, sub, `/messes/${mess.id}/extra-charges/${ledgerEntryId}/reverse`, { reason }, key);
const list = async (app, sub, path) => {
  const res = await app.send(path, { sub });
  assert.equal(res.status, 200, `${path}: ${res.data.error}`);
  return res.data;
};
const extras = async (app, sub, mess, query = '') => (await list(app, sub, `/messes/${mess.id}/extras${query}`)).extras;
const charges = async (app, sub, mess, query = '') =>
  (await list(app, sub, `/messes/${mess.id}/extra-charges${query}`)).extraCharges;

const notFound = (res, label) => assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], label);
const refused = (res, error, label) => assert.deepEqual([res.status, res.data], [409, { error }], label);
const ledger = async (mess) =>
  one('SELECT count(*)::int AS n, COALESCE(sum(amount_paise), 0)::int AS total FROM app.ledger_entries WHERE mess_id = $1', [mess.id]);

test('catalogue: create and update once; members see active, priced extras only', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await member(mess);
  const key = randomUUID();

  const [first, parallel] = await Promise.all([create(app, mess, {}, key), create(app, mess, {}, key)]);
  assert.equal(first.status, 201);
  assert.deepEqual(parallel.data, first.data);
  assert.deepEqual([first.data.name, first.data.pricePaise, first.data.active], ['Curd', 1000, true]);
  refused(await create(app, mess, { pricePaise: 1100 }, key), 'idempotency_key_conflict');
  refused(await create(app, mess, { name: ' curd ' }), 'extra_name_taken');
  const papad = (await create(app, mess, { name: 'Papad', pricePaise: 500 })).data;
  refused(await update(app, mess, papad.id, { name: 'CURD' }), 'extra_name_taken');

  // An extra from before 023 has no price.
  const legacy = randomUUID();
  await pool.query("INSERT INTO app.extras (id, mess_id, name, created_at) VALUES ($1, $2, 'Old', now() - interval '1 day')", [legacy, mess.id]);
  const updateKey = randomUUID();
  const off = await update(app, mess, papad.id, { active: false }, updateKey);
  assert.deepEqual([off.status, off.data.active, off.data.pricePaise], [200, false, 500]);
  assert.deepEqual((await update(app, mess, papad.id, { active: false }, updateKey)).data, off.data);

  assert.deepEqual((await extras(app, mess.owner, mess)).map((e) => e.id), [papad.id, first.data.id, legacy]);
  assert.equal((await extras(app, mess.owner, mess))[2].pricePaise, null);
  assert.deepEqual(await extras(app, c.customer, mess), [first.data]);
  assert.deepEqual((await extras(app, mess.owner, mess, `?limit=1&before=${papad.id}`)).map((e) => e.id), [first.data.id]);
  assert.equal((await app.send(`/messes/${mess.id}/extras?before=${randomUUID()}`, { sub: mess.owner })).status, 400);
});

test('a charge freezes its price; a replay and a later price change never alter it', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await member(mess);
  const curd = (await create(app, mess)).data;
  const body = { membershipId: c.id, extraId: curd.id, quantity: 3, note: 'with lunch' };
  const key = randomUUID();

  const [first, parallel] = await Promise.all([charge(app, mess, body, key), charge(app, mess, body, key)]);
  assert.equal(first.status, 201);
  assert.deepEqual(parallel.data, first.data);
  assert.deepEqual(
    [first.data.unitPricePaise, first.data.amountPaise, first.data.serviceDate, first.data.note],
    [1000, 3000, await day(), 'with lunch']
  );
  assert.equal((await update(app, mess, curd.id, { pricePaise: 1200 })).status, 200);
  assert.deepEqual((await charge(app, mess, body, key)).data, first.data);
  refused(await charge(app, mess, { ...body, quantity: 2 }, key), 'idempotency_key_conflict');
  const later = (await charge(app, mess, { membershipId: c.id, extraId: curd.id, serviceDate: await day(-7) })).data;
  assert.deepEqual([later.unitPricePaise, later.amountPaise, later.serviceDate, later.note], [1200, 1200, await day(-7), null]);

  const rows = await charges(app, mess.owner, mess);
  assert.deepEqual(
    rows.map((r) => [r.ledgerEntryId, r.unitPricePaise, r.amountPaise, r.reversedAt]).sort(),
    [[first.data.ledgerEntryId, 1000, 3000, null], [later.ledgerEntryId, 1200, 1200, null]].sort()
  );
  assert.deepEqual(await ledger(mess), { n: 2, total: 4200 });
});

test('reversing a paid charge returns the money to the payment credit, once', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await member(mess);
  const curd = (await create(app, mess)).data;
  const made = (await charge(app, mess, { membershipId: c.id, extraId: curd.id, quantity: 2 })).data;
  // There is no payment route yet.
  const payment = randomUUID();
  await pool.query(
    "INSERT INTO app.payments (id, mess_id, membership_id, amount_paise, source, recorded_by_user_id) VALUES ($1, $2, $3, 5000, 'manual', $4)",
    [payment, mess.id, c.id, mess.owner]
  );
  await pool.query(
    'INSERT INTO app.payment_allocations (mess_id, membership_id, payment_id, ledger_entry_id, amount_paise) VALUES ($1, $2, $3, $4, 2000)',
    [mess.id, c.id, payment, made.ledgerEntryId]
  );
  const credit = async () => (await one('SELECT private.payment_credit($1)::int AS c', [payment])).c;
  assert.equal(await credit(), 3000);

  const key = randomUUID();
  const [first, parallel] = await Promise.all([
    reverse(app, mess, made.ledgerEntryId, key),
    reverse(app, mess, made.ledgerEntryId, key),
  ]);
  assert.equal(first.status, 200, first.data.error);
  assert.deepEqual(parallel.data, first.data);
  assert.deepEqual([first.data.amountPaise, first.data.reversal.amountPaise], [2000, -2000]);
  assert.equal(first.data.reversalLedgerEntryId, first.data.reversal.ledgerEntryId);
  refused(await reverse(app, mess, made.ledgerEntryId), 'charge_already_reversed');
  refused(await reverse(app, mess, made.ledgerEntryId, key, mess.owner, 'another reason'), 'idempotency_key_conflict');
  notFound(await reverse(app, mess, first.data.reversal.ledgerEntryId), 'a reversal is not a charge');
  assert.equal(await credit(), 5000);
  assert.deepEqual(await ledger(mess), { n: 2, total: 0 });

  const [row] = await charges(app, c.customer, mess);
  assert.deepEqual(
    [row.ledgerEntryId, row.reversedAt, row.reversalLedgerEntryId],
    [made.ledgerEntryId, first.data.reversedAt, first.data.reversalLedgerEntryId]
  );
});

test('each refused charge has its own 409; an archived mess still allows a reversal', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await member(mess);
  const left = await member(mess);
  const curd = (await create(app, mess)).data;
  const gone = (await create(app, mess, { name: 'Gone' })).data;
  await update(app, mess, gone.id, { active: false });
  const order = { membershipId: c.id, extraId: curd.id };
  const made = (await charge(app, mess, order)).data;
  await pool.query("UPDATE app.memberships SET status = 'left', left_at = now() WHERE id = $1", [left.id]);

  refused(await charge(app, mess, { ...order, serviceDate: await day(1) }), 'service_date_not_allowed');
  refused(await charge(app, mess, { ...order, serviceDate: await day(-8) }), 'service_date_not_allowed');
  refused(await charge(app, mess, { ...order, extraId: gone.id }), 'extra_not_available');
  refused(await charge(app, mess, { ...order, membershipId: left.id }), 'membership_not_active');

  await pool.query("UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = $1", [mess.id]);
  refused(await create(app, mess, { name: 'Ghee' }), 'mess_archived');
  refused(await update(app, mess, curd.id, { pricePaise: 1 }), 'mess_archived');
  refused(await charge(app, mess, order), 'mess_archived');
  assert.equal((await extras(app, mess.owner, mess)).length, 2);
  assert.equal((await reverse(app, mess, made.ledgerEntryId)).status, 200);
  assert.deepEqual(await ledger(mess), { n: 2, total: 0 });
});

test('charge list: filters and pages; a member sees only their own, with no PII', options, async () => {
  const app = await harness.startApp(withUserContext);
  const mess = await newMess();
  const c = await member(mess, 'Cust C');
  const d = await member(mess, 'Cust D');
  const curd = (await create(app, mess)).data;
  const add = async (who, back) =>
    (await charge(app, mess, { membershipId: who.id, extraId: curd.id, serviceDate: await day(-back) })).data.ledgerEntryId;
  // Separate requests, so each has its own created_at. Newest posting comes first.
  const first = await add(c, 0);
  const second = await add(d, 3);
  const third = await add(c, 5);
  const ids = async (sub, query = '') => (await charges(app, sub, mess, query)).map((r) => r.ledgerEntryId);

  assert.deepEqual(await ids(mess.owner), [third, second, first]);
  assert.deepEqual(await ids(mess.owner, `?membershipId=${c.id}`), [third, first]);
  assert.deepEqual(await ids(mess.owner, `?from=${await day(-4)}&to=${await day(-1)}`), [second]);
  assert.deepEqual(await ids(mess.owner, `?limit=1&before=${third}`), [second]);
  assert.deepEqual(await ids(c.customer), [third, first]);
  assert.deepEqual(await ids(c.customer, `?membershipId=${c.id}&limit=1&before=${third}`), [first]);
  assert.deepEqual(await ids(d.customer), [second]);

  const rows = await charges(app, mess.owner, mess);
  assert.deepEqual(rows.map((r) => r.displayName), ['Cust C', 'Cust D', 'Cust C']);
  const text = JSON.stringify(rows);
  for (const secret of [mess.owner, c.customer, d.customer]) assert.ok(!text.includes(secret));

  notFound(await app.send(`/messes/${mess.id}/extra-charges?membershipId=${d.id}`, { sub: c.customer }), 'another member');
  for (const [sub, query] of [
    [c.customer, `?before=${second}`], // another member's charge is not a valid cursor
    [mess.owner, `?before=${randomUUID()}`],
    [mess.owner, `?from=${await day()}&to=${await day(-1)}`],
  ]) {
    assert.equal((await app.send(`/messes/${mess.id}/extra-charges${query}`, { sub })).status, 400, query);
  }
});

test('tenant isolation: strangers, members and other owners cannot cross', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newMess();
  const b = await newMess();
  const inA = await member(a);
  const inB = await member(b);
  const stranger = await newUser();
  const curdA = (await create(app, a)).data;
  const curdB = (await create(app, b)).data;
  const made = (await charge(app, a, { membershipId: inA.id, extraId: curdA.id })).data;
  const order = { membershipId: inA.id, extraId: curdA.id };

  for (const [who, sub] of [['member', inA.customer], ['owner of B', b.owner], ['member of B', inB.customer], ['stranger', stranger]]) {
    notFound(await create(app, a, { name: 'Ghee' }, randomUUID(), sub), `${who} creates`);
    notFound(await update(app, a, curdA.id, { pricePaise: 1 }, randomUUID(), sub), `${who} updates`);
    notFound(await charge(app, a, order, randomUUID(), sub), `${who} charges`);
    notFound(await reverse(app, a, made.ledgerEntryId, randomUUID(), sub), `${who} reverses`);
    if (who !== 'member') {
      notFound(await app.send(`/messes/${a.id}/extras`, { sub }), `${who} lists extras`);
      notFound(await app.send(`/messes/${a.id}/extra-charges`, { sub }), `${who} lists charges`);
    }
  }
  // The other mess's ids behind an owner's own mess id.
  notFound(await update(app, b, curdA.id, { pricePaise: 1 }), 'extra of A through B');
  notFound(await charge(app, b, order), 'member and extra of A through B');
  notFound(await charge(app, b, { membershipId: inB.id, extraId: curdA.id }), 'extra of A for a member of B');
  notFound(await charge(app, a, { membershipId: inB.id, extraId: curdA.id }), 'member of B in A');
  notFound(await charge(app, a, { membershipId: inA.id, extraId: curdB.id }), 'extra of B in A');
  notFound(await reverse(app, b, made.ledgerEntryId), 'charge of A through B');
  notFound(await app.send(`/messes/${b.id}/extra-charges?membershipId=${inA.id}`, { sub: b.owner }), 'member of A in B');
  assert.deepEqual(await charges(app, b.owner, b), []);
  assert.deepEqual(await extras(app, b.owner, b), [curdB]);
  assert.deepEqual(await ledger(a), { n: 1, total: 1000 });
  assert.deepEqual(await ledger(b), { n: 0, total: 0 });
});
