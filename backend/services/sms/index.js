'use strict';

const { createFakeProvider } = require('./fake');

// A provider is { send({ phone, otp }): Promise<void> } and throws if the SMS was not accepted.
// Add the real DLT provider here before public launch.
function createSmsProvider({ SMS_PROVIDER, NODE_ENV }) {
  if (SMS_PROVIDER === 'fake') {
    if (NODE_ENV === 'production') throw new Error('The fake SMS provider is not allowed in production');
    return createFakeProvider();
  }
  throw new Error('Unknown SMS provider');
}

module.exports = { createSmsProvider };
