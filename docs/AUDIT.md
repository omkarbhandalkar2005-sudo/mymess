# AUDIT — old site (my_mess, mymes.online)

Status: **M0 audit complete. Session (a) backend and session (b) frontend are both done.**
Source: `omkarbhandalkar2005-sudo/my_mess`, branch `main`, commit `7407f32`.
Method: read-only. The code was read, not run. Items marked **(verify)** are things that were not tested.
Line numbers in sections 1-4 are for `backend/app.js` unless another file is named. In section 5 they are for files under `docs/`.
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
- Everything under `docs/` (see section 5.4).
- Git history beyond the top three commit titles.
- Nothing was run: no server, no database, no `npm audit`.

## 5. Frontend audit (session b)

Source: `docs/` of the same commit `7407f32`. Line numbers in this section are for files under `docs/` (`app.js` means `docs/app.js`).
Pattern counts come from `grep -o` over all 15 HTML files and `app.js`. They count matches, not reviewed lines.

### 5.1 Feature list (frontend)

| Page | What it does | Code |
|---|---|---|
| `index.html` | Public landing page of Bhandalkar Mess with the price table. Logged-in users are redirected to `home.html`. | 14-17, 41-49 |
| `contact.html`, `terms.html`, `privacy-policy.html`, `refund-policy.html` | Public legal and contact pages (`public.css`). | whole files |
| `login.html` | Email and password sign-in, stores the session in `localStorage`. | 67-127 |
| `register.html` | Email OTP, 60-second resend timer, then register. | 69-166 |
| `forgot-password.html` | Two steps: email OTP, then new password. | 80-176 |
| `home.html`, admin | Booking requests (Lunch/Dinner toggle, food type filter, approve/reject) and per-weekday menu manager. | app.js 1098-1291 |
| `home.html`, customer | Today's meals, Veg/Non-Veg choice, extra chapati/bhakari, book or request again, push on/off. | app.js 956-1096, 1293-1456 |
| `add-tiffin.html` | Admin adds a tiffin entry and sees and deletes that day's entries. | app.js 663-744 |
| `record-payment.html` | Admin records a payment. | app.js 798-829 |
| `customers-list.html` (title "Customers Info") | Admin customer directory with search. | app.js 151-227 |
| `monthly-summary.html` | Admin table of every customer's monthly total, paid and pending. | app.js 99-149 |
| `customers-info.html` (title "Bill Summary") | Bill cards, tiffin and payment history, and "Pay Now" with Cashfree for customers. | app.js 454-506, 863-946 |
| `daily-tiffins-history.html` | Admin sees and deletes all tiffins of one date. | app.js 746-796 |
| Shared | Searchable customer selector, month filter, role badge, account modal, sidebar drawer, Web Push (`sw.js`). | app.js 229-643, 1293-1456 |

### 5.2 Mistakes

Same scale as section 2. IDs continue as F1, F2, ... for the frontend.

**F1 (High) The browser decides who is logged in and what role they have.**
`login.html` writes seven keys: `loggedIn`, `role`, `customer_id`, `name`, `contact`, `email`, `token` (106-112). `app.js` guards pages with `loggedIn` only (43-45), reads the role from storage (56-62) and uses stored `customer_id` to choose whose data to load (441-446, 456, 968, 1065, 1376). `index.html` redirects on `loggedIn` (16). Admin screens are hidden only by a CSS class set from the stored role (`styles.css` 135-138, inline script at `add-tiffin.html` 15-18). Anyone can edit `localStorage` and see the admin screens. The backend is expected to reject the calls (backend 105), not tested here. Name, phone, email and the 30-day token also sit in storage where any script on the page can read them.
v2: `GET /auth/me` is the only source, `localStorage` holds the JWT only (AGENTS §7).

**F2 (High for v2) Owner-written menu text is shown to customers without escaping.**
`formatMenuText` (962-965) only splits and joins. Its result goes into `innerHTML` unescaped at 1037, 1041 and 1044. The text is typed by the admin (`saveMenuDay`, 1263-1272) and shown to every customer in `loadTodaysMeals` (985-1056). With one trusted admin this is self-inflicted. With many mess owners, one owner can run script in every customer's browser and steal the token (F1). `b.status` is also unescaped at 1163.
`escapeHtml` exists (34-41) and is used for names (114, 217, 336, 842, 1159-1160). The gap is the menu path.
v2: `textContent` by default, escape every dynamic value (AGENTS §7).

**F3 (High for v2) A Content-Security-Policy cannot be added to this code.**
123 inline `onclick=` attributes in the HTML files, 9 more generated inside `app.js` (843, 1002, 1004, 1010, 1012, 1027, 1029, 1152, 1153), and inline `<script>` blocks on every page (e.g. `add-tiffin.html` 15 and 236). No CSP meta tag or `_headers` file exists in `docs/`.
v2: `addEventListener` only (AGENTS §7). No rule yet for the CSP itself. Add one: send a strict CSP header from Cloudflare Pages and allow only the script hosts that are needed.

**F4 (Medium) `window.fetch` is replaced globally, and the API URL is written four times.**
Monkey-patch at 10-27. It handles 401 only (21-24); 403 and 500 are not handled. The Render URL is repeated in `app.js` 7, `login.html` 68, `register.html` 70 and `forgot-password.html` 81, and those three pages use plain `fetch` outside the patch.
v2: one `api.js` wrapper (AGENTS §7).

**F5 (High) Server errors are shown as success.**
- `respondBooking` (1179-1190) throws away the response. The backend's "approved but billing failed" message (backend M7) never reaches the admin.
- `saveMenuDay` (1275-1283) prints "saved ✅" whenever both requests finish. `fetch` does not fail on HTTP 4xx or 5xx and `res.ok` is never checked.
- The three delete handlers (732-744, 784-796, 849-861) ignore the result and reload the list as if the delete worked.
- `bookMeal` (1088-1091) ignores `data.message`, so a refused booking shows nothing.
- `.then(res => res.json())` without a `res.ok` check at 105, 680, 713, 765, 818, 868, 913-914, 1088, 1130, 1181, 1209.
v2: `api.js` returns `{ ok, data, error }` and every screen shows errors the same way.

**F6 (Medium) Success is detected by searching the message text.**
`data.message.includes("success")` at 682-683 and 820, `includes("sent")` at `register.html` 94, `includes("successful")` at `register.html` 152. A changed server string breaks the screen, and a missing `message` throws.
v2: use HTTP status or a `{ ok: true }` field. No rule yet. Add to AGENTS §7.

**F7 (High) The published price promise is false, and prices live in three places.**
`index.html` 49 says "the price at the time of the order applies". The backend recomputes every bill with today's constants (backend M1, 127-132, 934-940), so the promise does not hold. Prices are also typed in `index.html` 41-46 and `app.js` 997 ("₹10 each"). The default meal time (958) and the "default to last month's bill" rule (73-76) are hardcoded in the UI too.
v2: each entry stores its amount (AGENTS §5), and prices shown to users come from the API, per mess.

**F8 (Medium) Logout does not end the session or the push subscription.**
`logout()` only clears storage (645-648). The token stays valid for 30 days (backend M12) and the phone stays subscribed, so a shared phone keeps receiving the previous user's notifications until someone logs in again (the comment at 1360 admits this).
v2: `token_version` bump on logout everywhere (AGENTS §6) and unsubscribe push on logout. No rule yet for the push part. Add it.

**F9 (Medium) Cache versions are bumped by hand, they disagree between pages, and the service worker caches nothing.**
`app.js?v=21` on six pages (`add-tiffin.html` 235, `customers-list.html` 175, `daily-tiffins-history.html` 174, `home.html` 298, `monthly-summary.html` 174, `record-payment.html` 189) but `?v=23` on `customers-info.html` 218. `styles.css` is `?v=7` on four pages, `?v=2` on three (`customers-info.html`, `monthly-summary.html`, `record-payment.html`, line 14 each) and has no version on login, register and forgot-password (line 14). One file under three URLs is cached as three copies, and the page on `v=23` can run a different shared script than the others. `sw.js` (36 lines) has `push` and `notificationclick` handlers only, with no `install`, `activate`, `fetch` or `caches`. `site.webmanifest` uses white `theme_color` and `background_color` (18-19) for a dark UI, has icons marked `maskable` only (9, 15), and has no `start_url` or `scope`.
v2: one version constant and a versioned cache from day one (AGENTS §7). No rule yet for the manifest. Add dark colours, `start_url` and `any` icons.

**F10 (Low) Duplicated and dead code, and page names that do not match.**
Three copies of the delete handler (732-744, 784-796, 849-861). Two list loaders with the same columns (703-730, 755-782). Two focus-trap copies (565-588, 620-643). `getCurrentMonthValue` (65-70) is never called. Everything is a global function in one 56 KB file, which the inline `onclick` needs. `customers-list.html` is titled "Customers Info", `customers-info.html` is "Bill Summary", and `monthly-summary.html` shows the all-customers table.
v2: modules and `addEventListener`, one name per page.

**F11 (Medium) The device clock and timezone decide dates.**
`getTodayLocalDate` (650-654) and the month filter default (73-76) use the device. `formatDate` (831-834) runs server dates through `new Date()`. The server uses IST (backend 138-149). A device in another timezone, or with a wrong clock, shows or defaults to a different day or month. **(verify)** whether the API sends DATE values as `...T00:00:00.000Z` (backend M20).
v2: server decides "today" in IST (AGENTS §5), dates travel as `YYYY-MM-DD` strings. No rule yet for the browser. Add: never pass a date string through `Date` for display.

**F12 (Medium) No guard against double taps on some buttons.**
`addTiffin` (664), `addPayment` (805) and Pay Now (467) disable their button. `bookMeal` (1064-1096) and the Approve and Reject buttons (1152-1153) do not, so a double tap sends two requests. Together with backend M7, two tiffin rows can be created.
v2: No rule yet. Add: every button that changes data is disabled until the response comes back.

**F13 (Medium) Pay Now sends an amount and customer chosen by the browser.**
The amount is the last bill the page fetched (459-464) and the customer id comes from `localStorage` (456, 473). The server must not trust either (backend M6).
v2: the server computes what is payable from the ledger and stores the order (AGENTS §6).

**F14 (Low) The whole customer list is loaded into the browser.**
`loadCustomerDirectory` (248-269) fetches everybody and filters in JavaScript (321-325). Fine for 26 customers. In v2 each mess needs server-side search and `mess_id` scope.

**F15 (Low) Heavy assets and one third-party script.**
`favicon.svg` is 1,178,655 bytes and is linked on every page (e.g. `login.html` 9). The 512 px icon is 239,176 bytes. The Cashfree SDK is loaded from `sdk.cashfree.com` in `customers-info.html` 217 and will need a CSP allow-list entry.
v2: small SVG favicon, resized icons.

### 5.3 What was done well (keep in v2)

- `escapeHtml` and `innerText` are used for most dynamic text (34-41, 114, 217, 336, 842, 1159, login 88/118).
- Accessible drawer and modal: focus trap, Escape, `aria-expanded` (545-643).
- Customer selector with combobox ARIA and loading, error and ready states (271-439).
- Buttons are disabled during add tiffin, add payment and Pay Now (664, 805, 467).
- Push permission is asked only after a click, with an iPhone home-screen hint (1388-1389, 1325).
- Role class applied in `<head>` before the page paints, so there is no flash (`add-tiffin.html` 15-18). Keep the idea, take the role from `/auth/me`.
- Public price, terms, privacy, refund and contact pages already exist. M6 needs them again.
- `sw.js` push and `notificationclick` handlers are small and correct (4-35).

### 5.4 Files read (frontend)

| File | Lines | Read |
|---|---|---|
| `docs/app.js` | 1457 (`wc -l` says 1456, last line has no newline) | all |
| `docs/sw.js` | 36 | all |
| `docs/site.webmanifest` | 21 | all |
| `docs/login.html` | 130 | all |
| `docs/register.html` | 168 | script only (66-168) |
| `docs/forgot-password.html` | 178 | script only (78-178) |
| `docs/home.html` | 319 | script only (296-319) |
| `docs/add-tiffin.html` | 250 | lines 15-30 and 236-250 |
| `docs/customers-info.html` | 234 | lines 217-234 |
| `docs/customers-list.html`, `daily-tiffins-history.html`, `monthly-summary.html`, `record-payment.html` | 188, 188, 188, 201 | inline init script after `app.js` only |
| `docs/index.html` | 85 | lines 14-24 and 41-49 |

Not read, on purpose:
- HTML markup of the nine app pages, except the lines above. They were only searched with `grep` (counts, script, link and version lines).
- `docs/styles.css` (1531 lines), only lines 135-138 via `grep`. `docs/public.css` (34 lines).
- `contact.html`, `terms.html`, `privacy-policy.html`, `refund-policy.html` (47, 59, 59, 50 lines): only searched for scripts and links.
- Image files and `CNAME` (listed by size only).
- Nothing was run in a browser.

### 5.5 Claims from the review notes, checked against the code

| Claim in the notes | Result |
|---|---|
| Auth guard is only `localStorage.loggedIn`, and the role is read from storage | True (`app.js` 43-45, 56-62). See F1. |
| `window.fetch` is monkey-patched | True (10-27). See F4. |
| 30 `innerHTML` | True for `app.js`, 30 matches, plus 1 in `login.html` 75 (a fixed icon string). |
| 100+ inline `onclick` | True: 123 in HTML plus 9 in `app.js`. Not `innerHTML`, but the inline handlers and inline scripts are what block a strict CSP. See F3. |
| Manual `?v=` cache bust and no caching strategy in `sw.js` | True, and worse: the versions differ between pages. See F9. |
| Backend: ledger SQL in "3 places" | Six places. See M2. |
| Backend: validation only in register | Booking also validates. Money endpoints do not. See M5. |

## 6. Rules still missing from `AGENTS.md`

Every "No rule yet" or "Add" in this file, in one list. They go into `AGENTS.md` (and `SPEC.md` where the schema changes) in the next session.

Backend:
- M8: booking state machine, and cancelling an approved booking voids its tiffin row in the same transaction.
- M9: trim and lowercase email once at the edge, store the validated value.
- M13: refuse to boot when a required environment variable is missing.
- M16: same response and same timing for known and unknown accounts on public routes.
- M22: one global error handler and a 404 handler.
- M24: reminder log table, so a repeated cron call is harmless.
- M25: `.gitignore` patterns for keys, certificates and dumps.

Frontend:
- F3: strict CSP header, no inline scripts.
- F6: success decided by HTTP status or `{ ok }`, never by message text.
- F8: unsubscribe push on logout.
- F9: manifest with dark colours, `start_url`, `any` icons.
- F11: dates as `YYYY-MM-DD` strings, never through `Date` for display.
- F12: every data-changing button is disabled while its request is open.
