'use strict';

function notFound(req, res) {
  res.status(404).json({ error: 'not_found' });
}

const CLIENT_ERRORS = { 400: 'bad_request', 413: 'payload_too_large', 415: 'unsupported_media_type' };

// Express recognises an error handler by its four arguments.
function errorHandler(err, req, res, next) {
  if (res.headersSent) return next(err);
  const status = err.status >= 400 && err.status < 500 ? err.status : 500;
  // Client errors are not logged: they can carry the raw request body.
  if (status === 500) console.error(err);
  res.status(status).json({ error: status === 500 ? 'internal_error' : CLIENT_ERRORS[status] || 'bad_request' });
}

module.exports = { notFound, errorHandler };
