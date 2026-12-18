# AUDIT — old site (my_mess, mymes.online)

Status: **session (a) backend: done. Session (b) frontend (`docs/`): not started.**
Source: `omkarbhandalkar2005-sudo/my_mess`, branch `main`, commit `7407f32`.
Method: read-only. The code was read, not run. Items marked **(verify)** are things that were not tested.
Line numbers are for `backend/app.js` unless another file is named.
Rules referenced are in `AGENTS.md` (§ = section).

## 1. Feature list (backend)

| Area | Endpoint | Lines | Access |
|---|---|---|---|
| Health | `GET /` | 366 | public |
| Register | `POST /send-otp`, `POST /register` | 371, 411 | public |
| Login | `POST /login` (JWT, 30 days) | 473 | public |
| Forgot password | `POST /forgot-password/send-otp`, `POST /forgot-password/reset` | 514, 557 | public |
| Customers | `GET /api/customers` | 617 | admin |
| Tiffin | `GET /tiffin-by-date/:date`, `POST /add-tiffin`, `GET /tiffin-history/:id`, `DELETE /tiffin/:id` | 630, 648, 857, 879 | admin / owner |
| Payments (manual) | `POST /add-payment`, `GET /payment-history/:id` | 669, 897 | admin / owner |
| Payments (online) | `POST /create-cashfree-order`, `POST /cashfree-webhook` | 690, 767 | owner / Cashfree |
| Bills | `GET /final-bill/:id` (all-time or one month), `GET /api/monthly-summary` | 960, 1071 | owner / admin |
| FIFO ledger helper | `buildMonthlyLedger()` | 927 | internal |
| Web Push | `GET /push/public-key`, `POST /push/subscribe`, `POST /push/unsubscribe` | 1223, 1231, 1253 | public / owner / any user |
| Push helpers | to one customer, all admins, all customers; new booking; online payment | 195-272 | internal |
| Daily booking | `GET /menu/today/:customer_id`, `POST /bookings` | 1274, 1320 | owner |
| Booking admin | `GET /admin/bookings/today`, `POST .../approve`, `POST .../reject` | 1394, 1413, 1460 | admin |
| Weekly menu | `GET /admin/menu`, `PUT /admin/menu` (push on change) | 1490, 1501 | admin |
| Bill reminders | `POST /cron/bill-reminders` (called by cron-job.org) | 281 | secret header |
| Config | helmet, CORS allow-list, login and OTP rate limits, raw-body capture | 45-81 | n/a |
| `db.js` | mysql2 callback pool, TLS options | 1-39 | n/a |

Roles: only `admin` and `customer`, one global admin (105). There is no concept of a mess.

## 2. Mistakes

Severity: **High** = wrong money or data leak risk. **Medium** = real bug or weakness. **Low** = cleanup.
"v2" says how the new project avoids it. "No rule yet" means `AGENTS.md` has no rule for it and one should be added.

### A. Money and billing

**M1 (High) Prices are constants in code, and tiffin rows store no amount.**
Prices at 127-132. Tiffin rows are inserted with only quantity and extras (655-656, 1439-1440). Every bill multiplies by today's constants (934-940, 996-1002, 1122-1128). Changing a price silently changes every old bill.
v2: every tiffin entry stores its own `amount` (AGENTS §5).

**M2 (High) The ledger is copy-pasted six times and the copies disagree.**
Same aggregate SQL and price formula appear in reminders (302-311), final-bill all-time (969-1002), final-bill monthly (1025-1035), summary all-time (1079-1128), summary monthly (1149-1158), plus `buildMonthlyLedger` (927-957). The all-time paths do not use FIFO and can show negative pending (comment at 965-967, math at 1005, 1131), so the all-time and monthly views can show different numbers for the same customer.
v2: one `backend/services/ledger.js` (AGENTS §5).

**M3 (Medium) Advance is lost, and money is handled as loose JS numbers.**
In `buildMonthlyLedger` the leftover `remaining` after the last month is thrown away (927-957). Months without tiffin are not in the map (1053-1055 return zeros), so extra money never shows as advance in monthly views. Payment sums are subtracted without `Number()` at 1004-1005, 1115, 1131, 1189 (mysql2 returns DECIMAL aggregates as strings by default, **(verify)**). Pending is rounded with `Math.round` at 346.
v2: DECIMAL(10,2), extra money becomes advance (AGENTS §5).

**M4 (High) Hard delete, no audit log, and no way to fix a wrong payment.**
`DELETE FROM tiffin` at 879-894. No `voided_at`, no audit table anywhere in the file. The only other deletes are push subscriptions (206, 1260), so a wrongly entered payment cannot be removed or corrected through the API at all.
v2: void, never delete, with audit log (AGENTS §4).

**M5 (High) Money endpoints do not validate input.**
`/add-payment` only checks the fields are truthy (672); a negative, text or huge amount and any date string go to the database (679). `/add-tiffin` does not check `type`, `quantity`, `date` or extras (651-658). The ledger treats every type other than `Fast` as regular (e.g. 971), so a typo like `fast` bills 70 instead of 50, and a negative quantity creates a negative bill.
v2: `zod` on every request, `type` as enum (AGENTS §4).

**M6 (Medium) Online payment is not tied to a stored order.**
`/create-cashfree-order` saves nothing (718-757). The webhook takes customer and amount from the payload (805-813, with a fallback regex at 810-813) and never checks order id, amount or customer against a record. (The signature check itself is good, see section 3.)
v2: `payment_orders` table, match order id, mess and amount (AGENTS §6).

### B. Data integrity

**M7 (High) Approving a booking is two writes with no transaction, and it can race.**
`UPDATE bookings` (1432) then `INSERT INTO tiffin` (1442). If the second fails, the booking stays approved but unbilled (the message at 1445 admits it). The "already approved" check (1428) is read-then-write, so two quick approves can insert two tiffin rows (no guard in code).
v2: transaction for every multi-table write (AGENTS §4).

**M8 (Medium) Booking status changes are not checked.**
Reject (1461) never reads the current status, so rejecting an approved booking leaves its tiffin row billed (inserted at 1439-1442). Approve only blocks `approved` (1428), so a rejected booking can be approved.
v2: No rule yet. Add a booking state machine (pending → approved / rejected) and void the tiffin row inside the same transaction when an approved booking is cancelled.

**M9 (Medium) Validated value and stored value differ, and email is not normalised.**
Registration validates `String(name).trim()` etc. (423-425) but inserts the raw `name`, `contact`, `email` (461). Email is used as typed for lookups and OTP keys (378, 391, 430, 480, 521, 536, 568, 596), so `A@x.com` and `a@x.com` are different keys. A duplicate-email race at insert (458-465) is not handled (`ER_DUP_ENTRY` becomes a generic 500).
v2: No rule yet. Add: trim and lowercase email once at the edge, store the validated value.

**M10 (Medium) Role checks are written three different ways.**
`role = 'customer'` (299, 618, 1075) versus `LOWER(TRIM(c.role)) = 'admin'` (229) versus `COALESCE(role,'customer') <> 'admin'` (241); login lowercases (495). A customer with a NULL role gets pushes but is missing from every list.
v2: role as a fixed enum column (roles listed in AGENTS §1).

**M11 (Low) Menu update accepts any day or meal value.**
`PUT /admin/menu` checks only that `day_of_week` and `meal_type` exist (1504), so arbitrary rows can be created.
v2: `zod` enums (AGENTS §4).

### C. Auth and security

**M12 (High) The role lives in the JWT and is trusted for 30 days.**
Token carries `{ id, role }` (497), verified without a database lookup (96), and `requireAdmin` trusts `req.user.role` (105). A role change or removal has no effect until the token expires. Password reset (596-607) does not invalidate old tokens and there is no "log out everywhere".
v2: JWT carries id and `token_version` only, user loaded from DB on each request (AGENTS §4, §6).

**M13 (Medium) The server starts with missing secrets.**
Missing `JWT_SECRET` only warns (85-87); `/login` then succeeds with `token: null` (496-498). Missing Cashfree keys also only warn (19-23).
v2: secrets only from `process.env`, no fallbacks (AGENTS §6). Add: refuse to boot if a required variable is missing.

**M14 (High) OTPs are kept in process memory, in plain text.**
`otpStore` and `resetOtpStore` (134-135, 391, 536) are lost on restart or Render sleep, cannot work with two instances, and entries are only removed when used or expired-and-tried, so they pile up. The compare uses `!==` (441, 579), not constant time.
v2: hashed `otp_challenges` table (AGENTS §6).

**M15 (Medium) OTP abuse limits are weak.**
Only a per-IP limit of 5 per 15 minutes on the two send routes (68-74, 371, 514). No per-email or per-day limit and no 60-second resend gap. Each new OTP resets attempts to 0 (391, 536). `/register` (411) and `/forgot-password/reset` (557) have no rate limiter. Reset checks `newPassword.length` without a type check (564) while register has one (418).
v2: per-email, per-IP, per-day limits from the start (AGENTS §6).

**M16 (Low) Account existence leaks.**
`/send-otp` returns 409 for a registered email (384-386) while forgot-password hides it (527-531). Login returns early for an unknown email without running bcrypt (486-488), so response time differs. The login limiter is per-IP only (60-67).
v2: No rule yet. Add: same response and same timing for unknown and known emails on public routes.

**M17 (Medium) Push unsubscribe has no ownership check.**
`/push/unsubscribe` uses `requireAuth` only and deletes any endpoint it is given (1253-1260).
v2: ownership check from the database (AGENTS §4).

**M18 (High for v2) There is no tenant model.**
No `mess_id` anywhere in the file. Admin is one global role (105). Queries run over whole tables: summary (1149-1158) and reminders (302-311) read every customer's tiffin rows.
v2: every query filters by `mess_id`, tenant isolation tests (AGENTS §4, §8).

**M19 (Low) Config is hardcoded.**
Allowed origins (47-51), sender address (154), Render URL in `notify_url` (729), one global Cashfree key (740-741, 770).
v2: per-owner encrypted Cashfree secret (AGENTS §6); origins and URLs from environment config.

**M20 (Low) TLS check can be turned off, and DATE handling is not set.**
`DB_SSL_INSECURE=true` disables certificate verification (`db.js` 9, 15). The pool sets no `dateStrings` or `timezone` (`db.js` 18-29), so DATE columns may come back as JS Dates **(verify in session b: how the frontend shows dates)**.
v2: no insecure switch; dates stay `DATE` and are compared on the server in IST (AGENTS §5).

### D. Code structure and operations

**M21 (High, structural) One 1551-line file with nested callbacks.**
All routes, helpers, push and cron in `app.js`. Callbacks nest up to five levels (315-362, 1517-1544). `db.js` uses the callback `mysql2` API (line 2).
v2: modules plus `async/await` and `mysql2/promise` (AGENTS §2, §4).

**M22 (Medium) No error handling layer, no tests, wrong package metadata.**
Only three `app.use` calls (45, 52, 76): no error middleware, no 404 handler, no `unhandledRejection` handler. `package.json` line 8 is the npm placeholder test script; line 5 says `main: index.js` but the app is `app.js`; no `engines` field.
v2: tests for tenant isolation and ledger (AGENTS §8). No rule yet for a global error handler. Add one.

**M23 (Low) Two different IST calculations.**
`getIST()` (138-149, uses `getTimezoneOffset`) and the reminder code (293-296, adds 5.5 hours and reads `getUTC*`). A comment at 137 still says Railway.
v2: one date helper, "today" computed on the server in IST (AGENTS §5).

**M24 (Low) Reminder job can double-send and has N+1 queries.**
`/cron/bill-reminders` (281-363) runs one push lookup per customer (216-221, 350). Nothing records that a reminder was sent, so a retried cron call sends it twice. Customers without a push subscription are never reminded (no email fallback). Calling the route is protected well (286-290).
v2: No rule yet. Add: reminder log table so a repeat call is harmless.

**M25 (Low) Repo hygiene on a public repo.**
Root `.gitignore` lists only `node_modules/` and `.env`. Git history has a commit "Remove unused Aiven ca.pem" (`6e8b751`), so a certificate file was once committed.
v2: `.gitignore` already covers `.env*` (commit `d81a1c3`). Add key, certificate and dump patterns before the first code commit.

## 3. What was done well (keep in v2)

- Cashfree webhook: signature over the raw body, `timingSafeEqual` (76-81, 767-789).
- Payment insert is idempotent: lookup plus UNIQUE key with `ER_DUP_ENTRY` handled (825-853).
- OTP from `crypto.randomInt` (388, 533).
- Queries use `?` placeholders. The two template insertions (863, 903) add fixed strings only, not user input.
- `helmet`, CORS allow-list and rate limits exist (45-74).
- Cron route secret compared with `timingSafeEqual` (286-290).
- Forgot-password hides whether the email exists (527-531).
- The FIFO idea (919-957) is the right model for v2's ledger.
- Push failures never block the main action, and dead subscriptions are cleaned (195-213).

## 4. Files read

| File | Lines | Read |
|---|---|---|
| `backend/app.js` | 1551 (`wc -l` says 1550 because the last line has no newline) | all |
| `backend/db.js` | 39 | all |
| `backend/package.json` | 25 | all |
| `.gitignore` (root) | 2 | all |

Not read, on purpose:
- `backend/package-lock.json` (1315 lines, generated file).
- Everything under `docs/` (frontend, session b).
- Git history beyond the top three commit titles.
- Nothing was run: no server, no database, no `npm audit`.

## 5. To finish in session (b)

Frontend audit of `docs/`, then add its feature list, mistakes and files read here, and tick M0 in `STATUS.md`.
Check specifically: what is kept in `localStorage`, `innerHTML` use, inline `onclick`, `fetch` wrapper, service worker cache versioning, date display, and the `(verify)` items above.
