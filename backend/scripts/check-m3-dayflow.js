'use strict';

// M3 closing check against the DEV project: node scripts/check-m3-dayflow.js
// Needs check-menu, check-members, check-tiffin, check-bookings and check-extras to have passed:
// A (910000000001) owns "Live check A", B (910000000002) is its active monthly-fixed member and
// owns "Live check B".
// READ ONLY. It checks the state those runs left behind, then tries every M3 route across the two
// tenants. Those attempts include write requests that must be refused, so every database
// transaction of this script is rolled back: nothing can be stored, even if a rule were broken.
// (Signing in creates the usual Supabase Auth session.) Codes and tokens stay in memory and are
// never printed.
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

// The same transaction as the server's, but whatever the request did is undone before COMMIT.
function createRolledBackContext(pool) {
  const withUserContext = createWithUserContext(pool);
  return (userId, fn) =>
    withUserContext(userId, async (db) => {
      await db.query('SAVEPOINT dayflow');
      const result = await fn(db);
      await db.query('ROLLBACK TO SAVEPOINT dayflow');
      return result;
    });
}

// Nothing an M3 route answers may hold contact details or a user id.
const PERSONAL = /phone|e-?mail|user_?id|91000000000[12]|@[\w-]+\.[a-z]{2,}/i;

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
  // This app listens on this computer only. It takes the client IP from a header, so that the many
  // requests of this check do not run into the per-IP limit.
  const app = createApp({ ...env, TRUST_PROXY: 1 }, { withUserContext: createRolledBackContext(pool) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, '127.0.0.1', () => resolve(s));
  });
  const url = `http://127.0.0.1:${server.address().port}`;

  let sent = 0;
  const secrets = []; // the two user ids, once known
  const call = async (path, token, { method = 'GET', body } = {}) => {
    sent += 1;
    const headers = { Authorization: `Bearer ${token}`, 'X-Forwarded-For': `10.0.${sent >> 8}.${sent & 255}` };
    if (method !== 'GET') headers['Idempotency-Key'] = `dayflow-${randomUUID()}`;
    if (body) headers['Content-Type'] = 'application/json';
    const res = await fetch(url + path, { method, headers, body: body && JSON.stringify(body) });
    const text = await res.text();
    if (/^\/messes\/[^/]+\/(menu|members|tiffin-entries|bookings|extras|extra-charges)/.test(path)) {
      const step = `${method} ${path.split('?')[0]}`;
      assert.ok(!PERSONAL.test(text) && !secrets.some((s) => text.includes(s)), `${step} leaks personal data`);
      assert.equal(res.headers.get('cache-control'), 'no-store', `${step} may be cached`);
    }
    return { status: res.status, data: JSON.parse(text) };
  };
  const read = async (path, token) => {
    const res = await call(path, token);
    assert.equal(res.status, 200, `GET ${path.split('?')[0]}: ${res.status} ${res.data.error}`);
    return res.data;
  };
  // Every page of a list. filter is "&name=value" or empty.
  const all = async (path, token, field, id, filter = '') => {
    const rows = [];
    for (let before = ''; ; ) {
      const page = (await read(`${path}?limit=100${filter}${before}`, token))[field];
      rows.push(...page);
      if (page.length < 100) return rows;
      before = `&before=${page.at(-1)[id]}`;
    }
  };
  // Each row has exactly these fields.
  const shape = (rows, keys, label) =>
    rows.forEach((row) => assert.deepEqual(Object.keys(row).sort(), keys.split(' ').sort(), `${label}: fields`));
  // An IST calendar date, `ahead` days after today.
  const istDay = (ahead = 0) =>
    new Date(Date.now() + ahead * 86_400_000).toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  const need = (value, what, script) => {
    assert.ok(value, `${what} not found: run ${script} first`);
    return value;
  };

  try {
    const meA = await read('/auth/me', tokenA);
    const meB = await read('/auth/me', tokenB);
    secrets.push(meA.user.id, meB.user.id);
    const ownedMess = async (token, name, script) =>
      need((await read('/messes/mine', token)).messes.find((m) => m.name === name), `"${name}"`, script);
    const mess = await ownedMess(tokenA, 'Live check A', 'check-messes.js');
    const messB = await ownedMess(tokenB, 'Live check B', 'check-m2-isolation.js');
    const { membershipId } = need(
      meB.memberships.find((m) => m.messId === mess.id && m.status === 'active'),
      'active membership of B in "Live check A"',
      'check-joins.js'
    );
    assert.ok(!meA.memberships.some((m) => m.messId === messB.id && m.status === 'active'), 'A is a member of B');

    const paths = (messId) => ({
      menu: `/messes/${messId}/menu`,
      members: `/messes/${messId}/members`,
      tiffin: `/messes/${messId}/tiffin-entries`,
      bookings: `/messes/${messId}/bookings`,
      extras: `/messes/${messId}/extras`,
      charges: `/messes/${messId}/extra-charges`,
    });
    const a = paths(mess.id);
    const b = paths(messB.id);
    const own = `&membershipId=${membershipId}`;

    // Everything the dayflow reads, as the owner and as the member see it.
    const state = async () => ({
      menu: (await read(a.menu, tokenA)).menu,
      memberMenu: (await read(a.menu, tokenB)).menu,
      members: await all(a.members, tokenA, 'members', 'membershipId'),
      tiffin: await all(a.tiffin, tokenA, 'tiffinEntries', 'id', own),
      memberTiffin: await all(a.tiffin, tokenB, 'tiffinEntries', 'id'),
      bookings: await all(a.bookings, tokenA, 'bookings', 'id'),
      memberBookings: await all(`${a.bookings}/mine`, tokenB, 'bookings', 'id'),
      extras: await all(a.extras, tokenA, 'extras', 'id'),
      memberExtras: await all(a.extras, tokenB, 'extras', 'id'),
      allCharges: await all(a.charges, tokenA, 'extraCharges', 'ledgerEntryId'),
      charges: await all(a.charges, tokenA, 'extraCharges', 'ledgerEntryId', own),
      memberCharges: await all(a.charges, tokenB, 'extraCharges', 'ledgerEntryId'),
      // The mess of B, as B sees it.
      other: {
        menu: (await read(b.menu, tokenB)).menu,
        members: await all(b.members, tokenB, 'members', 'membershipId'),
        tiffin: await all(b.tiffin, tokenB, 'tiffinEntries', 'id'),
        bookings: await all(b.bookings, tokenB, 'bookings', 'id'),
        extras: await all(b.extras, tokenB, 'extras', 'id'),
        charges: await all(b.charges, tokenB, 'extraCharges', 'ledgerEntryId'),
      },
    });
    const before = await state();

    // Menu
    shape(before.menu, 'dayOfWeek mealSlot description dietaryTag updatedAt', 'menu');
    need(before.menu.find((e) => e.dayOfWeek === 1 && e.mealSlot === 'lunch'), 'Monday lunch', 'check-menu.js');
    assert.deepEqual(before.memberMenu, before.menu, 'menu differs for A and B');
    ok('menu: A and B read the same entries');

    // Members
    const member = need(before.members.find((m) => m.membershipId === membershipId), 'B in the member list', 'check-joins.js');
    shape(before.members, 'membershipId displayName status joinedAt subscriptions', 'members');
    assert.equal(member.status, 'active');
    const subscriptions = member.subscriptions.filter((s) => s.status === 'active' && s.planType === 'monthly_fixed');
    assert.ok(subscriptions.length > 0, 'B has no active monthly-fixed subscription');
    ok('members: A sees B with an active monthly-fixed subscription');

    // Tiffin entries
    need(before.tiffin.length > 0, 'a tiffin entry of B', 'check-tiffin.js');
    shape(before.tiffin, 'id membershipId subscriptionId serviceDate mealSlot additional charge cancelledAt createdAt', 'tiffin');
    assert.deepEqual(before.memberTiffin, before.tiffin, 'tiffin entries differ for A and B');
    const listed = subscriptions.map((s) => s.subscriptionId);
    for (const entry of before.tiffin) {
      assert.equal(entry.membershipId, membershipId);
      assert.ok(listed.includes(entry.subscriptionId), `tiffin ${entry.serviceDate}: unlisted subscription`);
      assert.equal(entry.charge, null, `tiffin ${entry.serviceDate}: monthly-fixed must not be charged`);
    }
    ok(`tiffin: A and B agree on ${before.tiffin.length} entries of the listed subscription, none charged`);

    // Bookings
    const booked = before.bookings.filter((x) => x.membershipId === membershipId);
    const fields = 'id membershipId subscriptionId serviceDate mealSlot status tiffinEntryId cutoffAt createdAt decidedAt cancelledAt';
    shape(before.memberBookings, fields, 'own bookings');
    shape(booked, `${fields} displayName`, 'owner bookings');
    assert.deepEqual(
      booked.map(({ displayName, ...rest }) => rest),
      before.memberBookings,
      'bookings differ for A and B'
    );
    assert.ok(booked.every((x) => x.displayName === member.displayName), 'booking displayName differs');
    const cancelled = booked.filter((x) => x.status === 'cancelled' && x.tiffinEntryId);
    need(cancelled.length > 0, 'a cancelled booking with a tiffin entry', 'check-bookings.js');
    for (const booking of booked.filter((x) => x.tiffinEntryId)) {
      const entry = before.tiffin.find((e) => e.id === booking.tiffinEntryId);
      assert.ok(entry, `booking ${booking.serviceDate}: tiffin entry missing`);
      assert.equal(entry.cancelledAt !== null, booking.status === 'cancelled', `tiffin ${entry.serviceDate}: cancelledAt`);
    }
    // Only a booking can cancel an entry.
    for (const entry of before.tiffin.filter((e) => e.cancelledAt !== null)) {
      assert.ok(cancelled.some((x) => x.tiffinEntryId === entry.id), `tiffin ${entry.serviceDate}: cancelled without a booking`);
    }
    ok('bookings: owner and member agree; a cancelled booking has a cancelled tiffin entry');

    // Extras and extra charges
    shape(before.extras, 'id name pricePaise active createdAt', 'extras');
    assert.deepEqual(
      before.memberExtras,
      before.extras.filter((e) => e.active && e.pricePaise !== null),
      'the member catalogue is not the active, priced part of the owner catalogue'
    );
    const extra = need(before.extras.find((e) => e.name === 'Live check extra'), '"Live check extra"', 'check-extras.js');
    assert.equal(extra.active, false, '"Live check extra" is still active: run check-extras.js again');
    shape(
      before.allCharges,
      'ledgerEntryId membershipId extraId extraName quantity unitPricePaise amountPaise serviceDate note createdAt reversedAt reversalLedgerEntryId displayName',
      'extra charges'
    );
    assert.deepEqual(before.memberCharges, before.charges, 'extra charges differ for A and B');
    const checkCharges = before.allCharges.filter((c) => c.extraId === extra.id);
    need(checkCharges.some((c) => c.membershipId === membershipId), 'a charge of "Live check extra"', 'check-extras.js');
    const live = checkCharges.filter((c) => c.reversedAt === null || c.reversalLedgerEntryId === null);
    assert.equal(live.length, 0, `${live.length} charge(s) of "Live check extra" not reversed: run check-extras.js again`);
    ok(`extras: lists agree; all ${checkCharges.length} check charge(s) are reversed (net 0)`);

    // Cross-tenant sweep. Real ids, so that only authorization can refuse.
    const real = {
      membershipId,
      subscriptionId: subscriptions[0].subscriptionId,
      bookingId: cancelled[0].id,
      extraId: extra.id,
      chargeId: checkCharges[0].ledgerEntryId,
    };
    const unknown = () => ({
      membershipId: randomUUID(),
      subscriptionId: randomUUID(),
      bookingId: randomUUID(),
      extraId: randomUUID(),
      chargeId: randomUUID(),
    });
    const mealSlot = before.tiffin[0].mealSlot;
    // Every M3 route. The bodies are valid, so that a refusal is not about the input.
    const routes = (p, ids) => {
      const order = { subscriptionId: ids.subscriptionId, mealSlot };
      return {
        readMenu: [p.menu],
        setMenu: [`${p.menu}/1/lunch`, 'PUT', { description: 'Dayflow probe', dietaryTag: 'veg' }],
        listMembers: [p.members],
        listTiffin: [p.tiffin],
        listTiffinOf: [`${p.tiffin}?membershipId=${ids.membershipId}`],
        recordTiffin: [p.tiffin, 'POST', { ...order, serviceDate: istDay() }],
        listBookings: [p.bookings],
        listMyBookings: [`${p.bookings}/mine`],
        requestBooking: [p.bookings, 'POST', { ...order, serviceDate: istDay(2) }],
        approve: [`${p.bookings}/${ids.bookingId}/approve`, 'POST'],
        reject: [`${p.bookings}/${ids.bookingId}/reject`, 'POST'],
        cancel: [`${p.bookings}/${ids.bookingId}/cancel`, 'POST'],
        listExtras: [p.extras],
        createExtra: [p.extras, 'POST', { name: 'Dayflow probe', pricePaise: 100 }],
        updateExtra: [`${p.extras}/${ids.extraId}`, 'PATCH', { pricePaise: 100 }],
        listCharges: [p.charges],
        listChargesOf: [`${p.charges}?membershipId=${ids.membershipId}`],
        charge: [p.charges, 'POST', { membershipId: ids.membershipId, extraId: ids.extraId, quantity: 1 }],
        reverse: [`${p.charges}/${ids.chargeId}/reverse`, 'POST', { reason: 'dayflow probe' }],
      };
    };
    const refused = async (label, token, table, names = Object.keys(table)) => {
      for (const name of names) {
        const [path, method, body] = table[name];
        const res = await call(path, token, { method, body });
        const step = `${label}, ${name}: ${res.status} ${res.data.error}`;
        assert.deepEqual([res.status, res.data], [404, { error: 'not_found' }], step);
      }
      ok(`${label}: the same 404 on ${names.length} routes`);
    };
    const ownerOnly = ['setMenu', 'listMembers', 'recordTiffin', 'listBookings', 'approve', 'reject', 'createExtra',
      'updateExtra', 'charge', 'reverse'];
    const byId = ['approve', 'reject', 'cancel', 'updateExtra', 'reverse', 'recordTiffin', 'charge', 'listTiffinOf',
      'listChargesOf'];

    await refused('B (member) tries owner actions on A', tokenB, routes(a, real), ownerOnly);
    await refused('B (member) uses unknown ids in A', tokenB, routes(a, unknown()),
      ['requestBooking', 'cancel', 'listTiffinOf', 'listChargesOf']);
    await refused('A on the mess of B', tokenA, routes(b, real));
    await refused('B sends ids of A through the mess of B', tokenB, routes(b, real), byId);
    await refused('A (owner) uses unknown ids', tokenA, routes(a, unknown()), byId);
    await refused('an unknown mess', tokenA, routes(paths(randomUUID()), real));

    assert.deepEqual(await state(), before, 'data changed during the sweep');
    ok('both messes read the same as before the sweep');
    console.log('M3 DAYFLOW CHECK PASSED');
  } finally {
    server.closeAllConnections();
    server.close();
    await pool.end();
  }
}

main().catch((err) => {
  // fetch hides the network reason in err.cause.
  console.error('M3 DAYFLOW CHECK FAILED:', err.code || '', err.message, err.cause?.code || err.cause?.message || '');
  process.exitCode = 1;
});
