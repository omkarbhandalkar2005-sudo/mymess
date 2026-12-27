'use strict';

// app_backend has no grant on app.bookings: every read and write is a database function (022).
// The casts keep a date as the client's YYYY-MM-DD string, with no JavaScript Date in between.
const request = 'SELECT app.request_booking($1, $2, $3::date, $4, $5) AS booking';
const approve = 'SELECT app.approve_booking($1, $2, $3) AS booking';
const reject = 'SELECT app.reject_booking($1, $2, $3) AS booking';
const cancel = 'SELECT app.cancel_booking($1, $2, $3) AS booking';
const listMine = 'SELECT app.list_my_bookings($1, $2, $3) AS bookings';
const listForMess = 'SELECT app.list_mess_bookings($1, $2, $3::date, $4::date, $5, $6) AS bookings';

module.exports = { request, approve, reject, cancel, listMine, listForMess };
