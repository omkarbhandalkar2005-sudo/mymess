'use strict';

// Live check against the DEV database: npm run test:db. Writes nothing.
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { loadEnv } = require('../src/env');
const { createPool, createWithUserContext } = require('../services/db');

try {
  process.loadEnvFile();
} catch (err) {
  if (err.code !== 'ENOENT') throw err;
}

const env = loadEnv(process.env);
// One connection only, so every step reuses it and a leak would be visible.
const pool = createPool(env, { max: 1 });
const withUserContext = createWithUserContext(pool);
const context = async (db) =>
  (await db.query("SELECT current_setting('app.user_id', true) AS v, pg_backend_pid() AS pid")).rows[0];
const ok = (text) => console.log(`ok - ${text}`);

async function main() {
  const role = (
    await pool.query(
      'SELECT current_user AS name, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user'
    )
  ).rows[0];
  assert.deepEqual(role, { name: 'app_backend', rolsuper: false, rolbypassrls: false });
  ok('connected as app_backend (no superuser, no BYPASSRLS)');

  const id = randomUUID();
  const inside = await withUserContext(id, async (db) => {
    const { rows } = await db.query('SELECT count(*)::int AS n FROM app.user_profiles');
    assert.equal(rows[0].n, 0);
    return context(db);
  });
  assert.equal(inside.v, id);
  ok('context is set inside the transaction; unknown user sees 0 profiles');

  let after = await context(pool);
  assert.equal(after.pid, inside.pid, 'expected the same server connection (use the session pooler)');
  assert.ok(!after.v, 'context leaked after COMMIT');
  ok('context is empty after COMMIT on the same connection');

  const boom = new Error('boom');
  await assert.rejects(
    withUserContext(id, async (db) => {
      // Session-level setting: it survives only if the transaction is NOT rolled back.
      await db.query("SELECT set_config('app.probe', 'dirty', false)");
      throw boom;
    }),
    boom
  );
  const probe = (await pool.query("SELECT current_setting('app.probe', true) AS v")).rows[0].v;
  after = await context(pool);
  assert.ok(!probe, 'ROLLBACK did not happen');
  assert.ok(!after.v, 'context leaked after ROLLBACK');
  ok('error rolls back and leaves no context');

  await assert.rejects(
    withUserContext(id, async (db) => db.query('SELECT 1/0').catch(() => {})),
    /rolled back/
  );
  await assert.rejects(withUserContext(id, (db) => db.query('SELECT nope')), { code: '42703' });
  assert.equal((await withUserContext(id, context)).v, id);
  assert.equal(pool.totalCount, 1);
  ok('connection stays usable after failed queries');
  console.log('DB CHECK PASSED');
}

main()
  .catch((err) => {
    console.error('DB CHECK FAILED:', err.code || '', err.message);
    process.exitCode = 1;
  })
  .finally(() => pool.end());
