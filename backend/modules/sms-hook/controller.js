'use strict';

const { z } = require('zod');
const { verifyWebhook } = require('../../services/webhook');

// Supabase sends many more user fields. Only these two are read, the rest are dropped.
const payloadSchema = z.object({
  user: z.object({ phone: z.string().regex(/^\+?[1-9]\d{7,14}$/) }),
  sms: z.object({ otp: z.string().regex(/^\d{6,10}$/) }),
});

// Error shape expected by Supabase Auth hooks. Never includes input or provider details.
const fail = (res, code, message) => res.status(code).json({ error: { http_code: code, message } });

function parseJson(buffer) {
  try {
    return JSON.parse(buffer.toString('utf8'));
  } catch {
    return undefined;
  }
}

function createSendSmsHandler({ key, smsProvider }) {
  return async function sendSms(req, res) {
    // Not a Buffer when the content type is not JSON: the signature check then fails.
    const raw = Buffer.isBuffer(req.body) ? req.body : Buffer.alloc(0);
    if (!verifyWebhook(key, req.headers, raw)) return fail(res, 401, 'invalid_signature');

    const payload = payloadSchema.safeParse(parseJson(raw));
    if (!payload.success) return fail(res, 400, 'invalid_payload');

    try {
      await smsProvider.send({ phone: payload.data.user.phone, otp: payload.data.sms.otp });
    } catch (err) {
      // A provider error can echo the request, so only its code is logged.
      console.error('SMS provider failed:', err.code || 'unknown');
      return fail(res, 500, 'sms_send_failed');
    }
    return res.status(200).json({});
  };
}

module.exports = { createSendSmsHandler };
