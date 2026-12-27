'use strict';

// Live check of the weekly menu routes against the DEV project: node scripts/check-menu.js
// Needs check-joins.js to have run: A owns "Live check A" and B is an active member of it.
// PERMANENT: leaves one menu entry (Monday lunch) in "Live check A" and audit rows. There is no delete.
// Codes and tokens stay in memory and are never printed.
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const readline = require('node:readline');
const { Writable } = require('node:stream');
const { loadEnv } = require('../src/env');
const { createApp } = require('../src/app');
const { createPool, createWithUserContext } = require('../services/db');

try {
  process.loadEnvFile();
} catch (err) {
  if (err.code !== 'ENOENT') throw err;
}

const ok = (text) => console.log(`ok - ${text}`);

// Typed text is not echoed when hidden.
function ask(question, { hidden = false } = {}) {
  // readline redraws its line, so a visible question must be given to readline itself.
  if (hidden) process.stdout.write(question);
  const silent = new Writable({ write: (chunk, encoding, done) => done() });
  const rl = readline.createInterface({ input: process.stdin, output: hidden ? silent : process.stdout, terminal: true });
  return new Promise((resolve) => {
    rl.question(hidden ? '' : question, (answer) => {
      rl.close();
      if (hidden) process.stdout.write('\n');
      resolve(answer.trim());
    });
  });
}

async function signIn(supabaseUrl, apikey, phone, code) {
  const post = (path, body) =>
    fetch(`${supabaseUrl}/auth/v1/${path}`, {
      method: 'POST',
      headers: { apikey, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
  const sent = await post('otp', { phone });
  if (!sent.ok) throw new Error(`OTP request failed with status ${sent.status}`);
  const verified = await post('verify', { type: 'sms', phone, token: code });
  if (!verified.ok) throw new Error(`OTP verify failed with status ${verified.status}`);
  return (await verified.json()).access_token;
}

async function main() {
  const env = loadEnv(process.env);
  if (env.NODE_ENV !== 'development') throw new Error('Run only with NODE_ENV=development');

  const apikey = await ask('Publishable key (sb_publishable_..., not the secret key): ', { hidden: true });
  if (!apikey.startsWith('sb_publishable_')) throw new Error('Only a publishable key is accepted');
  const codeA = await ask('Test code for 910000000001: ', { hidden: true });
  const codeB = await ask('Test code for 910000000002: ', { hidden: true });

  const tokenA = await signIn(env.SUPABASE_URL, apikey, '910000000001', codeA);
  const tokenB = await signIn(env.SUPABASE_URL, apikey, '910000000002', codeB);
  ok('both test users signed in');

  const pool = createPool(env, { max: 3 });
  const app = createApp(env, { withUserContext: createWithUserContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}`;

  const call = async (path, token, { method = 'GET', body } = {}) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url + path, { method, headers, body: body && JSON.stringify(body) });
    return { status: res.status, data: await res.json(), cache: res.headers.get('cache-control') };
  };
  const expect = (res, status, error, step) =>
    assert.deepEqual([res.status, res.data.error], [status, error], `${step}: ${res.status} ${res.data.error}`);

  try {
    const owned = await call('/messes/mine', tokenA);
    expect(owned, 200, undefined, 'list messes of A');
    const mess = owned.data.messes.find((m) => m.name === 'Live check A');
    assert.ok(mess, '"Live check A" not found: run check-messes.js first');
    const ownedB = await call('/messes/mine', tokenB);
    expect(ownedB, 200, undefined, 'list messes of B');
    const messB = ownedB.data.messes.find((m) => m.name === 'Live check B');
    assert.ok(messB, '"Live check B" not found: run check-m2-isolation.js first');

    const menu = `/messes/${mess.id}/menu`;
    const slot = `${menu}/1/lunch`;
    const body = { description: 'Live check: chapati, bhaji, dal rice', dietaryTag: 'veg' };
    const put = (path, token, extra = body) => call(path, token, { method: 'PUT', body: extra });

    expect(await call(menu), 401, 'unauthorized', 'read without token');
    expect(await put(slot), 401, 'unauthorized', 'write without token');
    expect(await put(`${menu}/8/lunch`, tokenA), 400, 'bad_request', 'day 8');
    expect(await put(`${menu}/1/snack`, tokenA), 400, 'bad_request', 'unknown slot');
    expect(await put(slot, tokenA, { ...body, description: 'two\nlines' }), 400, 'bad_request', 'two lines');
    ok('no token 401, bad input 400');

    const set = await put(slot, tokenA);
    expect(set, 200, undefined, 'A sets the entry');
    assert.equal(set.cache, 'no-store');
    assert.deepEqual(
      [set.data.dayOfWeek, set.data.mealSlot, set.data.description, set.data.dietaryTag],
      [1, 'lunch', body.description, 'veg']
    );
    assert.deepEqual((await put(slot, tokenA)).data, set.data, 'same input changed the entry');
    ok('A set Monday lunch; a repeat changes nothing');

    const ownerList = await call(menu, tokenA);
    expect(ownerList, 200, undefined, 'owner list');
    assert.equal(ownerList.cache, 'no-store');
    assert.deepEqual(ownerList.data.menu.find((e) => e.dayOfWeek === 1 && e.mealSlot === 'lunch'), set.data);
    const memberList = await call(menu, tokenB);
    expect(memberList, 200, undefined, 'member list');
    assert.deepEqual(memberList.data, ownerList.data);
    ok('A (owner) and B (active member) read the same menu');

    expect(await put(slot, tokenB, { ...body, description: 'Intruder' }), 404, 'not_found', 'B writes to A');
    expect(await call(`/messes/${messB.id}/menu`, tokenA), 404, 'not_found', 'A reads B');
    expect(await put(`/messes/${messB.id}/menu/1/lunch`, tokenA), 404, 'not_found', 'A writes to B');
    expect(await call(`/messes/${randomUUID()}/menu`, tokenB), 404, 'not_found', 'unknown mess');
    assert.deepEqual((await call(menu, tokenA)).data, ownerList.data, 'menu changed by a refused write');
    ok('member cannot write, the other tenant and an unknown mess are 404');
    console.log('MENU CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('MENU CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
