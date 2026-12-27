'use strict';

// Live check of the owner's member list against the DEV project: node scripts/check-members.js
// Needs migration 021, and check-joins.js and check-m2-isolation.js to have run: A owns "Live check A",
// B is an active member of it and owns "Live check B".
// Read only: it writes nothing to the database. Codes and tokens stay in memory and are never printed.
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

  const call = async (path, token) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    const res = await fetch(url + path, { headers });
    return { status: res.status, data: await res.json(), cache: res.headers.get('cache-control') };
  };
  const expect = (res, status, error, step) =>
    assert.deepEqual([res.status, res.data.error], [status, error], `${step}: ${res.status} ${res.data.error}`);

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
    const me = await call('/auth/me', tokenB);
    expect(me, 200, undefined, 'B reads own profile');
    const membership = me.data.memberships.find((m) => m.messId === mess.id && m.status === 'active');
    assert.ok(membership, 'B is not an active member of "Live check A": run check-joins.js first');

    const members = `/messes/${mess.id}/members`;
    expect(await call(members), 401, 'unauthorized', 'no token');
    expect(await call(`${members}?limit=101`, tokenA), 400, 'bad_request', 'limit 101');
    expect(await call(`${members}?status=all`, tokenA), 400, 'bad_request', 'unknown status');
    expect(await call(`${members}?before=${randomUUID()}`, tokenA), 400, 'bad_request', 'unknown cursor');
    ok('no token 401, bad query 400');

    const list = await call(`${members}?status=active&limit=100`, tokenA);
    expect(list, 200, undefined, 'owner list');
    assert.equal(list.cache, 'no-store');
    const member = list.data.members.find((m) => m.membershipId === membership.membershipId);
    assert.ok(member, 'B is missing from the list');
    assert.deepEqual(Object.keys(member).sort(), ['displayName', 'joinedAt', 'membershipId', 'status', 'subscriptions']);
    assert.ok(member.subscriptions.length > 0, 'B has no active subscription');
    assert.ok(member.subscriptions.every((s) => s.status === 'active' && s.mealSlots.length > 0 && s.endDate === null));
    assert.ok(!/phone|email|userId|91000000000/i.test(JSON.stringify(list.data)), 'the list leaks customer data');
    assert.ok(!JSON.stringify(list.data).includes(me.data.user.id), 'the list leaks a user id');
    ok('A sees B with an active subscription and no contact detail or user id');

    // The tiffin entries of B must point at a subscription the list returned.
    const entries = await call(`/messes/${mess.id}/tiffin-entries?membershipId=${membership.membershipId}`, tokenA);
    expect(entries, 200, undefined, 'tiffin entries of B');
    if (entries.data.tiffinEntries.length === 0) {
      console.log('skip - B has no tiffin entry to match against');
    } else {
      const listed = member.subscriptions.map((s) => s.subscriptionId);
      assert.ok(listed.includes(entries.data.tiffinEntries[0].subscriptionId), 'subscription ids do not match');
      ok('the listed subscription id matches the tiffin entries of B');
    }

    expect(await call(members, tokenB), 404, 'not_found', 'B (member) lists A');
    expect(await call(`/messes/${messB.id}/members`, tokenA), 404, 'not_found', 'A lists B');
    expect(await call(`/messes/${randomUUID()}/members`, tokenA), 404, 'not_found', 'unknown mess');
    expect(await call(`/messes/${messB.id}/members`, tokenB), 200, undefined, 'B lists own mess');
    ok('a member, the other owner and an unknown mess get 404');
    console.log('MEMBERS CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('MEMBERS CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
