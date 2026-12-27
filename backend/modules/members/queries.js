'use strict';

// app_backend has no grant on app.plan_subscriptions: the list is a database function (021).
const listMembers = 'SELECT app.list_mess_members($1, $2, $3, $4) AS members';

module.exports = { listMembers };
