'use strict';

// Live check of the join request routes against the DEV project: node scripts/check-joins.js
// Needs check-plans.js and check-publish.js to have run: A owns a published "Live check A" mess
// with a published "Live check plan".
// PERMANENT: B's approved request creates a membership, a subscription and a monthly charge
// (and one rejected request stays). Ledger and audit rows cannot be deleted.
// The keys are fixed, so reruns replay them. Codes and tokens stay in memory and are never printed.
const assert = require('node:assert/strict');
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
    return { status: res.status, data: await res.json() };
  };
  const expect = (res, status, error, step) =>
    assert.deepEqual([res.status, res.data.error], [status, error], `${step}: ${res.status} ${res.data.error}`);

  try {
    const owned = await call('/messes/mine', tokenA);
    expect(owned, 200, undefined, 'list messes');
    const mess = owned.data.messes.find((m) => m.name === 'Live check A' && m.status === 'published');
    assert.ok(mess, 'published "Live check A" not found: run check-publish.js first');
    const plans = await call(`/messes/${mess.id}/plans`, tokenA);
    expect(plans, 200, undefined, 'list plans');
    const plan = plans.data.plans.find((p) => p.name === 'Live check plan' && p.isActive);
    const revision = plan?.revisions.filter((r) => r.publishedAt).at(-1);
    assert.ok(revision, 'published "Live check plan" not found: run check-plans.js first');

    const body = { messCode: mess.code, planRevisionId: revision.id };
    const requestJoin = (token, key, extra = body) => call('/join-requests', token, { method: 'POST', key, body: extra });
    const base = `/messes/${mess.id}/join-requests`;
    const decide = (token, id, action, key) => call(`${base}/${id}/${action}`, token, { method: 'POST', key });

    expect(await requestJoin(undefined, 'live-join-b-v1'), 401, 'unauthorized', 'no token');
    expect(await requestJoin(tokenB, null), 400, 'bad_request', 'missing key');
    expect(await requestJoin(tokenA, 'live-join-a-v1'), 409, 'own_mess', 'owner joins own mess');
    ok('no token 401, no key 400, owner cannot join own mess');

    const first = await requestJoin(tokenB, 'live-join-b-reject-v1');
    expect(first, 201, undefined, 'first join request');
    expect(await decide(tokenB, first.data.id, 'approve', 'live-approve-by-b-v1'), 404, 'not_found', 'B approves');
    expect(await call(base, tokenB), 404, 'not_found', 'B lists');
    ok('B gets 404 on the owner routes of A');

    const rejected = await decide(tokenA, first.data.id, 'reject', 'live-reject-a-v1');
    expect(rejected, 200, undefined, 'reject');
    assert.equal(rejected.data.status, 'rejected');
    expect(await decide(tokenA, first.data.id, 'approve', 'live-approve-rejected-v1'), 409, 'request_already_decided', 'approve rejected');
    ok('request rejected and cannot be approved');

    const asked = await requestJoin(tokenB, 'live-join-b-v1');
    expect(asked, 201, undefined, 'second join request');
    assert.deepEqual((await requestJoin(tokenB, 'live-join-b-v1')).data, asked.data);
    expect(
      await requestJoin(tokenB, 'live-join-b-v1', { ...body, messCode: 'ZZZZZZ' }),
      409,
      'idempotency_key_conflict',
      'reused key'
    );
    ok('B requested to join, replay matches, reused key 409');

    const list = await call(`${base}?limit=100`, tokenA);
    expect(list, 200, undefined, 'owner list');
    const listed = list.data.joinRequests.find((r) => r.id === asked.data.id);
    assert.ok(listed && 'customerName' in listed, 'request missing from the owner list');
    assert.ok(!/phone|email|userId|910000000002/i.test(JSON.stringify(list.data)), 'owner list leaks customer data');
    const mine = await call('/join-requests/mine?limit=100', tokenB);
    expect(mine, 200, undefined, 'my list');
    assert.ok(mine.data.joinRequests.some((r) => r.id === asked.data.id && r.messId === mess.id));
    ok('both lists show the request, owner sees the display name only');

    console.log('\nWARNING: approving creates a PERMANENT dev membership and charge for test user B.');
    if ((await ask('Type APPROVE to continue: ')) !== 'APPROVE') throw new Error('Stopped before approval');

    const approve = () => decide(tokenA, asked.data.id, 'approve', 'live-approve-a-v1');
    const [one, two] = await Promise.all([approve(), approve()]);
    expect(one, 200, undefined, 'approve');
    expect(two, 200, undefined, 'parallel approve');
    assert.deepEqual(two.data, one.data);
    assert.equal(one.data.status, 'approved');
    ok(`approved once; charge: ${one.data.charge ? `${one.data.charge.amountPaise} paise` : 'none'}`);

    expect(await decide(tokenA, asked.data.id, 'reject', 'live-reject-approved-v1'), 409, 'request_already_decided', 'reject approved');
    expect(await requestJoin(tokenB, 'live-join-b-overlap-v1'), 409, 'meal_slots_overlap', 'join again');
    const me = await call('/auth/me', tokenB);
    assert.ok(JSON.stringify(me.data.memberships).includes(mess.id), 'B has no membership in A');
    ok('B is a member, cannot take the same meals twice');
    console.log('JOINS CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('JOINS CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
