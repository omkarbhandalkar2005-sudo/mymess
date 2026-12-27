'use strict';

// Routing, validation and error mapping for the weekly menu. The database is a fake.
// Who may read and write is tested against real SQL in menu.db.test.js.
const { test, before, after, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const queries = require('../modules/menu/queries');
const { createHarness } = require('../testing/messes-harness');

const A = '11111111-2222-4333-8444-555555555555';
const B = '22222222-2222-4333-8444-555555555555';
const M = '99999999-2222-4333-8444-555555555555';
const ENTRY = {
  dayOfWeek: 1, mealSlot: 'lunch', description: 'Poha', dietaryTag: 'veg', updatedAt: '2026-12-27T10:00:00.000Z',
};
const BODY = { description: 'Poha', dietaryTag: 'veg' };
const calls = [];
let harness, app, row, queryError, connectError;

async function withUserContext(userId, fn) {
  if (connectError) throw connectError;
  return fn({
    async query(sql, params) {
      calls.push({ userId, sql, params });
      if (queryError) throw queryError;
      return { rows: [row] };
    },
  });
}

const put = (body = BODY, { sub = A, path = `${M}/menu/1/lunch` } = {}) =>
  app.send(`/messes/${path}`, {
    sub,
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
const list = (path = `${M}/menu`, sub = A) => app.send(`/messes/${path}`, { sub });
const pgError = (code) => Object.assign(new Error('secret database detail'), { code });

before(async () => {
  harness = await createHarness();
});
beforeEach(async () => {
  calls.length = 0;
  queryError = connectError = undefined;
  row = { entry: ENTRY, menu: [ENTRY] };
  app = await harness.startApp(withUserContext);
});
after(() => harness.close());

test('no token: 401 and no database call', async () => {
  assert.equal((await put(BODY, { sub: null })).status, 401);
  assert.equal((await list(`${M}/menu`, null)).status, 401);
  assert.equal(calls.length, 0);
});

test('set passes the path and the trimmed body as the token user', async () => {
  const res = await put({ description: '  चपाती, भाजी \n', dietaryTag: 'both' }, { path: `${M}/menu/7/dinner` });
  assert.deepEqual([res.status, res.data], [200, ENTRY]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.setEntry, params: [M, 7, 'dinner', 'चपाती, भाजी', 'both'] }]);
});

test('list returns only the named fields', async () => {
  row = { menu: [{ ...ENTRY, updatedAt: '2026-12-27T15:30:00+05:30', createdBy: A }] };
  const res = await list();
  assert.deepEqual([res.status, res.data], [200, { menu: [ENTRY] }]);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.deepEqual(calls, [{ userId: A, sql: queries.listMenu, params: [M] }]);
  row = { menu: [] };
  assert.deepEqual((await list()).data, { menu: [] });
});

test('500 characters are accepted, counted as code points', async () => {
  assert.equal((await put({ ...BODY, description: '🍛'.repeat(500) })).status, 200);
});

test('bad input is 400 and a bad mess id is 404, with no database call', async () => {
  for (const body of [
    {},
    { description: 'Poha' },
    { dietaryTag: 'veg' },
    { ...BODY, description: '   ' },
    { ...BODY, description: 'x'.repeat(501) },
    { ...BODY, description: 'a\nb' },
    { ...BODY, description: 'a\tb' },
    { ...BODY, description: 'a\u0000b' },
    { ...BODY, description: 'a\u2028b' },
    { ...BODY, description: 'a\ud800b' },
    { ...BODY, description: 5 },
    { ...BODY, dietaryTag: 'egg' },
    { ...BODY, messId: M },
  ]) {
    const res = await put(body);
    assert.deepEqual([res.status, res.data], [400, { error: 'bad_request' }], JSON.stringify(body));
  }
  for (const path of ['0/lunch', '8/lunch', '01/lunch', 'monday/lunch', '1/snack', '1/Lunch', '1/lunch?x=1']) {
    assert.equal((await put(BODY, { path: `${M}/menu/${path}` })).status, 400, path);
  }
  assert.equal((await list(`${M}/menu?userId=${B}`)).status, 400);
  assert.equal((await put(BODY, { path: 'nope/menu/1/lunch' })).status, 404);
  assert.equal((await list('nope/menu')).status, 404);
  assert.equal(calls.length, 0);
});

test('known SQLSTATEs map to safe responses', async () => {
  for (const [code, status, error] of [
    ['P0002', 404, 'not_found'],
    ['28000', 403, 'forbidden'],
    ['22023', 400, 'bad_request'],
  ]) {
    queryError = pgError(code);
    for (const res of [await put(), await list()]) {
      assert.deepEqual([res.status, res.data], [status, { error }], code);
    }
  }
  queryError = pgError('MM002');
  const res = await put();
  assert.deepEqual([res.status, res.data], [409, { error: 'mess_archived' }]);
});

test('other failures are a plain 500', async (t) => {
  t.mock.method(console, 'error', () => {});
  for (const failure of [
    () => (queryError = pgError('XX000')),
    () => (connectError = pgError('28000')), // a login failure, not a user error
  ]) {
    queryError = connectError = undefined;
    failure();
    for (const res of [await put(), await list()]) {
      assert.deepEqual([res.status, res.data], [500, { error: 'internal_error' }]);
    }
  }
});

test('the 61st write is 429, per user; reads are not counted', async () => {
  for (let i = 0; i < 60; i++) assert.equal((await put()).status, 200);
  const res = await put();
  assert.deepEqual([res.status, res.data], [429, { error: 'too_many_requests' }]);
  assert.equal((await put(BODY, { sub: B })).status, 200);
  assert.equal((await list()).status, 200);
});
