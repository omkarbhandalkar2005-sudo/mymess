'use strict';

// app_backend has no grant on app.menu_entries: every read and write is a database function (019).
const setEntry = 'SELECT app.set_menu_entry($1, $2, $3, $4, $5) AS entry';
const listMenu = 'SELECT app.list_weekly_menu($1) AS menu';

module.exports = { setEntry, listMenu };
