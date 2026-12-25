'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { spawn, spawnSync } = require('node:child_process');
const os = require('node:os');
const fs = require('node:fs');
const path = require('node:path');

const server = path.join(__dirname, '..', 'server.js');
// Run from an empty folder so a local .env cannot affect the test.
const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'mymess-'));
const good = {
  NODE_ENV: 'test',
  PORT: '0',
  CORS_ORIGINS: 'http://allowed.test',
  TRUST_PROXY: '0',
  SUPABASE_URL: 'http://127.0.0.1:54321',
  // Dummy local value: the smoke tests never open a database connection.
  DATABASE_URL: 'postgresql://app_backend:dummy@127.0.0.1:5432/postgres',
  SMS_PROVIDER: 'fake',
  SMS_HOOK_SECRET: `v1,whsec_${Buffer.alloc(32, 1).toString('base64')}`,
};
const base = { ...process.env };
for (const name of [...Object.keys(good), 'DATABASE_CA_CERT_PATH']) delete base[name];

const run = (vars) =>
  spawnSync(process.execPath, [server], { cwd, env: { ...base, ...vars }, encoding: 'utf8', timeout: 5000 });

test('missing env exits non-zero and names the variables', () => {
  const r = run({});
  assert.equal(r.status, 1);
  for (const name of Object.keys(good)) assert.match(r.stderr, new RegExp(name));
});

test('wildcard CORS origin is refused', () => {
  const r = run({ ...good, CORS_ORIGINS: '*' });
  assert.equal(r.status, 1);
  assert.match(r.stderr, /CORS_ORIGINS/);
});

test('bad database settings are refused without printing values', () => {
  const remote = 'postgresql://app_backend.abc:s3cretvalue@db.example.test:5432/postgres';
  const cases = [
    [{ DATABASE_URL: 'postgresql://postgres:s3cretvalue@127.0.0.1:5432/postgres' }, /DATABASE_URL/],
    [{ DATABASE_URL: `${remote}?sslmode=disable` }, /DATABASE_URL/],
    [{ DATABASE_URL: remote }, /DATABASE_CA_CERT_PATH/],
    [{ SUPABASE_URL: 'http://project.example.test' }, /SUPABASE_URL/],
    [{ SUPABASE_URL: 'https://project.example.test/' }, /SUPABASE_URL/],
  ];
  for (const [vars, name] of cases) {
    const r = run({ ...good, ...vars });
    assert.equal(r.status, 1);
    assert.match(r.stderr, name);
    assert.doesNotMatch(r.stderr, /s3cretvalue/);
  }
});

test('bad SMS settings and fake in production are refused', () => {
  const short = `v1,whsec_${Buffer.from('s3cretvalue').toString('base64')}`;
  const cases = [
    [{ SMS_PROVIDER: 'other' }, /SMS_PROVIDER/],
    [{ NODE_ENV: 'production' }, /SMS_PROVIDER/],
    [{ SMS_HOOK_SECRET: 's3cretvalue' }, /SMS_HOOK_SECRET/],
    [{ SMS_HOOK_SECRET: short }, /SMS_HOOK_SECRET/],
  ];
  for (const [vars, name] of cases) {
    const r = run({ ...good, ...vars });
    assert.equal(r.status, 1);
    assert.match(r.stderr, name);
    assert.doesNotMatch(r.stderr, /s3cretvalue|whsec_/);
  }
});

test('health, 404, CORS, body errors and rate limit', async (t) => {
  const child = spawn(process.execPath, [server], { cwd, env: { ...base, ...good } });
  t.after(() => child.kill());
  const port = await new Promise((resolve, reject) => {
    child.stdout.on('data', (d) => {
      const m = /port (\d+)/.exec(d);
      if (m) resolve(m[1]);
    });
    child.on('exit', () => reject(new Error('server exited')));
  });
  const url = `http://127.0.0.1:${port}`;

  let res = await fetch(`${url}/health`, { headers: { Origin: 'http://allowed.test' } });
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { status: 'ok' });
  assert.equal(res.headers.get('access-control-allow-origin'), 'http://allowed.test');
  assert.equal(res.headers.get('x-content-type-options'), 'nosniff');

  res = await fetch(`${url}/health`, { headers: { Origin: 'http://evil.test' } });
  assert.equal(res.headers.get('access-control-allow-origin'), null);

  res = await fetch(`${url}/nope`);
  assert.equal(res.status, 404);
  assert.deepEqual(await res.json(), { error: 'not_found' });

  // The server mounts the SMS hook: an unsigned call is refused.
  res = await fetch(`${url}/hooks/send-sms`, { method: 'POST' });
  assert.equal(res.status, 401);

  const post = (body) =>
    fetch(`${url}/health`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body });
  res = await post('{bad');
  assert.equal(res.status, 400);
  assert.deepEqual(await res.json(), { error: 'bad_request' });
  res = await post(JSON.stringify({ x: 'a'.repeat(20_000) }));
  assert.equal(res.status, 413);

  let limited = false;
  for (let i = 0; i < 110 && !limited; i++) limited = (await fetch(`${url}/health`)).status === 429;
  assert.ok(limited);
});
