'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createBookingController } = require('./controller');

// Per user, not per IP, and only after the token is verified. Replays count too.
const perUser = (limit) =>
  rateLimit({
    windowMs: 10 * 60_000,
    limit,
    keyGenerator: (req) => req.userId,
    standardHeaders: 'draft-8',
    legacyHeaders: false,
    message: { error: 'too_many_requests' },
  });

// Mounted at /messes/:messId/bookings.
function createBookingRoutes({ requireAuth, withUserContext }) {
  const { requestBooking, listMine, listForMess, approve, reject, cancel } =
    createBookingController(withUserContext);
  const requestLimit = perUser(60);
  const decideLimit = perUser(300); // approve and reject share it: one booking per customer and meal
  const cancelLimit = perUser(60);

  const router = Router({ mergeParams: true });
  router.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    next();
  });
  router.get('/', requireAuth, listForMess);
  router.get('/mine', requireAuth, listMine);
  router.post('/', requireAuth, requestLimit, requestBooking);
  router.post('/:bookingId/approve', requireAuth, decideLimit, approve);
  router.post('/:bookingId/reject', requireAuth, decideLimit, reject);
  router.post('/:bookingId/cancel', requireAuth, cancelLimit, cancel);
  return router;
}

module.exports = { createBookingRoutes };
