'use strict';

// app_backend has no grant on app.join_requests: every read and write is a database function.
const requestJoin = 'SELECT app.request_join($1, $2, $3) AS "joinRequest"';
const approve = 'SELECT app.approve_join_request($1, $2, $3) AS "joinRequest"';
const reject = 'SELECT app.reject_join_request($1, $2, $3) AS "joinRequest"';
const listMine = 'SELECT app.list_my_join_requests($1, $2) AS "joinRequests"';
const listForMess = 'SELECT app.list_mess_join_requests($1, $2, $3, $4) AS "joinRequests"';

module.exports = { requestJoin, approve, reject, listMine, listForMess };
