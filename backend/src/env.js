'use strict';

const fs = require('node:fs');
const { z } = require('zod');

const LOCAL_HOSTS = ['localhost', '127.0.0.1', '[::1]'];

// Must log in as app_backend (pooler form: app_backend.<project-ref>), never as postgres.
// Query parameters are refused because sslmode there would override the TLS settings.
function isDatabaseUrl(value) {
  try {
    const url = new URL(value);
    return (
      ['postgres:', 'postgresql:'].includes(url.protocol) &&
      /^app_backend(\.[a-z0-9]+)?$/.test(url.username) &&
      url.password !== '' &&
      url.hostname !== '' &&
      url.pathname.length > 1 &&
      url.search === ''
    );
  } catch {
    return false;
  }
}

// TLS with certificate and host name checks for every non-local host.
function databaseSsl(databaseUrl, caPath) {
  if (LOCAL_HOSTS.includes(new URL(databaseUrl).hostname)) return false;
  try {
    const ca = fs.readFileSync(caPath, 'utf8');
    if (ca.includes('BEGIN CERTIFICATE')) return { ca, rejectUnauthorized: true };
  } catch {
    // Reported by the caller, by variable name only.
  }
  return null;
}

// An exact origin such as https://messs.online: no wildcard, path or trailing slash.
function isOrigin(value) {
  try {
    const url = new URL(value);
    return ['http:', 'https:'].includes(url.protocol) && url.origin === value && !value.includes('*');
  } catch {
    return false;
  }
}

// An origin, over https unless it is local (keys fetched over plain http could be swapped).
function isSupabaseUrl(value) {
  return isOrigin(value) && (value.startsWith('https://') || LOCAL_HOSTS.includes(new URL(value).hostname));
}

// Supabase hook secret, "v1,whsec_<base64>". Becomes the raw HMAC key (at least 24 bytes).
const hookSecret = z
  .string()
  .regex(/^v1,whsec_[A-Za-z0-9+/]+={0,2}$/)
  .transform((s) => Buffer.from(s.slice('v1,whsec_'.length), 'base64'))
  .refine((key) => key.length >= 24);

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
  // Project URL (not secret). Token issuer and public keys are derived from it.
  SUPABASE_URL: z.string().refine(isSupabaseUrl),
  DATABASE_URL: z.string().refine(isDatabaseUrl),
  // Path to the Supabase CA certificate. Required unless the database is local.
  DATABASE_CA_CERT_PATH: z.string().optional(),
  // Add the real provider name here when its adapter exists.
  SMS_PROVIDER: z.enum(['fake']),
  SMS_HOOK_SECRET: hookSecret,
});

function fail(names) {
  // Names only, never values.
  console.error(`Invalid or missing environment variables: ${names.join(', ')}`);
  process.exit(1);
}

function loadEnv(source) {
  const result = schema.safeParse(source);
  if (!result.success) fail([...new Set(result.error.issues.map((i) => i.path[0]))]);
  const ssl = databaseSsl(result.data.DATABASE_URL, result.data.DATABASE_CA_CERT_PATH);
  if (ssl === null) fail(['DATABASE_CA_CERT_PATH']);
  const { SMS_HOOK_SECRET, ...data } = result.data;
  // Fail closed: production never runs with the provider that sends nothing.
  if (data.NODE_ENV === 'production' && data.SMS_PROVIDER === 'fake') fail(['SMS_PROVIDER']);
  return { ...data, SMS_HOOK_KEY: SMS_HOOK_SECRET, DATABASE_SSL: ssl };
}

module.exports = { loadEnv };
