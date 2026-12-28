'use strict';

const { Router } = require('express');
const { rateLimit } = require('express-rate-limit');
const { createExtraController } = require('./controller');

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

const noStore = (req, res, next) => {
  res.set('Cache-Control', 'no-store');
  next();
};

// catalogueRoutes is mounted at /messes/:messId/extras, chargeRoutes at /messes/:messId/extra-charges.
function createExtraRoutes({ requireAuth, withUserContext }) {
  const { createExtra, updateExtra, listExtras, chargeExtra, listCharges, reverseCharge } =
    createExtraController(withUserContext);
  const catalogueLimit = perUser(60); // create and update share it
  const chargeLimit = perUser(300); // an owner charges many members in a short time
  const reverseLimit = perUser(60);

  const catalogueRoutes = Router({ mergeParams: true });
  catalogueRoutes.use(noStore);
  catalogueRoutes.get('/', requireAuth, listExtras);
  catalogueRoutes.post('/', requireAuth, catalogueLimit, createExtra);
  catalogueRoutes.patch('/:extraId', requireAuth, catalogueLimit, updateExtra);

  const chargeRoutes = Router({ mergeParams: true });
  chargeRoutes.use(noStore);
  chargeRoutes.get('/', requireAuth, listCharges);
  chargeRoutes.post('/', requireAuth, chargeLimit, chargeExtra);
  chargeRoutes.post('/:ledgerEntryId/reverse', requireAuth, reverseLimit, reverseCharge);

  return { catalogueRoutes, chargeRoutes };
}

module.exports = { createExtraRoutes };
