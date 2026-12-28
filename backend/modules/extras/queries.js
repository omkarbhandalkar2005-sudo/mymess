'use strict';

// app_backend has no grant on app.extras or app.ledger_entries: every read and write is a database
// function (023, 024). The casts keep a date as the client's YYYY-MM-DD string.
const create = 'SELECT app.create_extra($1, $2, $3, $4) AS extra';
const update = 'SELECT app.update_extra($1, $2, $3, $4, $5, $6) AS extra';
const list = 'SELECT app.list_extras($1, $2, $3) AS extras';
const charge = 'SELECT app.record_extra_charge($1, $2, $3, $4, $5::date, $6, $7) AS charge';
const listCharges = 'SELECT app.list_extra_charges($1, $2, $3::date, $4::date, $5, $6) AS charges';
const reverse = 'SELECT app.reverse_extra_charge($1, $2, $3, $4) AS charge';

module.exports = { create, update, list, charge, listCharges, reverse };
