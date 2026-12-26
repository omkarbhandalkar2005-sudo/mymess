'use strict';

const createMess = 'SELECT app.create_mess($1, $2) AS mess';
const publishMess = 'SELECT app.publish_mess($1, $2) AS mess';

// Active owner only: RLS would also show messes the user is a customer of, so filter here.
const selectOwnedMesses = `
  SELECT m.id, m.code, m.name, m.status, m.created_at AS "createdAt"
  FROM app.mess_staff s
  JOIN app.messes m ON m.id = s.mess_id
  WHERE s.user_id = $1 AND s.role = 'owner' AND s.status = 'active'
  ORDER BY s.created_at, s.id`;

module.exports = { createMess, publishMess, selectOwnedMesses };
