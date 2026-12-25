'use strict';

const { Pool } = require('pg');

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function createPool(env, overrides = {}) {
  const pool = new Pool({
    connectionString: env.DATABASE_URL,
    ssl: env.DATABASE_SSL,
    max: 5,
    connectionTimeoutMillis: 10_000,
    idleTimeoutMillis: 30_000,
    query_timeout: 15_000,
    ...overrides,
  });
  // An idle client can lose its connection. Without this listener the process would crash.
  pool.on('error', (err) => console.error('Idle database client error:', err.code || err.message));
  // A checked-out client has no listener from pg. Without one, a dropped connection crashes the process.
  pool.on('connect', (client) => {
    client.on('error', (err) => console.error('Database client error:', err.code || err.message));
  });
  return pool;
}

function createWithUserContext(pool) {
  return async function withUserContext(userId, fn) {
    if (typeof userId !== 'string' || !UUID.test(userId)) throw new TypeError('userId must be a UUID');

    const client = await pool.connect();
    let brokenBy; // set only if ROLLBACK fails
    try {
      await client.query('BEGIN');
      await client.query("SET LOCAL statement_timeout = '10s'");
      await client.query("SELECT set_config('app.user_id', $1, true)", [userId]);
      const result = await fn(client);
      const commit = await client.query('COMMIT');
      // PostgreSQL answers COMMIT with ROLLBACK if a query failed and fn swallowed the error.
      if (commit.command !== 'COMMIT') throw new Error('Transaction was rolled back');
      return result;
    } catch (err) {
      try {
        await client.query('ROLLBACK');
      } catch (rollbackError) {
        brokenBy = rollbackError;
      }
      throw err;
    } finally {
      // Passing an error destroys the connection, so a dirty one never returns to the pool.
      client.release(brokenBy);
    }
  };
}

module.exports = { createPool, createWithUserContext };
