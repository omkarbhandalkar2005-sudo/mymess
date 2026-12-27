'use strict';

// app_backend has no grant on app.tiffin_entries: every read and write is a database function (020).
// The casts keep a date as the client's YYYY-MM-DD string, with no JavaScript Date in between.
const recordTiffin = 'SELECT app.record_tiffin($1, $2, $3::date, $4, $5, $6) AS entry';
const listTiffin = 'SELECT app.list_tiffin_entries($1, $2, $3::date, $4::date, $5, $6) AS entries';

module.exports = { recordTiffin, listTiffin };
