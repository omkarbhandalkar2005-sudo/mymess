'use strict';

// Live check of the extras routes against the DEV project: node scripts/check-extras.js
// Needs 024 applied, and check-joins.js and check-m2-isolation.js to have run: A owns "Live check A",
// B has an approved monthly-fixed join request there, and B owns "Live check B".
// PERMANENT (only after you type EXTRAS): one catalogue extra "Live check extra", one extra charge
// for test user B per IST day with its reversal, and their audit and idempotency rows. There is no
// delete. Every charge of this extra ends up reversed, so the script adds nothing to what B owes,
// and the extra is left inactive. It also reverses a charge that an earlier failed run left behind.
// A rerun on the same day replays the same charge and reversal. Codes and tokens stay in memory and
// are never printed.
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

    // No route lists B's membership id. Replaying the approval of check-joins.js returns the stored
    // response, which has the id, and writes nothing.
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
    const { membershipId } = approval.data;
    ok('found the membership of B');

    const extras = `/messes/${mess.id}/extras`;
    const extrasB = `/messes/${messB.id}/extras`;
    const charges = `/messes/${mess.id}/extra-charges`;
    const chargesB = `/messes/${messB.id}/extra-charges`;
    const freshKey = () => `live-extras-${randomUUID()}`; // a refused write stores nothing
    const post = (path, token, body, key = freshKey()) => call(path, token, { method: 'POST', key, body });
    const patch = (id, token, body, key = freshKey(), path = extras) =>
      call(`${path}/${id}`, token, { method: 'PATCH', key, body });
    const reverse = (id, token, key = freshKey(), path = charges) =>
      post(`${path}/${id}/reverse`, token, { reason: 'live check' }, key);
    const someOrder = { membershipId, extraId: randomUUID(), quantity: 1 };

    expect(await call(extras), 401, 'unauthorized', 'read without token');
    expect(await call(charges), 401, 'unauthorized', 'read charges without token');
    expect(await post(charges, undefined, someOrder), 401, 'unauthorized', 'write without token');
    expect(await post(extras, tokenA, { name: 'x', pricePaise: 100 }, null), 400, 'bad_request', 'missing key');
    expect(await post(extras, tokenA, { name: 'x', pricePaise: 0 }), 400, 'bad_request', 'zero price');
    expect(await post(charges, tokenA, { ...someOrder, serviceDate: '0000-01-01' }), 400, 'bad_request', 'year 0000');
    expect(await post(charges, tokenA, { ...someOrder, quantity: 101 }), 400, 'bad_request', 'quantity 101');
    expect(await call(`${charges}?limit=101`, tokenA), 400, 'bad_request', 'limit 101');
    ok('no token 401, bad input 400');

    expect(await post(extras, tokenB, { name: 'x', pricePaise: 100 }), 404, 'not_found', 'member creates');
    expect(await post(charges, tokenB, someOrder), 404, 'not_found', 'member charges');
    expect(await reverse(randomUUID(), tokenB), 404, 'not_found', 'member reverses');
    expect(await reverse(randomUUID(), tokenA), 404, 'not_found', 'unknown charge');
    expect(await call(extrasB, tokenA), 404, 'not_found', 'A lists extras of B');
    expect(await call(chargesB, tokenA), 404, 'not_found', 'A lists charges of B');
    expect(await post(charges, tokenA, someOrder), 404, 'not_found', 'unknown extra');
    expect(await call(`${charges}?membershipId=${randomUUID()}`, tokenB), 404, 'not_found', 'another membership');
    ok('wrong role, other tenant and unknown ids are 404');

    console.log('\nWARNING: this creates PERMANENT dev rows: an extra, one charge for test user B and its');
    console.log('reversal, plus audit rows. They cannot be deleted. The charge is reversed again (net 0).');
    if ((await ask('Type EXTRAS to continue: ')) !== 'EXTRAS') throw new Error('Stopped before any write');

    const read = async (path, token) => {
      const res = await call(path, token);
      expect(res, 200, undefined, 'list');
      assert.equal(res.cache, 'no-store');
      return res.data;
    };
    // Every page of a list, so that old reruns never hide a row.
    const all = async (path, token, field, id) => {
      const rows = [];
      for (let before = ''; ; ) {
        const page = (await read(`${path}?limit=100${before}`, token))[field];
        rows.push(...page);
        if (page.length < 100) return rows;
        before = `&before=${page.at(-1)[id]}`;
      }
    };

    // Fixed key: every run gets the first response back, so the same extra.
    const name = 'Live check extra';
    const [one, two] = await Promise.all([
      post(extras, tokenA, { name, pricePaise: 1000 }, 'live-extra-create-v1'),
      post(extras, tokenA, { name, pricePaise: 1000 }, 'live-extra-create-v1'),
    ]);
    expect(one, 201, undefined, 'create');
    expect(two, 201, undefined, 'parallel create');
    assert.deepEqual(two.data, one.data, 'create replay differs');
    assert.equal(one.cache, 'no-store');
    const extraId = one.data.id;
    expect(
      await post(extras, tokenA, { name, pricePaise: 1100 }, 'live-extra-create-v1'),
      409,
      'idempotency_key_conflict',
      'reused key'
    );
    const on = await patch(extraId, tokenA, { active: true, pricePaise: 1000 });
    expect(on, 200, undefined, 'activate');
    assert.deepEqual([on.data.name, on.data.pricePaise, on.data.active], [name, 1000, true]);
    expect(await post(extras, tokenA, { name: name.toUpperCase(), pricePaise: 1 }), 409, 'extra_name_taken', 'same name');
    expect(await patch(extraId, tokenB, { pricePaise: 1 }), 404, 'not_found', 'member updates');
    expect(await patch(extraId, tokenB, { pricePaise: 1 }, freshKey(), extrasB), 404, 'not_found', 'extra of A through B');
    const seen = (await all(extras, tokenB, 'extras', 'id')).find((e) => e.id === extraId);
    assert.deepEqual(seen, on.data, 'member does not see the active extra');
    ok('catalogue: created once, updated, visible to the member');

    // Charges of this extra that are still live, from a run that stopped half way.
    const mine = async () =>
      (await all(charges, tokenA, 'extraCharges', 'ledgerEntryId')).filter(
        (c) => c.extraId === extraId && c.membershipId === membershipId
      );
    for (const left of (await mine()).filter((c) => c.reversedAt === null)) {
      expect(await reverse(left.ledgerEntryId, tokenA), 200, undefined, 'reverse a left-over charge');
      ok('reversed a charge left by an earlier run');
    }

    const date = istDay();
    const order = { membershipId, extraId, quantity: 2, serviceDate: date, note: 'live check' };
    const chargeKey = `live-extra-charge-${date}-v1`;
    const made = await post(charges, tokenA, order, chargeKey);
    expect(made, 201, undefined, 'charge');
    const chargeId = made.data.ledgerEntryId;
    let done = false;
    try {
      assert.deepEqual(
        [made.data.unitPricePaise, made.data.amountPaise, made.data.serviceDate, made.data.membershipId],
        [1000, 2000, date, membershipId]
      );
      assert.deepEqual((await post(charges, tokenA, order, chargeKey)).data, made.data, 'charge replay differs');
      expect(await post(charges, tokenA, { ...order, quantity: 3 }, chargeKey), 409, 'idempotency_key_conflict', 'reused key');
      expect(await post(charges, tokenA, { ...order, serviceDate: istDay(1) }), 409, 'service_date_not_allowed', 'future date');
      expect(await post(chargesB, tokenB, order), 404, 'not_found', 'member and extra of A through B');
      expect(await reverse(chargeId, tokenB, freshKey(), chargesB), 404, 'not_found', 'charge of A through B');
      expect(await patch(extraId, tokenA, { pricePaise: 1100 }), 200, undefined, 'price change');
      const listed = (await mine()).find((c) => c.ledgerEntryId === chargeId);
      assert.deepEqual([listed.unitPricePaise, listed.amountPaise], [1000, 2000], 'a price change altered a charge');
      ok('charged once; the price stays frozen after a catalogue change');

      const reverseKey = `live-extra-reverse-${date}-v1`;
      const undone = await reverse(chargeId, tokenA, reverseKey);
      expect(undone, 200, undefined, 'reverse');
      done = true;
      assert.equal(undone.data.reversal.amountPaise, -made.data.amountPaise);
      assert.deepEqual((await reverse(chargeId, tokenA, reverseKey)).data, undone.data, 'reverse replay differs');
      expect(await reverse(chargeId, tokenA), 409, 'charge_already_reversed', 'second reversal');
      ok('reversed once');
    } finally {
      // Best effort, so that a failed step does not leave B with a charge. A rerun also cleans up.
      if (!done) await reverse(chargeId, tokenA).catch(() => {});
    }

    expect(await patch(extraId, tokenA, { active: false }), 200, undefined, 'deactivate');
    assert.ok(!(await all(extras, tokenB, 'extras', 'id')).some((e) => e.id === extraId), 'member sees an inactive extra');
    expect(await post(charges, tokenA, order), 409, 'extra_not_available', 'charge an inactive extra');

    const forOwner = await mine();
    assert.ok(forOwner.every((c) => c.reversedAt !== null), 'a charge of the check extra is still live');
    const forMember = await all(charges, tokenB, 'extraCharges', 'ledgerEntryId');
    assert.ok(forMember.every((c) => c.membershipId === membershipId), 'member sees another membership');
    assert.deepEqual(forMember.filter((c) => c.extraId === extraId), forOwner, 'owner and member lists differ');
    assert.deepEqual(
      Object.keys(forOwner[0]).sort(),
      ['amountPaise', 'createdAt', 'displayName', 'extraId', 'extraName', 'ledgerEntryId', 'membershipId', 'note',
        'quantity', 'reversalLedgerEntryId', 'reversedAt', 'serviceDate', 'unitPricePaise']
    );
    ok('lists agree, no contact detail; every check charge is reversed (net 0)');
    console.log('EXTRAS CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('EXTRAS CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
