'use strict';

const { createRemoteJWKSet, jwtVerify, errors } = require('jose');

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const BEARER = /^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/i;

// A failure to fetch the keys is our outage, not a bad token.
const isTokenError = (err) =>
  err instanceof errors.JOSEError &&
  !(err instanceof errors.JWKSTimeout) &&
  err.code !== 'ERR_JOSE_GENERIC';

// Authentication only: sets req.userId. Authorization is checked against the database per route.
function createRequireAuth(supabaseUrl) {
  const issuer = `${supabaseUrl}/auth/v1`;
  // Keys are fetched on first use, cached, and fetched again when an unknown key id appears.
  const keys = createRemoteJWKSet(new URL(`${issuer}/.well-known/jwks.json`));

  const reject = (res) =>
    res.set('WWW-Authenticate', 'Bearer').status(401).json({ error: 'unauthorized' });

  return async function requireAuth(req, res, next) {
    const match = BEARER.exec(req.get('authorization') || '');
    if (!match) return reject(res);
    try {
      const { payload } = await jwtVerify(match[1], keys, {
        algorithms: ['ES256'], // refuses HS256 and "none"
        issuer,
        audience: 'authenticated',
        requiredClaims: ['sub', 'exp'],
        clockTolerance: 5,
      });
      if (
        payload.role !== 'authenticated' ||
        payload.is_anonymous === true ||
        typeof payload.sub !== 'string' ||
        !UUID.test(payload.sub)
      ) {
        return reject(res);
      }
      req.userId = payload.sub;
    } catch (err) {
      return isTokenError(err) ? reject(res) : next(err);
    }
    return next();
  };
}

module.exports = { createRequireAuth };
