'use strict';

// Development only: sends nothing. The code is never logged, the phone only by its last 2 digits.
function createFakeProvider(log = console.log) {
  return {
    async send({ phone }) {
      log(`Fake SMS provider: nothing sent (phone ending ${phone.slice(-2)})`);
    },
  };
}

module.exports = { createFakeProvider };
