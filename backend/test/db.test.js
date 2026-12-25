'use strict';

// Fake pool: checks the transaction logic without a database.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createWithUserContext } = require('../services/db');

const ID = '11111111-2222-4333-8444-555555555555';

function fakePool({ failOn, commitCommand = 'COMMIT' } = {}) {
  const log = { connects: 0, queries: [], released: [] };
  const client = {
    async query(sql, params) {
      log.queries.push([sql, params]);
      if (sql === failOn) throw new Error(`${sql} failed`);
      return { command: sql === 'COMMIT' ? commitCommand : sql };
    },
    release: (err) => log.released.push(err),
  };
  const pool = {
    async connect() {
      log.connects += 1;
      return client;
    },
  };
  return { log, run: createWithUserContext(pool) };
}
const sqls = (log) => log.queries.map(([sql]) => sql.split(' ')[0]);

test('success: begin, context, fn, commit, release', async () => {
  const { log, run } = fakePool();
  assert.equal(await run(ID, async () => 42), 42);
  assert.deepEqual(sqls(log), ['BEGIN', 'SET', 'SELECT', 'COMMIT']);
  assert.deepEqual(log.queries[2][1], [ID]);
  assert.deepEqual(log.released, [undefined]);
});

test('invalid userId never touches the pool', async () => {
  const { log, run } = fakePool();
  for (const bad of [undefined, '', 'abc', `${ID}'; --`, ` ${ID}`, 42]) {
    await assert.rejects(run(bad, async () => {}), TypeError);
  }
  assert.equal(log.connects, 0);
});

test('error in fn: rollback, rethrow, release', async () => {
  const { log, run } = fakePool();
  const boom = new Error('boom');
  await assert.rejects(run(ID, async () => Promise.reject(boom)), boom);
  assert.equal(sqls(log).at(-1), 'ROLLBACK');
  assert.deepEqual(log.released, [undefined]);
});

test('failed rollback destroys the client and keeps the original error', async () => {
  const { log, run } = fakePool({ failOn: 'ROLLBACK' });
  await assert.rejects(run(ID, async () => Promise.reject(new Error('boom'))), /boom/);
  assert.equal(log.released.length, 1);
  assert.ok(log.released[0] instanceof Error);
});

test('COMMIT that turns into ROLLBACK is reported as an error', async () => {
  const { run } = fakePool({ commitCommand: 'ROLLBACK' });
  await assert.rejects(run(ID, async () => 1), /rolled back/);
});
