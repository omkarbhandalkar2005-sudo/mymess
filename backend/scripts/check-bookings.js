'use strict';

// Live check of the booking routes against the DEV project: node scripts/check-bookings.js
// Needs 022 applied, and check-joins.js and check-m2-isolation.js to have run: A owns "Live check A",
// B has an approved monthly-fixed join request there, and B owns "Live check B".
// PERMANENT (only after you type BOOK), for the IST date two days ahead: one booking that is approved
// and cancelled (with its tiffin entry and cancellation row) and one that is rejected, plus their audit
// and idempotency rows. No ledger row. There is no delete.
// A rerun on the same day replays the same writes. Codes and tokens stay in memory and are never printed.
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
    const joins = await call('/join-requests/mine?limit=100', tokenB);
    expect(joins, 200, undefined, 'join requests of B');
    const join = joins.data.joinRequests.find(
      (r) => r.messId === mess.id && r.status === 'approved' && r.planType === 'monthly_fixed'
    );
    assert.ok(join, 'B has no approved monthly-fixed request in "Live check A": run check-joins.js first');
    const approval = await call(`/messes/${mess.id}/join-requests/${join.id}/approve`, tokenA, {
      method: 'POST',
      key: 'live-approve-a-v1',
    });
    expect(approval, 200, undefined, 'replay of the approval');
    const { subscriptionId, membershipId } = approval.data;
    const mealSlot = join.mealSlots[0];
    const otherSlot = ['breakfast', 'lunch', 'dinner'].find((s) => !join.mealSlots.includes(s));
    ok('found the subscription of B');

    const bookings = `/messes/${mess.id}/bookings`;
    const bookingsB = `/messes/${messB.id}/bookings`;
    // Two days ahead, so the booking window is open at any time of day.
    const date = istDay(2);
    const body = { subscriptionId, serviceDate: date, mealSlot };
    const request = (token, key, extra = {}, path = bookings) =>
      call(path, token, { method: 'POST', key, body: { ...body, ...extra } });
    const act = (token, id, action, key, path = bookings) =>
      call(`${path}/${id}/${action}`, token, { method: 'POST', key });
    const refusedKey = () => `live-booking-refused-${randomUUID()}`; // refused writes store nothing

    expect(await call(bookings), 401, 'unauthorized', 'read without token');
    expect(await request(undefined, refusedKey()), 401, 'unauthorized', 'write without token');
    expect(await request(tokenB, null), 400, 'bad_request', 'missing key');
    expect(await request(tokenB, refusedKey(), { serviceDate: '0000-01-01' }), 400, 'bad_request', 'year 0000');
    expect(await request(tokenB, refusedKey(), { mealSlot: 'snack' }), 400, 'bad_request', 'unknown slot');
    expect(await call(`${bookings}?limit=101`, tokenA), 400, 'bad_request', 'limit 101');
    expect(await request(tokenB, refusedKey(), { serviceDate: istDay(-1) }), 409, 'booking_window_closed', 'past date');
    expect(await request(tokenB, refusedKey(), { serviceDate: istDay(9) }), 409, 'booking_window_closed', 'too far');
    if (otherSlot) {
      expect(await request(tokenB, refusedKey(), { mealSlot: otherSlot }), 409, 'meal_slot_not_in_subscription', 'other slot');
    }
    ok('no token 401, bad input 400, closed window or wrong slot 409');

    expect(await request(tokenA, refusedKey()), 404, 'not_found', 'owner of A books');
    expect(await request(tokenB, refusedKey(), {}, bookingsB), 404, 'not_found', 'B uses a subscription of A');
    expect(await call(bookings, tokenB), 404, 'not_found', 'B (member) lists all of A');
    expect(await call(`${bookings}/mine`, tokenA), 404, 'not_found', 'A is not a member of A');
    expect(await call(bookingsB, tokenA), 404, 'not_found', 'A lists B');
    for (const action of ['approve', 'reject', 'cancel']) {
      expect(await act(tokenA, randomUUID(), action, refusedKey()), 404, 'not_found', `unknown booking: ${action}`);
    }
    ok('wrong role, other tenant and unknown booking are 404');

    console.log('\nWARNING: this creates PERMANENT dev bookings, a tiffin entry and audit rows for test user B.');
    console.log(`Date ${date}, ${mealSlot}. Monthly-fixed, so no ledger row. They cannot be deleted.`);
    if ((await ask('Type BOOK to continue: ')) !== 'BOOK') throw new Error('Stopped before booking');

    const listed = async (token, path) => {
      const res = await call(path, token);
      expect(res, 200, undefined, 'list');
      assert.equal(res.cache, 'no-store');
      return res.data.bookings;
    };
    const current = async (id) => (await listed(tokenB, `${bookings}/mine?limit=100`)).find((b) => b.id === id);

    // First booking: request, approve, then the member cancels before the cut-off.
    const key = `live-booking-${date}-a-v1`;
    const [one, two] = await Promise.all([request(tokenB, key), request(tokenB, key)]);
    expect(one, 201, undefined, 'request');
    expect(two, 201, undefined, 'parallel request');
    assert.deepEqual(two.data, one.data);
    assert.equal(one.cache, 'no-store');
    assert.deepEqual(
      [one.data.membershipId, one.data.subscriptionId, one.data.serviceDate, one.data.mealSlot, one.data.status],
      [membershipId, subscriptionId, date, mealSlot, 'pending']
    );
    const id = one.data.id;
    expect(await request(tokenB, key, { serviceDate: istDay(3) }), 409, 'idempotency_key_conflict', 'reused key');
    // Only while it is pending: on a rerun a fresh key would create another booking.
    if ((await current(id)).status === 'pending') {
      expect(await request(tokenB, refusedKey()), 409, 'booking_already_exists', 'second tap');
      expect(await act(tokenB, id, 'approve', refusedKey()), 404, 'not_found', 'member approves');
    }
    ok('requested once; replay matches; reused key and duplicate are 409');

    const approveKey = `live-booking-approve-${date}-v1`;
    const approved = await act(tokenA, id, 'approve', approveKey);
    expect(approved, 200, undefined, 'approve');
    assert.deepEqual([approved.data.status, approved.data.charge], ['approved', null]);
    assert.deepEqual((await act(tokenA, id, 'approve', approveKey)).data, approved.data, 'approve replay differs');
    expect(await act(tokenA, id, 'approve', refusedKey()), 409, 'booking_state_conflict', 'second approve');

    const cancelKey = `live-booking-cancel-${date}-v1`;
    const cancelled = await act(tokenB, id, 'cancel', cancelKey);
    expect(cancelled, 200, undefined, 'cancel');
    assert.deepEqual([cancelled.data.status, cancelled.data.reversal], ['cancelled', null]);
    assert.deepEqual((await act(tokenB, id, 'cancel', cancelKey)).data, cancelled.data, 'cancel replay differs');
    const tiffin = await call(`/messes/${mess.id}/tiffin-entries?from=${date}&to=${date}&limit=100`, tokenB);
    expect(tiffin, 200, undefined, 'tiffin list');
    const entry = tiffin.data.tiffinEntries.find((e) => e.id === approved.data.tiffinEntryId);
    assert.equal(typeof entry?.cancelledAt, 'string', 'cancelled tiffin has no cancelledAt');
    ok('approved and cancelled once; the tiffin entry shows cancelledAt');

    // Second booking for the same date and slot (free again): rejected.
    const second = await request(tokenB, `live-booking-${date}-b-v1`);
    expect(second, 201, undefined, 'request again');
    assert.notEqual(second.data.id, id);
    const rejectKey = `live-booking-reject-${date}-v1`;
    const rejected = await act(tokenA, second.data.id, 'reject', rejectKey);
    expect(rejected, 200, undefined, 'reject');
    assert.equal(rejected.data.status, 'rejected');
    assert.deepEqual((await act(tokenA, second.data.id, 'reject', rejectKey)).data, rejected.data, 'reject replay differs');
    expect(await act(tokenB, second.data.id, 'cancel', refusedKey()), 409, 'booking_state_conflict', 'cancel rejected');
    ok('rejected once; a rejected booking cannot be cancelled');

    const forOwner = await listed(tokenA, `${bookings}?from=${date}&to=${date}&limit=100`);
    const forMember = await listed(tokenB, `${bookings}/mine?limit=100`);
    for (const [bookingId, status] of [[id, 'cancelled'], [second.data.id, 'rejected']]) {
      const { displayName, ...rest } = forOwner.find((b) => b.id === bookingId);
      assert.notEqual(displayName, undefined, 'owner row has no displayName');
      assert.deepEqual(rest, forMember.find((b) => b.id === bookingId));
      assert.equal(rest.status, status);
    }
    ok('owner and member lists agree');
    console.log('BOOKINGS CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('BOOKINGS CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
