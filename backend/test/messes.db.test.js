'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-011 applied and an admin login. It leaves rows behind (audit is append-only).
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
const ids = async (app, sub) => (await app.mine(sub)).data.messes.map((m) => m.id).sort();
const owned = async (user) =>
  (await pool.query('SELECT count(*)::int AS n FROM app.mess_staff WHERE user_id = $1', [user])).rows[0].n;
const statuses = (responses) => responses.map((r) => r.status).sort();

test('replay returns the same mess; another name with that key is 409', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newUser();
  const first = await app.create(a, 'Replay', 'replay-key-1');
  const again = await app.create(a, '  Replay  ', 'replay-key-1');
  assert.deepEqual([first.status, again.status], [201, 201]);
  assert.deepEqual(again.data, first.data);
  const other = await app.create(a, 'Different', 'replay-key-1');
  assert.deepEqual([other.status, other.data], [409, { error: 'idempotency_key_conflict' }]);
  assert.equal(await owned(a), 1);
});

test('each owner sees only their own messes; being a customer does not count', options, async () => {
  const app = await harness.startApp(withUserContext);
  const [a, b] = [await newUser(), await newUser()];
  const messA = (await app.create(a, 'Mess A', 'shared-key-1')).data;
  const messB = (await app.create(b, 'Mess B', 'shared-key-1')).data; // keys are per user
  assert.notEqual(messA.id, messB.id);
  await pool.query(
    "INSERT INTO app.memberships (mess_id, customer_user_id, status, joined_at) VALUES ($1, $2, 'active', now())",
    [messA.id, b]
  );
  assert.deepEqual(await ids(app, a), [messA.id]);
  assert.deepEqual(await ids(app, b), [messB.id]);
  assert.deepEqual((await app.mine(a)).data.messes, [messA]);
  await pool.query("UPDATE app.mess_staff SET status = 'revoked', revoked_at = now() WHERE user_id = $1", [a]);
  assert.deepEqual(await ids(app, a), []);
});

test('parallel calls with one key create one mess', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newUser();
  const all = await Promise.all(Array.from({ length: 8 }, () => app.create(a, 'Same', 'parallel-key-1')));
  assert.deepEqual(statuses(all), Array(8).fill(201));
  assert.equal(new Set(all.map((r) => r.data.id)).size, 1);
  assert.equal(await owned(a), 1);
});

test('parallel creates at 4 of 5: exactly one succeeds', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newUser();
  for (let i = 1; i <= 4; i++) assert.equal((await app.create(a, `M${i}`, `limit-key-${i}`)).status, 201);
  const race = await Promise.all([5, 6, 7, 8, 9].map((i) => app.create(a, `M${i}`, `limit-key-${i}`)));
  assert.deepEqual(statuses(race), [201, 409, 409, 409, 409]);
  for (const r of race.filter((x) => x.status === 409)) assert.deepEqual(r.data, { error: 'mess_limit_reached' });
  assert.equal(await owned(a), 5);
});

test('a token for a user that does not exist is 403', options, async () => {
  const app = await harness.startApp(withUserContext);
  assert.equal((await app.create(randomUUID(), 'x', 'ghost-key-1')).status, 403);
});
