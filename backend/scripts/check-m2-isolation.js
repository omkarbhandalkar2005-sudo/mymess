'use strict';

// M2 closing check against the DEV project: node scripts/check-m2-isolation.js
// Two published messes with separate data: "Live check A" (910000000001) and "Live check B" (910000000002).
// Needs check-messes, check-plans, check-publish and check-joins to have run.
// PERMANENT: publishes B's mess (there is no unpublish) and leaves a plan, a draft revision and
// one rejected join request from A. It creates no membership and no charge.
// The keys are fixed, so reruns replay them. Codes and tokens stay in memory and are never printed.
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

const B_EMAIL_SQL =
  "UPDATE auth.users SET email = 'owner-b@example.com', email_confirmed_at = now() WHERE phone = '910000000002' AND email_confirmed_at IS NULL;";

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

  // Checked before any write: B cannot publish without a confirmed email.
  const userB = await fetch(`${env.SUPABASE_URL}/auth/v1/user`, {
    headers: { apikey, Authorization: `Bearer ${tokenB}` },
  });
  assert.equal(userB.status, 200, 'could not read user B');
  if (!(await userB.json()).email_confirmed_at) {
    console.log('Run this ONCE in the SQL Editor of mymess-dev (never production), then run the check again:');
    console.log(B_EMAIL_SQL);
    throw new Error('B has no confirmed email. Nothing was written.');
  }

  const pool = createPool(env, { max: 3 });
  const app = createApp(env, { withUserContext: createWithUserContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}`;

  const call = async (path, token, { method = 'GET', key, body } = {}) => {
    const headers = { Authorization: `Bearer ${token}` };
    if (key) headers['Idempotency-Key'] = key;
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url + path, { method, headers, body: body && JSON.stringify(body) });
    return { status: res.status, data: await res.json() };
  };
  const post = (path, token, key, body) => call(path, token, { method: 'POST', key, body });
  const must = async (request, status, step) => {
    const res = await request;
    assert.equal(res.status, status, `${step}: ${res.status} ${res.data.error}`);
    return res.data;
  };

  const ownedMess = async (token, name) => {
    const { messes } = await must(call('/messes/mine', token), 200, 'list messes');
    const mess = messes.find((m) => m.name === name);
    assert.ok(mess, `"${name}" not found: run check-messes.js first`);
    return mess;
  };
  const plansOf = async (who) => (await must(call(`/messes/${who.messId}/plans`, who.token), 200, 'list plans')).plans;
  const requestsOf = async (who) =>
    (await must(call(`/messes/${who.messId}/join-requests?limit=100`, who.token), 200, 'owner list')).joinRequests;
  const snapshot = async (who) => ({
    mess: await ownedMess(who.token, who.name),
    plans: await plansOf(who),
    requests: await requestsOf(who),
  });

  try {
    const messA = await ownedMess(tokenA, 'Live check A');
    const messB = await ownedMess(tokenB, 'Live check B');
    assert.equal(messA.status, 'published', '"Live check A" is not published: run check-publish.js first');
    const A = { tag: 'a', name: 'Live check A', token: tokenA, messId: messA.id };
    const B = { tag: 'b', name: 'Live check B', token: tokenB, messId: messB.id };

    if (messB.status !== 'published') {
      console.log('\nWARNING: this PUBLISHES "Live check B" on mymess-dev. It is permanent: there is no unpublish.');
      console.log('It also adds a plan, a draft revision and one join request (rejected at the end). No membership or charge.');
      if ((await ask('Type PUBLISH to continue: ')) !== 'PUBLISH') throw new Error('Stopped. Nothing was written.');
    }

    // B's data: a published plan with a draft revision on top, then the mess itself.
    const terms = { planType: 'monthly_fixed', pricePaise: 200000, mealSlots: ['lunch'] };
    const plan = await must(
      post(`/messes/${B.messId}/plans`, tokenB, 'live-m2-plan-b-v1', { name: 'Live check B plan', ...terms }),
      201,
      'B creates a plan'
    );
    const planPath = `/messes/${B.messId}/plans/${plan.id}/revisions`;
    await must(post(`${planPath}/${plan.revision.id}/publish`, tokenB), 200, 'B publishes the revision');
    await must(post(planPath, tokenB, 'live-m2-rev-b-v1', { ...terms, pricePaise: 210000 }), 201, 'B adds a draft');
    const published = await must(post(`/messes/${B.messId}/publish`, tokenB, 'live-m2-publish-b-v1'), 200, 'B publishes');
    assert.equal(published.status, 'published');
    ok('both messes are published');

    // Each victim needs a plan with a published and a draft revision, so that edit and publish are real targets.
    const targets = async (who, planName) => {
      const found = (await plansOf(who)).find((p) => p.name === planName);
      assert.ok(found, `plan "${planName}" not found: run check-plans.js first`);
      who.planId = found.id;
      who.publishedId = found.revisions.find((r) => r.publishedAt)?.id;
      who.draftId = found.revisions.find((r) => !r.publishedAt)?.id;
      assert.ok(who.publishedId, `"${planName}" has no published revision`);
      if (!who.draftId) {
        const path = `/messes/${who.messId}/plans/${found.id}/revisions`;
        const body = { ...terms, pricePaise: 210000 };
        who.draftId = (await must(post(path, who.token, `live-m2-draft-${who.tag}-v1`, body), 201, 'add a draft')).id;
      }
    };
    await targets(A, 'Live check plan');
    await targets(B, 'Live check B plan');

    // A asks to join B. It stays pending while the attacks run, and B rejects it afterwards.
    const asked = await must(
      post('/join-requests', tokenA, 'live-m2-join-a-v1', { messCode: published.code, planRevisionId: B.publishedId }),
      201,
      'A asks to join B'
    );
    B.requestId = asked.id;
    A.requestId = (await requestsOf(A))[0]?.id; // one of B's requests from check-joins.js
    assert.ok(A.requestId, 'A has no join request: run check-joins.js first');

    const before = { a: await snapshot(A), b: await snapshot(B) };

    async function attack(who, victim) {
      const theirs = `/messes/${victim.messId}`;
      const own = `/messes/${who.messId}`;
      const revisions = (mess) => `${mess}/plans/${victim.planId}/revisions`;
      const change = { ...terms, pricePaise: 111100 };
      const patch = { method: 'PATCH', body: change };
      // Reject comes before approve: if isolation were broken, the check stops before any charge.
      const writes = (mess) => [
        ['add a revision', revisions(mess), { method: 'POST', body: change }],
        ['edit the draft', `${revisions(mess)}/${victim.draftId}`, patch],
        ['publish the draft', `${revisions(mess)}/${victim.draftId}/publish`, { method: 'POST' }],
        ['reject', `${mess}/join-requests/${victim.requestId}/reject`, { method: 'POST' }],
        ['approve', `${mess}/join-requests/${victim.requestId}/approve`, { method: 'POST' }],
      ];
      const attempts = [
        ['read plans', `${theirs}/plans`, {}],
        ['read join requests', `${theirs}/join-requests`, {}],
        ['publish the mess', `${theirs}/publish`, { method: 'POST' }],
        ['create a plan', `${theirs}/plans`, { method: 'POST', body: { name: 'Intruder', ...change } }],
        ['edit the published revision', `${revisions(theirs)}/${victim.publishedId}`, patch],
        ...writes(theirs),
        // Own mess in the path, ids of the other mess behind it.
        ...writes(own).map(([label, path, options]) => [`${label} through own mess`, path, options]),
        ['read an unknown mess', `/messes/${randomUUID()}/plans`, {}],
      ];
      for (const [i, [label, path, options]] of attempts.entries()) {
        const key = options.method === 'POST' ? `live-m2-x-${who.tag}-${i}` : undefined;
        const res = await call(path, who.token, { ...options, key });
        const step = `${who.tag.toUpperCase()} on ${victim.tag.toUpperCase()}, ${label}: ${res.status} ${res.data.error}`;
        assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], step);
      }
      ok(`${who.tag.toUpperCase()} gets the same 404 on all ${attempts.length} attempts against ${victim.tag.toUpperCase()}`);
    }
    await attack(A, B);
    await attack(B, A);

    assert.deepEqual({ a: await snapshot(A), b: await snapshot(B) }, before, 'data changed during the attacks');
    ok('plans, revisions, requests and messes are unchanged');

    const rejected = await must(
      post(`/messes/${B.messId}/join-requests/${B.requestId}/reject`, tokenB, 'live-m2-reject-b-v1'),
      200,
      'B rejects the request of A'
    );
    assert.equal(rejected.status, 'rejected');

    // Lists: no row of the other tenant and no personal data.
    for (const who of [A, B]) {
      const me = await must(call('/auth/me', who.token), 200, 'auth/me');
      who.userId = me.user.id;
      who.memberOf = me.memberships.map((m) => m.messId);
      who.owned = (await must(call('/messes/mine', who.token), 200, 'list messes')).messes.map((m) => m.id);
      assert.deepEqual(me.ownedMesses.map((m) => m.messId), who.owned, 'auth/me and messes/mine differ');
      who.planIds = (await plansOf(who)).map((p) => p.id);
      who.requests = await requestsOf(who);
      who.mine = (await must(call('/join-requests/mine?limit=100', who.token), 200, 'my list')).joinRequests;
    }
    const apart = (x, y) => x.every((value) => !y.includes(value));
    assert.ok(A.owned.includes(A.messId) && B.owned.includes(B.messId) && apart(A.owned, B.owned), 'owned messes');
    assert.ok(apart(A.planIds, B.planIds), 'plan lists overlap');
    assert.ok(!A.memberOf.includes(B.messId), 'A became a member of B');
    for (const [who, other] of [[A, B], [B, A]]) {
      assert.ok(who.requests.every((r) => who.planIds.includes(r.planId)), `${who.tag}: owner list has a foreign row`);
      assert.ok(who.mine.every((r) => r.messId !== who.messId), `${who.tag}: own mess in the customer list`);
      assert.ok(apart(who.mine.map((r) => r.id), other.mine.map((r) => r.id)), 'customer lists overlap');
      const text = JSON.stringify([who.requests, who.mine]);
      assert.ok(!/phone|email|user_?id|91000000000[12]|@example/i.test(text), `${who.tag}: a list leaks personal data`);
      assert.ok(!text.includes(A.userId) && !text.includes(B.userId), `${who.tag}: a list leaks a user id`);
    }
    assert.ok(B.requests.some((r) => r.id === B.requestId) && A.mine.some((r) => r.id === B.requestId));
    ok('lists show no cross-tenant rows and no phone, email or user id');
    console.log('M2 ISOLATION CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('M2 ISOLATION CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
