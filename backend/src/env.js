'use strict';

const { z } = require('zod');

// An exact origin such as https://messs.online: no wildcard, path or trailing slash.
function isOrigin(value) {
  try {
    const url = new URL(value);
    return ['http:', 'https:'].includes(url.protocol) && url.origin === value && !value.includes('*');
  } catch {
    return false;
  }
}

const integer = (min, max) =>
  z.string().regex(/^\d+$/).transform(Number).pipe(z.number().int().min(min).max(max));

// No defaults on purpose: a missing variable stops the server.
const schema = z.object({
  NODE_ENV: z.enum(['development', 'test', 'production']),
  PORT: integer(0, 65535),
  CORS_ORIGINS: z
    .string()
    .transform((s) => s.split(',').map((o) => o.trim()))
    .pipe(z.array(z.string().refine(isOrigin)).min(1)),
  // Number of reverse proxies in front of the app (0 locally). Needed for per-IP limits.
  TRUST_PROXY: integer(0, 5),
});

function loadEnv(source) {
  const result = schema.safeParse(source);
  if (!result.success) {
    const names = [...new Set(result.error.issues.map((i) => i.path[0]))];
    // Names only, never values.
    console.error(`Invalid or missing environment variables: ${names.join(', ')}`);
    process.exit(1);
  }
  return result.data;
}

module.exports = { loadEnv };
