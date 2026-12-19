# AGENTS.md — mymess (messs.online)

Read this file first, then `docs/STATUS.md`, then the relevant part of `docs/SPEC.md`.
This file holds the rules. `docs/STATUS.md` holds the progress.

## 1. What this project is

A multi-mess platform. Many mess owners run their own mess; customers join one or more messes and see tiffin, bookings, bills and payments.
The old single-mess site (mymes.online) keeps running separately. This is a new repo and a new database. Use the old repo only as a reference.

Roles: `platform_admin`, `mess_owner`, `customer`.

## 2. Stack

- Frontend: static HTML, CSS, JS (PWA) on Cloudflare Pages. No framework, no build step unless STATUS.md says so.
- Backend: Node.js + Express on Render. Use `async/await` and `mysql2/promise`. No callback style.
- Database: TiDB Cloud (MySQL-compatible), TLS on.
- Email OTP: Brevo. Phone OTP: Firebase Auth. Payments: Cashfree.
- Design: dark theme only, mobile-first. Background `#0a0a0a`, surface `#141414`, accent `#1fceb8`.

## 3. Working rules (how to deliver code)

- One session = one task. Do only the task named in the session. Do not touch anything else.
- New file: give the complete file.
- Existing file: give exact Find → Replace blocks, one change at a time, and wait for confirmation before the next one.
- Before every commit: give test steps (what to run, what output means pass). Commit only after the test passes.
- Never claim something works without saying how it was or can be verified.
- End of session: give the exact updated text for `docs/STATUS.md`.
- Code, comments and commit messages are in English.

## 4. Backend rules

- Layout: `backend/modules/<name>/` with `routes.js`, `controller.js`, `queries.js`. Shared logic in `backend/services/`. No giant single file.
- Role and `mess_id` are checked on the server on every request. Never trust role, user id or mess id sent by the client.
- Do not put the role in the JWT as the source of truth. The JWT carries the user id and `token_version` only. On every request load the user from the database, reject the token if its `token_version` differs from `users.token_version`, and check the role or membership from the database.
- Every query that touches mess data must filter by `mess_id`. A missing `mess_id` filter is a data-leak bug.
- Validate every request body, params and query (use `zod`). Reject unknown or malformed input.
- Wrap any operation that writes to more than one table in a transaction (`BEGIN` / `COMMIT` / `ROLLBACK`).
- Never hard-delete money or tiffin records. Void them (`voided_at`, `voided_by`) and keep history. Important changes go into an audit log.
- Never build SQL by string concatenation. Use `?` placeholders only.
- Do not leak internal errors to the client. Log details on the server, return a short message.
- Every status field has an explicit allowed-transitions table (for example booking: `pending` → `approved` or `rejected`; `approved` → `cancelled`). The server reads the current status and rejects any other change. Cancelling an approved booking voids its tiffin entry in the same transaction.
- Normalise email once, in the `zod` schema (trim, lowercase). Store and look up the validated value, never the raw input. Handle duplicate-key errors (`ER_DUP_ENTRY`) as a clean 409, not a 500.
- One global error handler and one 404 handler. Log `unhandledRejection` and `uncaughtException` with details and let the process exit (Render restarts it). Routes never send raw errors.
- Scheduled jobs (cron endpoints) are idempotent: record every send in a log table with a UNIQUE key (customer, reminder type, period), so a repeated or retried call sends nothing twice. Protect the endpoint with a secret header compared with `timingSafeEqual`.

## 5. Money and billing rules

- Money is `DECIMAL(10,2)` in the database. Never use floats for money in calculations.
- Paid or pending balance is never stored. It is always computed from tiffin entries, monthly package fees (`membership_billing_history`) and payments.
- Every tiffin entry stores its own `amount` at the time of entry. Changing a rate must never change old bills.
- Ledger logic lives in one place only: `backend/services/ledger.js`. Every route and job calls it. Do not copy ledger logic or ledger SQL elsewhere.
- Payments are applied to the oldest unpaid month first (FIFO). Extra money becomes advance.
- Dates: store as `DATE`. Compute "today" and month boundaries on the server in IST (Asia/Kolkata).

## 6. Auth and security rules

- Passwords: bcrypt. JWT: 30 days.
- A password change or reset increments `users.token_version`, which invalidates every older JWT. The same applies to "log out everywhere".
- Email OTP: stored hashed in the `otp_challenges` table (never in memory), expires in 10 minutes, resend after 60 seconds, 5 wrong attempts maximum. Add per-email, per-IP and per-day send limits from the start. `otp_challenges` is for email OTP only.
- Phone OTP is handled by Firebase Auth. The backend never generates or stores phone OTPs. It verifies the Firebase ID token (Firebase Admin SDK) and takes the phone number only from the verified token.
- Firebase sends the SMS from the client, so backend rate limits cannot protect it. Protect SMS cost in the Firebase console (allowed regions, quotas, App Check or reCAPTCHA).
- Cashfree secret is stored encrypted (AES-256-GCM). The master key is only in the Render environment.
- Webhooks: verify the signature on the raw body with `timingSafeEqual`, match order id, mess and amount against `payment_orders`, and make processing idempotent (one payment is recorded once, enforced by a UNIQUE key).
- The repo is public. Secrets come only from `process.env`, with no fallback or default values in code. No real user data anywhere in the repo (seed data, tests, screenshots, logs).
- Never commit `.env`, keys or secrets. Never print secrets or OTPs in logs.
- `helmet` and rate limiting are on from the first endpoint, not added later.
- At startup, validate every required environment variable with `zod`. If one is missing or malformed, log its name (never its value) and exit. The server never runs half-configured and never falls back to a default secret.
- Public auth routes (login, OTP send, forgot password) give the same response and take about the same time for known and unknown accounts (for an unknown email run a dummy bcrypt compare). Never reveal whether an email or phone is registered.
- `.gitignore` covers `.env*`, private keys and certificates (`*.pem`, `*.key`, `*.crt`), service-account JSON files and database dumps before the first code commit. Migration SQL files are committed; dumps and backups are not.

## 7. Frontend rules

- The frontend trusts only the server (`GET /auth/me`) for who the user is and what role they have. `localStorage` holds only the JWT and nothing else: no role, customer id, mess id or profile data, and none of them is used for access decisions.
- Use one shared `api.js` wrapper for all requests. Do not monkey-patch `window.fetch`.
- `api.js` checks `res.ok` and returns `{ ok, data, error }`. Every screen shows errors the same way. Success is decided by the HTTP status or an `ok` field, never by searching the message text, and a failed request is never shown as success.
- Every button that changes data is disabled while its request is open (add, approve, reject, book, pay, delete, save).
- No inline `onclick=` attributes. Use `addEventListener`.
- No inline `<script>` blocks either. Send a strict Content-Security-Policy header from Cloudflare Pages (`_headers` file) that allows only our own scripts and the few third-party hosts we need. The API base URL lives in one config file, not in each page.
- Prefer `textContent`. If `innerHTML` is unavoidable, escape every dynamic value.
- Service worker uses a versioned cache from day one. Keep one version constant, do not bump `?v=` by hand in every HTML file.
- `site.webmanifest` matches the dark theme (`theme_color` and `background_color` `#0a0a0a`), sets `start_url` and `scope`, and has icons with purpose `any` as well as `maskable`. Keep favicons and icons small.
- Logout calls the server to bump `token_version`, unsubscribes the device from push, and then clears the JWT. A shared phone must not keep receiving the previous user's notifications.
- Dates travel as `YYYY-MM-DD` strings. The server decides what "today" and "this month" are (IST). The browser never passes a date string through `new Date()` for display; format the string directly. The device clock and timezone are never used for billing dates.

## 8. Testing

- The backend must run locally with a gitignored `.env` pointing to a separate dev database, never the production one.
- Required tests: tenant isolation (user of mess A gets 403 on mess B for every endpoint) and the ledger (FIFO, advance, rate change).
- A task is not done until its test steps pass.

## 9. Never do

- Do not edit files outside the task.
- Do not rewrite or "clean up" working code that is not part of the task.
- Do not add a library without saying why.
- Do not change the schema without saying so and giving the migration SQL.
- Do not invent features that are not in `docs/SPEC.md`.
- `docs/SPEC.md` must contain every schema item the rules above rely on (`users.token_version`, `voided_at`, `voided_by`, `audit_log`). If a rule here needs something SPEC.md lacks, add it to SPEC.md first, then build.
