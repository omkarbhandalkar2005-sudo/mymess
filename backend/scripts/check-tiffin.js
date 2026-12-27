'use strict';

// Live check of the tiffin entry routes against the DEV project: node scripts/check-tiffin.js
// Needs check-joins.js and check-m2-isolation.js to have run: A owns "Live check A", B has an approved
// monthly-fixed join request there, and B owns "Live check B".
// PERMANENT (only after you type RECORD): one unpriced tiffin entry per IST day in "Live check A",
// with its idempotency and audit rows. No ledger row. There is no delete.
// A rerun on the same day replays the same entry. Codes and tokens stay in memory and are never printed.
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

  const call = async (path, token, { method = 'GET', key, body } = {}) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    if (key) headers['Idempotency-Key'] = key;
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url + path, { method, headers, body: body && JSON.stringify(body) });
    return { status: res.status, data: await res.json(), cache: res.headers.get('cache-control') };
  };
  const expect = (res, status, error, step) =>
    assert.deepEqual([res.status, res.data.error], [status, error], `${step}: ${res.status} ${res.data.error}`);
  // An IST calendar date, `ahead` days after today.
  const istDay = (ahead = 0) =>
    new Date(Date.now() + ahead * 86_400_000).toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });

  try {
    const findMess = async (token, name, hint) => {
      const owned = await call('/messes/mine', token);
      expect(owned, 200, undefined, 'list messes');
      const mess = owned.data.messes.find((m) => m.name === name);
      assert.ok(mess, `"${name}" not found: run ${hint} first`);
      return mess;
    };
    const mess = await findMess(tokenA, 'Live check A', 'check-messes.js');
    const messB = await findMess(tokenB, 'Live check B', 'check-m2-isolation.js');

    // No route lists subscription ids yet. Replaying the approval of check-joins.js returns the
    // stored response, which has the id, and writes nothing.
    const mine = await call('/join-requests/mine?limit=100', tokenB);
    expect(mine, 200, undefined, 'join requests of B');
    const request = mine.data.joinRequests.find(
      (r) => r.messId === mess.id && r.status === 'approved' && r.planType === 'monthly_fixed'
    );
    assert.ok(request, 'B has no approved monthly-fixed request in "Live check A": run check-joins.js first');
    const approval = await call(`/messes/${mess.id}/join-requests/${request.id}/approve`, tokenA, {
      method: 'POST',
      key: 'live-approve-a-v1',
    });
    expect(approval, 200, undefined, 'replay of the approval');
    const { subscriptionId, membershipId } = approval.data;
    const mealSlot = request.mealSlots[0];
    const otherSlot = ['breakfast', 'lunch', 'dinner'].find((s) => !request.mealSlots.includes(s));
    ok('found the subscription of B');

    const entries = `/messes/${mess.id}/tiffin-entries`;
    const today = istDay();
    const key = `live-tiffin-${today}-v1`;
    const body = { subscriptionId, serviceDate: today, mealSlot };
    const record = (token, idempotencyKey, extra = {}, path = entries) =>
      call(path, token, { method: 'POST', key: idempotencyKey, body: { ...body, ...extra } });
    const refusedKey = () => `live-tiffin-refused-${randomUUID()}`; // refused writes store nothing

    expect(await call(entries), 401, 'unauthorized', 'read without token');
    expect(await record(undefined, key), 401, 'unauthorized', 'write without token');
    expect(await record(tokenA, null), 400, 'bad_request', 'missing key');
    expect(await record(tokenA, refusedKey(), { serviceDate: '2026-02-30' }), 400, 'bad_request', 'impossible date');
    expect(await record(tokenA, refusedKey(), { mealSlot: 'snack' }), 400, 'bad_request', 'unknown slot');
    expect(await call(`${entries}?limit=101`, tokenA), 400, 'bad_request', 'limit 101');
    // Two days ahead, so a run across midnight can never turn this into a real write.
    expect(await record(tokenA, refusedKey(), { serviceDate: istDay(2) }), 409, 'service_date_not_allowed', 'future date');
    if (otherSlot) {
      expect(await record(tokenA, refusedKey(), { mealSlot: otherSlot }), 409, 'meal_slot_not_in_subscription', 'other slot');
    }
    ok('no token 401, bad input 400, wrong date or slot 409');

    const entriesB = `/messes/${messB.id}/tiffin-entries`;
    expect(await record(tokenB, refusedKey()), 404, 'not_found', 'B (member) writes to A');
    expect(await record(tokenA, refusedKey(), {}, entriesB), 404, 'not_found', 'A writes to B');
    expect(await record(tokenB, refusedKey(), {}, entriesB), 404, 'not_found', 'B uses a subscription of A');
    expect(await call(entriesB, tokenA), 404, 'not_found', 'A reads B');
    expect(await call(`/messes/${randomUUID()}/tiffin-entries`, tokenB), 404, 'not_found', 'unknown mess');
    expect(await call(`${entries}?membershipId=${randomUUID()}`, tokenB), 404, 'not_found', 'B reads another membership');
    ok('member cannot write, the other tenant and another membership are 404');

    console.log('\nWARNING: this creates a PERMANENT dev tiffin entry (and audit rows) for test user B.');
    console.log(`Date ${today}, ${mealSlot}. Monthly-fixed, so no ledger row. It cannot be deleted.`);
    if ((await ask('Type RECORD to continue: ')) !== 'RECORD') throw new Error('Stopped before recording');

    const [one, two] = await Promise.all([record(tokenA, key), record(tokenA, key)]);
    expect(one, 201, undefined, 'record');
    expect(two, 201, undefined, 'parallel record');
    assert.deepEqual(two.data, one.data);
    assert.equal(one.cache, 'no-store');
    assert.deepEqual(
      [one.data.membershipId, one.data.subscriptionId, one.data.serviceDate, one.data.mealSlot, one.data.charge],
      [membershipId, subscriptionId, today, mealSlot, null]
    );
    assert.deepEqual((await record(tokenA, key)).data, one.data, 'replay differs');
    expect(await record(tokenA, key, { additional: true }), 409, 'idempotency_key_conflict', 'reused key');
    expect(await record(tokenA, refusedKey()), 409, 'tiffin_already_recorded', 'second tap');
    expect(await record(tokenA, refusedKey(), { additional: true }), 409, 'additional_not_allowed', 'additional');
    ok('recorded once; replay matches; reused key, duplicate and additional are 409');

    const query = `?from=${today}&to=${today}&limit=100`;
    const ownerList = await call(entries + query, tokenA);
    expect(ownerList, 200, undefined, 'owner list');
    assert.equal(ownerList.cache, 'no-store');
    assert.deepEqual(ownerList.data.tiffinEntries.find((e) => e.id === one.data.id), one.data);
    const memberList = await call(entries + query, tokenB);
    expect(memberList, 200, undefined, 'member list');
    assert.ok(memberList.data.tiffinEntries.every((e) => e.membershipId === membershipId), 'B sees another member');
    assert.deepEqual(memberList.data.tiffinEntries.find((e) => e.id === one.data.id), one.data);
    ok('A (owner) and B (own membership) both see the entry');
    console.log('TIFFIN CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('TIFFIN CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
