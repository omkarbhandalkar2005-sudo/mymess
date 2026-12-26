'use strict';

// Real SQL. Skipped unless TEST_DATABASE_URL points to a LOCAL throwaway database that has
// migrations 001-016 applied and an admin login. It leaves rows behind (audit is append-only).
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

async function newOwner(app, { confirmed = true } = {}) {
  const id = randomUUID();
  await pool.query(
    'INSERT INTO auth.users (id, email, email_confirmed_at) VALUES ($1, $2, CASE WHEN $3::boolean THEN now() END)',
    [id, `${id}@example.invalid`, confirmed]
  );
  const mess = await app.create(id, 'Publish test', `mess-${id}`);
  assert.equal(mess.status, 201);
  return { id, messId: mess.data.id };
}

const publish = (app, user, messId, key = 'publish-key-1') =>
  app.send(`/messes/${messId}/publish`, { sub: user.id, method: 'POST', headers: { 'Idempotency-Key': key } });
const audits = async (messId) =>
  (await pool.query("SELECT count(*)::int AS n FROM app.audit_events WHERE mess_id = $1 AND action = 'mess.published'", [messId]))
    .rows[0].n;

test('publish, replay and a second key change nothing more', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newOwner(app);
  const first = await publish(app, a, a.messId);
  assert.deepEqual([first.status, first.data.id, first.data.status], [200, a.messId, 'published']);
  for (const key of ['publish-key-1', 'publish-key-2']) {
    const again = await publish(app, a, a.messId, key);
    assert.deepEqual([again.status, again.data], [200, first.data]);
  }
  assert.equal(await audits(a.messId), 1);
});

test('unconfirmed email is 409, and the same key works after confirming', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newOwner(app, { confirmed: false });
  const refused = await publish(app, a, a.messId);
  assert.deepEqual([refused.status, refused.data], [409, { error: 'email_not_confirmed' }]);
  assert.equal((await app.mine(a.id)).data.messes[0].status, 'draft');
  await pool.query('UPDATE auth.users SET email_confirmed_at = now() WHERE id = $1', [a.id]);
  assert.equal((await publish(app, a, a.messId)).status, 200);
});

test('another owner and an unknown mess get the same 404', options, async () => {
  const app = await harness.startApp(withUserContext);
  const [a, b] = [await newOwner(app), await newOwner(app)];
  for (const res of [await publish(app, b, a.messId), await publish(app, b, randomUUID())]) {
    assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }]);
  }
  assert.equal((await app.mine(a.id)).data.messes[0].status, 'draft');
  assert.equal(await audits(a.messId), 0);
});

test('an archived mess is 409', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newOwner(app);
  await pool.query("UPDATE app.messes SET status = 'archived', archived_at = now() WHERE id = $1", [a.messId]);
  const res = await publish(app, a, a.messId);
  assert.deepEqual([res.status, res.data], [409, { error: 'mess_archived' }]);
});

test('parallel publishes publish once', options, async () => {
  const app = await harness.startApp(withUserContext);
  const a = await newOwner(app);
  const all = await Promise.all(
    Array.from({ length: 8 }, (_, i) => publish(app, a, a.messId, `parallel-key-${i % 2}`))
  );
  assert.deepEqual(all.map((r) => r.status), Array(8).fill(200));
  assert.equal(new Set(all.map((r) => r.data.publishedAt)).size, 1);
  assert.equal(await audits(a.messId), 1);
});
