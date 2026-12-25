# AGENTS.md — mymess (messs.online)

Read this file first, then `docs/STATUS.md`, then the relevant part of `docs/SPEC.md`.
This file holds the rules. `docs/STATUS.md` holds the progress.

## 1. What this project is

A multi-mess platform. Many mess owners run their own mess; customers join one or more messes and see tiffin, bookings, bills and payments.
The old single-mess site (mymes.online) keeps running separately. This is a new repo and a new database. Use the old repo only as a reference.

Access is based on relationships, not on one global role:

- `platform_admins`: a separate privileged store.
- `mess_staff`: links a user to a mess. V1 has the `owner` role only.
- `memberships`: the customer relationship with a mess.

The same user can own one mess and be a customer of another.

## 2. Stack

- Frontend: static HTML, CSS, JS (PWA) on Cloudflare Pages. No framework, no build step unless STATUS.md says so.
- Backend: Node.js + Express on Render. Use `async/await`. No callback style.
- Database: Supabase PostgreSQL, `ap-south-1` (Mumbai), a production tier that does not pause, connection pooling.
- Authentication: Supabase Auth, with a custom Send SMS Hook and an Indian DLT-compliant SMS provider.
- Email: Brevo (`noreply@messs.online`) for transactional and verification email.
- Payments: Cashfree direct (M5).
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
- Supabase Auth access tokens live 15 minutes. The token identifies the user only. On every protected request run fresh server-side authorization checks against the database. Never trust a client `mess_id`, a role or `user_metadata`.
- Every query that touches mess data must filter by `mess_id`. A missing `mess_id` filter is a data-leak bug.
- Validate every request body, params and query (use `zod`). Reject unknown or malformed input.
- Wrap any operation that writes to more than one table in a transaction (`BEGIN` / `COMMIT` / `ROLLBACK`).
- Financial and tiffin records are immutable. Never update or delete them. Correct them with compensating records (`charge_reversal`, `allocation_reversals`, `tiffin_charge_correction`). Important changes go into `audit_events`.
- Enable and test RLS as defense in depth. The service-role key is prohibited in normal user-facing API routes.
- Never build SQL by string concatenation. Use parameterized PostgreSQL queries only.
- Do not leak internal errors to the client. Log details on the server, return a short message.
- Every status field has an explicit allowed-transitions table (for example booking: `pending` → `approved` or `rejected`; `approved` → `cancelled`). The server reads the current status and rejects any other change. Cancelling an approved booking reverses its charge, if one exists, in the same transaction.
- Normalise email once, in the `zod` schema (trim, lowercase). Store and look up the validated value, never the raw input. Handle unique violations (`23505`) as a clean 409, not a 500.
- One global error handler and one 404 handler. Log `unhandledRejection` and `uncaughtException` with details and let the process exit (Render restarts it). Routes never send raw errors.
- Scheduled jobs (cron endpoints) are idempotent: record every send in a log table with a UNIQUE key (customer, reminder type, period), so a repeated or retried call sends nothing twice. Protect the endpoint with a secret header compared with `timingSafeEqual`.

## 5. Money and billing rules

- Money is integer paise (`BIGINT`). Never use floating-point money. Intermediate pro-rata math uses PostgreSQL `NUMERIC` or JavaScript `BigInt`.
- Paid or pending balance is never stored. It is always computed from immutable ledger entries, payments and refunds.
- Every `monthly_charge`, `tiffin_charge`, `additional_tiffin_charge`, `tiffin_charge_correction` and `extra_charge` freezes its applicable price snapshot. Changing a rate must never change old bills.
- Ledger logic lives in one place only: `backend/services/ledger.js`, together with the database functions it calls. Do not copy ledger logic or ledger SQL elsewhere.
- Payments are allocated FIFO, strictly within `(mess_id, membership_id)`, oldest unpaid `(created_at, id)` first. Extra money stays as credit.
- Timestamps are stored in UTC. All business dates, billing boundaries and pro-rata calculations use IST (`Asia/Kolkata`).

## 6. Auth and security rules

- Authentication is Supabase Auth. Phone OTP for customers and owners, sent through a custom Send SMS Hook with an Indian DLT-compliant provider.
- Email: optional verified email for customers. Owners need a verified email before the first public publish of a mess.
- `platform_admin`: email, password and mandatory TOTP MFA.
- Configure explicitly: 5-minute OTP expiry, 60-second resend cooldown, maximum 5 verify attempts, per-phone and per-IP rate limits, Cloudflare Turnstile CAPTCHA and a daily SMS spend cap. Verify where each limit is enforced.
- Cashfree secret is stored encrypted (AES-256-GCM). The master key is only in the Render environment.
- Webhooks: verify the signature on the raw body with `timingSafeEqual`, match order id, mess and amount against `payment_orders`, and make processing idempotent (one payment is recorded once, enforced by a UNIQUE key).
- The repo is public. Secrets come only from `process.env`, with no fallback or default values in code. No real user data anywhere in the repo (seed data, tests, screenshots, logs).
- Never commit `.env`, keys or secrets. Never print secrets or OTPs in logs.
- `helmet` and rate limiting are on from the first endpoint, not added later.
- At startup, validate every required environment variable with `zod`. If one is missing or malformed, log its name (never its value) and exit. The server never runs half-configured and never falls back to a default secret.
- Public auth routes (login, OTP send, account recovery) give the same response and take about the same time for known and unknown accounts. Never reveal whether an email or phone is registered.
- `.gitignore` covers `.env*`, private keys and certificates (`*.pem`, `*.key`, `*.crt`), service-account JSON files and database dumps before the first code commit. Migration SQL files are committed; dumps and backups are not.

## 7. Frontend rules

- The frontend trusts only the server (`GET /auth/me`) for who the user is and what they can access. Only the Supabase Auth session is kept in browser storage: no role, customer id, mess id or profile data is used for access decisions.
- Use one shared `api.js` wrapper for all requests. Do not monkey-patch `window.fetch`.
- `api.js` checks `res.ok` and returns `{ ok, data, error }`. Every screen shows errors the same way. Success is decided by the HTTP status or an `ok` field, never by searching the message text, and a failed request is never shown as success.
- Every button that changes data is disabled while its request is open (add, approve, reject, book, pay, delete, save).
- No inline `onclick=` attributes. Use `addEventListener`.
- No inline `<script>` blocks either. Send a strict Content-Security-Policy header from Cloudflare Pages (`_headers` file) that allows only our own scripts and the few third-party hosts we need. The API base URL lives in one config file, not in each page.
- Prefer `textContent`. If `innerHTML` is unavoidable, escape every dynamic value.
- Service worker uses a versioned cache from day one. Keep one version constant, do not bump `?v=` by hand in every HTML file.
- `site.webmanifest` matches the dark theme (`theme_color` and `background_color` `#0a0a0a`), sets `start_url` and `scope`, and has icons with purpose `any` as well as `maskable`. Keep favicons and icons small.
- Sessions are handled by Supabase Auth. Retry a failed token refresh with backoff (hostel networks are weak) and never force logout on a transient network error. Logout ends the session on the server and unsubscribes the device from push. A shared phone must not keep receiving the previous user's notifications.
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
- `docs/SPEC.md` must contain every schema item the rules above rely on (`audit_events` (append-only, nullable `mess_id`, strictly redacted), `charge_reversal`, `allocation_reversals`, `plan_revisions`, `idempotency_records`). If a rule here needs something SPEC.md lacks, add it to SPEC.md first, then build.

## 10. Antigravity and patch workflow

These rules override the delivery steps in section 3 where they differ.

- Roles: Claude writes and tests a single .patch file, Gemini reviews it, Antigravity applies it, tests, updates docs/STATUS.md, commits and pushes. The user does no manual code edits or git commands.
- Patches are in C:\Users\ASUS\Downloads. Reading the patch named in the task is pre-approved. Run git apply --check before git apply.
- Running npm.cmd, git commit and git push is pre-approved. Commit and push only after all checks in the task pass.
- Outside the sandbox, only these two commands are pre-approved, run from C:\mymess\backend: "npm.cmd run test:db" and "npm.cmd run test:me". Run them outside the sandbox from the first attempt.
- If the current patch changes backend/package.json, backend/scripts/check-db.js, backend/scripts/check-me.js or any file they load, ask before running those two commands outside the sandbox.
- test:me needs a visible terminal where the user types the key and test codes.
- If any step fails, do not retry. Stop and show the full output.
- Never read, open, or print backend/.env. Never ask for passwords, keys, tokens or OTP codes in chat.
- Put every shell command on its own line.

