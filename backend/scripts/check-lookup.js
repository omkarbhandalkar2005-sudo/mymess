'use strict';

// Live check of GET /messes/lookup/:code against the DEV project: node scripts/check-lookup.js
// READ ONLY: it writes nothing. Needs check-plans.js and check-publish.js to have run.
// Codes and tokens stay in memory and are never printed.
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

  const get = async (path, token) => {
    const res = await fetch(url + path, { headers: token ? { Authorization: `Bearer ${token}` } : {} });
    return { status: res.status, data: await res.json() };
  };
  const expect = (res, status, error, step) =>
    assert.deepEqual([res.status, res.data.error], [status, error], `${step}: ${res.status} ${res.data.error}`);

  try {
    const owned = await get('/mine', tokenA);
    expect(owned, 200, undefined, 'list messes of A');
    const mess = owned.data.messes.find((m) => m.name === 'Live check A' && m.status === 'published');
    assert.ok(mess, 'published "Live check A" not found: run check-publish.js first');
    const plans = await get(`/${mess.id}/plans`, tokenA);
    expect(plans, 200, undefined, 'list plans of A');

    expect(await get(`/lookup/${mess.code}`), 401, 'unauthorized', 'no token');
    expect(await get('/lookup/AB-12', tokenB), 400, 'bad_request', 'bad code');
    expect(await get(`/lookup/${mess.code}?x=1`, tokenB), 400, 'bad_request', 'extra query');
    ok('no token 401, bad input 400');

    const found = await get(`/lookup/${mess.code.toLowerCase()}`, tokenB);
    expect(found, 200, undefined, 'B looks up A');
    assert.deepEqual(Object.keys(found.data).sort(), ['code', 'id', 'name', 'plans']);
    assert.deepEqual([found.data.id, found.data.code, found.data.name], [mess.id, mess.code, mess.name]);
    ok('B finds the mess of A by its code');

    // What the owner list says should be visible: active plans, highest published revision.
    const expected = plans.data.plans.flatMap((p) => {
      const r = p.revisions.filter((x) => x.publishedAt).at(-1);
      if (!p.isActive || !r) return [];
      const { id: planRevisionId, planType, pricePaise, mealSlots } = r;
      return [{ id: p.id, name: p.name, planRevisionId, planType, pricePaise, mealSlots }];
    });
    assert.ok(expected.length > 0, 'A has no published plan: run check-plans.js first');
    assert.deepEqual(found.data.plans, expected);
    ok(`only published revisions of active plans: ${expected.length}`);

    // 0 is not in the code alphabet, so this code never exists.
    expect(await get('/lookup/ZZZZ00', tokenB), 404, 'not_found', 'unknown code');
    const ownedByB = await get('/mine', tokenB);
    expect(ownedByB, 200, undefined, 'list messes of B');
    const draft = ownedByB.data.messes.find((m) => m.status === 'draft');
    if (draft) {
      expect(await get(`/lookup/${draft.code}`, tokenB), 404, 'not_found', 'draft mess');
      ok('unknown and draft codes give 404');
    } else {
      ok('unknown code gives 404');
      console.log('skip - B has no draft mess, so the draft case is not checked');
    }
    console.log('LOOKUP CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('LOOKUP CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
