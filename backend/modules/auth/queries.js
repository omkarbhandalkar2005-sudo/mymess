'use strict';

// RLS already limits app_backend to the caller's rows. Every query still filters by user,
// and by status, because RLS also shows revoked, left and closed rows.

const selectProfile = 'SELECT display_name AS "displayName" FROM app.user_profiles WHERE user_id = $1';

const updateDisplayName = `
  UPDATE app.user_profiles SET display_name = $2 WHERE user_id = $1
  RETURNING display_name AS "displayName"`;

const selectOwnedMesses = `
  SELECT m.id AS "messId", m.code, m.name, m.status
  FROM app.mess_staff s
  JOIN app.messes m ON m.id = s.mess_id
  WHERE s.user_id = $1 AND s.status = 'active'
  ORDER BY s.created_at, s.id`;

const selectMemberships = `
  SELECT ms.id AS "membershipId", ms.status, m.id AS "messId", m.code, m.name AS "messName"
  FROM app.memberships ms
  JOIN app.messes m ON m.id = ms.mess_id
  WHERE ms.customer_user_id = $1 AND ms.status IN ('pending', 'active')
  ORDER BY ms.created_at, ms.id`;

module.exports = { selectProfile, updateDisplayName, selectOwnedMesses, selectMemberships };
