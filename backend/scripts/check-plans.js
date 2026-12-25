'use strict';

// Live check of the plan routes against the DEV project: node scripts/check-plans.js
// Run check-messes.js once first, or this creates the same two draft messes.
// Test user A gets TWO permanent plans: one published with a draft second revision, one draft.
// The keys are fixed, so reruns replay them. The parallel create is a real race only on the first run for a mess.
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

// Typed text is not echoed.
function askHidden(question) {
  process.stdout.write(question);
  const silent = new Writable({ write: (chunk, encoding, done) => done() });
  const rl = readline.createInterface({ input: process.stdin, output: silent, terminal: true });
  return new Promise((resolve) => {
    rl.question('', (answer) => {
      rl.close();
      process.stdout.write('\n');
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

  const apikey = await askHidden('Publishable key (sb_publishable_..., not the secret key): ');
  if (!apikey.startsWith('sb_publishable_')) throw new Error('Only a publishable key is accepted');
  const codeA = await askHidden('Test code for 910000000001: ');
  const codeB = await askHidden('Test code for 910000000002: ');

  const tokenA = await signIn(env.SUPABASE_URL, apikey, '910000000001', codeA);
  const tokenB = await signIn(env.SUPABASE_URL, apikey, '910000000002', codeB);
  ok('both test users signed in');

  const pool = createPool(env, { max: 3 });
  const app = createApp(env, { withUserContext: createWithUserContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}/messes`;

  const call = async (path, token, { method = 'GET', key, body } = {}) => {
    const headers = token ? { Authorization: `Bearer ${token}` } : {};
    if (key) headers['Idempotency-Key'] = key;
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url + path, { method, headers, body: body && JSON.stringify(body) });
    return { status: res.status, data: await res.json() };
  };
  const ownMess = async (token, key, name) => {
    const res = await call('', token, { method: 'POST', key, body: { name } });
    assert.equal(res.status, 201, `create mess: ${res.data.error}`);
    return res.data.id;
  };

  const plan = { name: 'Live check plan', planType: 'monthly_fixed', pricePaise: 300000, mealSlots: ['lunch', 'dinner'] };
  const make = (token, messId, body, key = 'live-plan-a-v1') =>
    call(`/${messId}/plans`, token, { method: 'POST', key, body });
  const publishPath = (messId, p) => `/${messId}/plans/${p.id}/revisions/${p.revision.id}/publish`;

  try {
    const messA = await ownMess(tokenA, 'live-check-a-v1', 'Live check A');
    const messB = await ownMess(tokenB, 'live-check-b-v1', 'Live check B');

    assert.equal((await call(`/${messA}/plans`)).status, 401);
    ok('no token gets 401');

    const created = await make(tokenA, messA, plan);
    assert.equal(created.status, 201, `create plan: ${created.data.error}`);
    assert.equal(created.data.revision.pricePaise, 300000);
    const replay = await make(tokenA, messA, plan);
    assert.deepEqual([replay.status, replay.data.id], [201, created.data.id]);
    ok('plan created and replayed');

    const parallelPlan = { ...plan, name: 'Live check parallel plan' };
    const parallel = await Promise.all(
      Array.from({ length: 5 }, () => make(tokenA, messA, parallelPlan, 'live-plan-a-parallel-v1')),
    );
    for (const r of parallel) {
      assert.deepEqual([r.status, r.data.id], [201, parallel[0].data.id], `parallel create: ${r.data.error}`);
    }
    const afterParallel = await call(`/${messA}/plans`, tokenA);
    assert.equal(afterParallel.status, 200);
    assert.deepEqual(
      afterParallel.data.plans.filter((p) => p.name === parallelPlan.name).map((p) => p.id),
      [parallel[0].data.id],
    );
    ok('parallel creates with one key make one plan');

    const conflict = await make(tokenA, messA, { ...plan, pricePaise: 1 });
    assert.deepEqual([conflict.status, conflict.data.error], [409, 'idempotency_key_conflict']);
    ok('same key with another price gets 409');

    assert.equal((await make(tokenA, messA, { ...plan, pricePaise: 10_000_001 })).status, 400);
    ok('price above the cap gets 400');

    const publish = () => call(publishPath(messA, created.data), tokenA, { method: 'POST' });
    const [first, second] = await Promise.all([publish(), publish()]);
    assert.deepEqual([first.status, second.status], [200, 200], `publish: ${first.data.error || second.data.error}`);
    assert.ok(first.data.publishedAt);
    assert.equal(second.data.publishedAt, first.data.publishedAt);
    ok('parallel publishes give one published revision');

    const listed = await call(`/${messA}/plans`, tokenA);
    assert.equal(listed.status, 200);
    const mine = listed.data.plans.find((p) => p.id === created.data.id);
    assert.deepEqual(mine?.revisions[0], first.data); // a rerun also has the draft revision 2
    ok('owner A sees the published plan');

    const terms = { planType: 'monthly_fixed', pricePaise: 350000, mealSlots: ['lunch', 'dinner'] };
    const revisionsPath = `/${messA}/plans/${created.data.id}/revisions`;
    const revise = (token, body, key = 'live-plan-a-rev-v1') => call(revisionsPath, token, { method: 'POST', key, body });
    const edit = (token, revisionId, body) =>
      call(`${revisionsPath}/${revisionId}`, token, { method: 'PATCH', body });

    const draft = await revise(tokenA, terms);
    assert.equal(draft.status, 201, `new revision: ${draft.data.error}`);
    assert.deepEqual([draft.data.revisionNo, draft.data.pricePaise], [2, 350000]);
    const draftReplay = await revise(tokenA, terms);
    assert.deepEqual([draftReplay.status, draftReplay.data.id], [201, draft.data.id]);
    ok('new draft revision created and replayed');

    const reused = await revise(tokenA, { ...terms, pricePaise: 1 });
    assert.deepEqual([reused.status, reused.data.error], [409, 'idempotency_key_conflict']);
    const another = await revise(tokenA, terms, 'live-plan-a-rev-other-v1');
    assert.deepEqual([another.status, another.data.error], [409, 'plan_has_draft_revision']);
    ok('reused key and second draft get 409');

    // Two different edits, so the first run and every rerun really write.
    for (const change of [{ pricePaise: 360000, mealSlots: ['dinner'] }, { pricePaise: 370000 }]) {
      const body = { ...terms, ...change };
      const edited = await edit(tokenA, draft.data.id, body);
      assert.equal(edited.status, 200, `edit draft: ${edited.data.error}`);
      assert.deepEqual(edited.data, { ...draft.data, ...body });
    }
    ok('draft edited');

    const frozen = await edit(tokenA, created.data.revision.id, terms);
    assert.deepEqual([frozen.status, frozen.data.error], [409, 'revision_already_published']);
    ok('published revision cannot be edited');

    for (const res of [
      await revise(tokenB, terms),
      await edit(tokenB, draft.data.id, terms),
      await call(`/${messA}/plans`, tokenB),
      await call(`/${randomUUID()}/plans`, tokenB),
      await make(tokenB, messA, plan),
      await call(publishPath(messA, created.data), tokenB, { method: 'POST' }),
      await call(publishPath(messB, created.data), tokenB, { method: 'POST' }),
    ]) {
      assert.deepEqual([res.status, res.data.error], [404, 'not_found']);
    }
    ok('owner B gets 404 for A');
    console.log('PLANS CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('PLANS CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
