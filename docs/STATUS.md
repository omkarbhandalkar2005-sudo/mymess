# STATUS — mymess (messs.online)

Last updated: 28 Dec 2026
Rules live in `AGENTS.md`. Design lives in `docs/SPEC.md`. This file is progress only.

## Project

Multi-mess platform at messs.online. New repo (`mymess`, public) and a new database. The old site (mymes.online, repo `omkarbhandalkar2005-sudo/my_mess`) keeps running and is used only as a reference.


## Milestones

- [x] M0: audit of the old site (`my_mess`), `docs/AUDIT.md` created
- [x] M1: schema, Supabase Auth, phone OTP through the SMS hook, profiles
- [x] M2: mess, join, approval (2 test messes with separate data), closed on dev
- [x] M3: menu, booking, tiffin (full day flow works), closed on dev
- [ ] M4: ledger, manual payment (tests pass, 2-3 real customers checked)
- [ ] M5: Cashfree direct (one sandbox payment recorded exactly once)
- [ ] M6a: push notifications and reminders
- [ ] M6b: admin panel and legal pages (ready to go live)

## Done

- Blueprint written (14 Dec 2026)
- `messs.online` bought and active on Cloudflare
- `messs.online` authenticated in Brevo, sender `noreply@messs.online` verified
- Public GitHub repo `mymess` created; `AGENTS.md`, `docs/STATUS.md` and `.gitignore` pushed (19 Dec 2026)
- M0: backend and frontend audit in `docs/AUDIT.md`, closed (19 Dec 2026)
- Audit rules added to `AGENTS.md` and `.gitignore` extended (20 Dec 2026)

## Now

**M2 (mess, join, approval) is closed (27 Dec 2026, on dev).** Migrations `010`-`018` and the mess, plan, publish, lookup and join routes are applied and live-checked on mymess-dev. Two published test messes ("Live check A" and "Live check B") are isolated from each other (`node scripts/check-m2-isolation.js`). M1 and M2 are not launch-ready: see Pre-launch gates.

**M3 (menu, booking, tiffin) has started.** Decision A (menu) is made, see `docs/SPEC.md`. `019_menu.sql` is applied and verified on mymess-dev (`02f78b5`). Menu routes (Task 2) are live-checked on mymess-dev and pushed (`ac02cd2`). `020_tiffin.sql` (Task 3) is applied and verified on mymess-dev (`9f2c02e`). Tiffin entry routes (Task 4) are live-checked on mymess-dev and pushed (`681239e`). The owner's member list (Task 5: `021_member_reads.sql` and its route) is applied, verified, live-checked (`MEMBERS CHECK PASSED`) and pushed (`130f87e`). `022_booking.sql` (`8d79d2c`) is live on mymess-dev. Booking routes and `cancelledAt` on tiffin entries are live-checked on mymess-dev (`BOOKINGS CHECK PASSED`) and pushed (`5ef9bad`). Extras DB layer (`023_extras.sql`) is applied and verified on mymess-dev (`VERIFY 023 PASSED`, 85 checks) and pushed (`c71cc86`). Listing and reversing extra charges (`024_extra_charge_reads_and_reversals.sql`) is applied and verified on mymess-dev (`VERIFY 024 PASSED`, 86 checks) and pushed (`4aae927`). Extras routes are live-checked on mymess-dev (`EXTRAS CHECK PASSED`) and pushed (`e162a7a`). All M3 migrations (`019`-`024`) and routes are live on mymess-dev. **M3 is closed on dev** (`node scripts/check-m3-dayflow.js` passed on mymess-dev at `1f7b640`).

**M4 (ledger, balances, manual payments) has started.** Task 1 (`025_money_core.sql`: automatic FIFO allocation and payment voids) is live on mymess-dev (`5d2052b`): `VERIFY 025 PASSED` (26 checks), `VERIFY 024 PASSED` (86 checks) and `verify_dev.sql` (11 negative checks). Task 2 (`026_manual_payments.sql`: record and void a manual payment) is live on mymess-dev (`a2c4796`): `VERIFY 026 PASSED` (83 checks), `VERIFY 025 PASSED` (26), `VERIFY 024 PASSED` (86) and `verify_dev.sql` (11 negative checks). Task 3 (`027_money_reads.sql`: balance, dues, ledger and payment reads) is written and passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev.

## Next

1. Apply `027` to mymess-dev, run `verify_027.sql`, `verify_026.sql`, `verify_025.sql`, `verify_024.sql` and `verify_dev.sql`. Then `028` (tiffin reversal and monthly billing).
2. `app_backend` still has no table write grant except `user_profiles.display_name`; writes go through definer functions, each with its own migration and verify script.
3. When write grants are added: BEFORE triggers run before the RLS `WITH CHECK`, so the backend must authorize the target mess and user first; a guard error can otherwise reveal facts about another tenant.

## Known future items

Not built yet. None of them is part of the M3 closing check.

- Correct or cancel a tiffin entry that has no booking (a direct record). It needs a compensating record, never an update or delete.
- M4 plan: `026` manual payments, `027` balance, dues and history reads, `028` tiffin reversal and monthly billing (IST month, never bill the joining month twice, one charge per subscription and month, ascending membership id), then routes, `services/ledger.js`, tests and `check-ledger.js`.
- M4 accepted rules (28 Dec 2026): method cash, UPI, bank or other; date received not in the future and at most 90 days back (IST); maximum Rs 1,00,000; left members and archived messes can still settle; advance refunds are a later task; the owner compares 2-3 real customers' figures using test logins and no real phone numbers.
- Before launch: the database tier must not pause (monthly billing runs inside it).
- Find a mess by name or QR code (only the exact code works).
- Revised-offer and owner-override flows (ADR-006): approval is refused after a price increase.
- Delete a menu entry; date-wise menu overrides are out of scope.
- Launch gates: see the next section. M4 does not remove them.

## Pre-launch gates

- [ ] Real DLT SMS provider adapter (production refuses the fake provider).
- [ ] `webhook-id` dedupe: today a signed hook request can be replayed within 5 minutes.
- [ ] Verify the phone-change flow through the Send SMS Hook.
- [ ] Decide the 5-attempt OTP limit (Open question 6).
- [ ] Register the hook in Supabase and test one real OTP end to end (not done in M1).
- [ ] On Render, verify `TRUST_PROXY` so that rate limits see the real client IP.

## Open questions (undecided, do not assume a default)

1. Owner price-override duration (Monthly-Fixed: first billing cycle vs full membership; Per-Tiffin: fixed days/entries vs until changed).
2. Mid-month plan change policy (allowed or not, how the month is split).
3. Decided (27 Dec 2026): extras have one flat price in V1, see `docs/SPEC.md`.
4. Customer exit with non-zero balance / leftover advance reconciliation (how to stop future Monthly-Fixed renewals for unpaid inactive customers, and refund/advance return policy).
5. Ownership recovery proof criteria.
6. OTP verify attempts: accept the Supabase per-IP limit, or find another way to enforce 5 attempts (decide before public launch).

## Decisions

- Repo is public, named `mymess`. No secrets and no real user data in it.
- M1 (25 Dec 2026): zero cost, with test phone numbers and an SMS provider adapter. API routes use a least-privilege `app_backend` role.
- Workflow (25 Dec 2026): Claude writes and tests one .patch, Gemini reviews it, the user applies, tests, commits and pushes with a PowerShell block. One session, one task. Details in `AGENTS.md` section 10.
- All code changes arrive as one patch. Test steps come before each commit.
- Backend runs locally with a gitignored `.env` and a separate dev database.
- V2 architecture (24 Dec 2026): Supabase Auth and Supabase PostgreSQL (`ap-south-1`); relationship-based access; details in `docs/SPEC.md` (ADR-001 to ADR-006).
- Plans (25 Dec 2026, decision A): at most one draft revision (`published_at IS NULL`) per plan. A second one is refused with `MM005` (`014`).
- Tiffin and booking (27 Dec 2026): details in `docs/SPEC.md`.
- Money and tiffin records are immutable. Corrections use compensating entries. `audit_events` is append-only.
- Email through Brevo, hosting on Cloudflare Pages and Render, payments through Cashfree direct (M5).
- Mid-month leave (20 Dec 2026): for a monthly-fixed plan the owner decides that month's fee each time. The server stores it frozen and writes an audit event.
- Mid-month join (updated 24 Dec 2026): monthly fee × days remaining (including the approval day) ÷ days in that month, rounded half-up to the nearest paise, computed in IST and stored frozen.
- A customer cannot normally leave with an outstanding balance.
- Customers join by request (20 Dec 2026): an owner cannot add customers. There are no unclaimed customer rows and no claim flow. The customer verifies their own phone.
- Finding a mess (20 Dec 2026): each mess gets a unique code and a QR. A customer searches by name or code, or scans the QR.
- One account can be a customer of several messes, with a separate membership and balance in each.
- No data from the old site (20 Dec 2026): mymes.online keeps running unchanged, the new platform starts with an empty database, and no migration script is needed.
- Plans: monthly-fixed or per-tiffin, priced by each owner. One plan per join request. A membership can hold several subscriptions whose meal slots do not overlap.
- Monthly-fixed: tiffin entries are recorded but not priced. Extras are billed on top. A day without a tiffin never reduces the fee.
- Per-tiffin: every entry stores its own amount. Extras are billed on top. A day without a tiffin has no charge.
- M6 is split (20 Dec 2026): M6a is push notifications and reminders, M6b is admin panel and legal pages. Legal pages may be pulled forward if the payment gateway needs them.

## Known issues

- `016` needs a confirmed owner email, and there is no screen or route to add one yet. On mymess-dev it is set by hand for a test owner.
- A customer can find a mess only by its exact code. Search by name and the QR code are not built.
- Join request rate limits are in memory, per instance, like the other limits.
- The revised-offer and owner-override flows (ADR-006) are not built: `015` refuses approval after a price increase.

The problems of the old site are listed in `docs/AUDIT.md` (25 backend findings M1-M25, 15 frontend findings F1-F15). They are the checklist for v2.

## Session log

- 2026-12-14: blueprint written. Nothing else started.
- 2026-12-19: project folder, git repo and public GitHub repo `mymess` created, docs pushed. Old repo cloned read-only to `C:\my_mess_old`. M0 session (a) done: backend audit in `docs/AUDIT.md` (25 findings). Next: session (b), frontend audit.
- 2026-12-19: M0 session (b) done: frontend audit added to `docs/AUDIT.md` (15 findings, F1-F15). M0 closed. Next: add the rules from `docs/AUDIT.md` section 6 to `AGENTS.md`.
- 2026-12-20: audit rules (13) added to `AGENTS.md` and `.gitignore` extended; `docs/AUDIT.md` section 6 is fully applied. Next: decide the five open questions one at a time, then write `docs/SPEC.md`.
- 2026-12-24: docs aligned to the V2 Supabase PostgreSQL architecture (`docs/SPEC.md` created, `AGENTS.md` and `docs/STATUS.md` updated). Next: Task 2, migrations 001–008.
- 2026-12-25: M1 Session 4 done: backend skeleton (env validation, helmet, CORS allowlist, rate limit, errors, GET /health); 3/3 tests and local health check passed. Next: Session 5.
- 2026-12-25: M1 Session 5 done: database layer as `app_backend` (session pooler, TLS with CA check, `withUserContext`); unit tests and live dev check passed. Review fix: errors on checked-out clients no longer crash the server.
- 2026-12-25: M1 Session 6 done: auth middleware (ES256 via JWKS, issuer, audience, expiry, UUID `sub`), tested with local keys. Not mounted on any route and not yet tried with a real Supabase token. Next: Session 7.
- 2026-12-25: M1 Session 7 done: GET /auth/me and display_name update; 18/18 tests and live A vs B check on mymess-dev passed. Next: Session 8.
- 2026-12-25: M1 Session 8 done: Send SMS Hook (signature and replay window check, provider adapter, fake provider refused in production); 28/28 tests and dev DB check passed. Not yet registered in Supabase. Before a real provider: add the adapter, dedupe webhook-id, verify the phone-change flow. Next: Session 9.
- 2026-12-25: M1 Session 9 done: end-to-end negative tests (`backend/test/m1-negative.test.js`), no runtime code changed; 35/35 tests and dev DB check passed. M1 closed. Next: M2.
- 2026-12-25: M2 Task 1: `010_definer_guards.sql` and `tests/verify_010.sql` written (guards are SECURITY DEFINER with tenant-scoped lookups). Passed on local PostgreSQL 16 with Supabase-like stubs, together with verify_dev and verify_009. NOT yet applied to mymess-dev.
- 2026-12-25: `010_definer_guards.sql` applied to mymess-dev. verify_010 (10 rejections), verify_009 (13) and verify_dev (11 and the positive flow) all ended with PASSED (rolled back).
- 2026-12-25: M2 Task 2 Part 1: `011_create_mess.sql` and `tests/verify_011.sql` written; passed on local PostgreSQL 16 with a two-connection concurrency check. NOT yet applied to mymess-dev. Part 2: `POST /messes` and `GET /messes/mine`.
- 2026-12-25: `011_create_mess.sql` applied to mymess-dev. verify_011 (14 checks), verify_010 (10), verify_009 (13) and verify_dev (11 and the positive flow) all ended with PASSED (rolled back).
- 2026-12-25: M2 Task 2 Part 2: `POST /messes` and `GET /messes/mine` (`backend/modules/messes/`). `POST` answers 201 for a first call and for a replay, and a replay returns the first response. 409: `mess_limit_reached`, `idempotency_key_conflict`. Create limit: 10 per 10 minutes per user (in memory, per instance). 47/47 tests passed on local PostgreSQL 16; the 5 database tests are skipped without a local `TEST_DATABASE_URL`. Live check on mymess-dev passed (`node scripts/check-messes.js`).
- 2026-12-25: M2 Task 3 Part 1: `012_plans_api.sql` applied to mymess-dev (`9c95b4e`). verify_012 (34 checks), verify_011 (14), verify_010 (10), verify_009 (13) and verify_dev (11 and the positive flow) all ended with PASSED (rolled back).
- 2026-12-25: M2 Task 3 Part 2: plan create, publish and list (`backend/modules/plans/`). 61/61 tests passed on local PostgreSQL 16; the 8 database tests are skipped without a local `TEST_DATABASE_URL`. Live check on mymess-dev (`node scripts/check-plans.js`) passed before this commit. Plan price cap: Rs 1,00,000 (10,000,000 paise). Next: Task 3b.
- 2026-12-25: `check-plans.js` also sends 5 parallel creates with one fixed key and expects one plan. Passed on mymess-dev before this commit.
- 2026-12-25: M2 Task 3b Part 1: `013_plan_revisions_api.sql` and `tests/verify_013.sql` written (edit a draft, add a new draft revision; MM004 = already published). Passed on local PostgreSQL 16 with Supabase-like stubs. NOT yet applied to mymess-dev. Next: apply and verify, then Part 2 (routes).
- 2026-12-25: `013_plan_revisions_api.sql` applied to mymess-dev (`aa3f332`). verify_013 (39 checks) ended with PASSED (rolled back). Next: Task 3b Part 2 (routes).
- 2026-12-25: `014_single_draft_per_plan.sql` and `tests/verify_014.sql` written (partial unique index, `MM005`). verify_010, verify_012 and verify_013 adjusted for the one-draft rule. All verify scripts passed on local PostgreSQL 16. NOT yet applied to mymess-dev.
- 2026-12-25: `014_single_draft_per_plan.sql` applied to mymess-dev (`0696334`). verify_014 (10 checks), verify_013 (39), verify_012 (34) and verify_010 (10 forbidden statements) ended with PASSED (rolled back).
- 2026-12-25: M2 Task 3b Part 2: `PATCH /messes/:messId/plans/:planId/revisions/:revisionId` and `POST /messes/:messId/plans/:planId/revisions`. 409: `revision_already_published`, `plan_has_draft_revision`, `idempotency_key_conflict`, `mess_archived`. Tested on local PostgreSQL 16 with stubs. Live check on mymess-dev (`node scripts/check-plans.js`) passed before this commit.
- 2026-12-26: M2 Join & Approval Part 1: `015_join_and_approval.sql` and `tests/verify_015.sql` written (`app.request_join`, `app.approve_join_request`, `app.reject_join_request`). verify_015 (58 checks) and all earlier verify scripts passed on local PostgreSQL 16 with stubs, plus two-session race checks. NOT yet applied to mymess-dev.
- 2026-12-26: `015_join_and_approval.sql` applied to mymess-dev (`f6c0a07`). verify_015 (58 checks) and verify_010 (10 forbidden statements) ended with PASSED (rolled back). Next: publish mess, then Join & Approval Part 2.
- 2026-12-26: `016_publish_mess.sql` and `tests/verify_016.sql` written (`app.publish_mess`, confirmed owner email read from `auth.users`, `MM013`). verify_016 (25 checks) and all earlier verify scripts passed on local PostgreSQL 16 with stubs, plus two-session checks. NOT yet applied to mymess-dev.
- 2026-12-26: `016_publish_mess.sql` applied to mymess-dev (`e372da8`). verify_016 (25 checks) ended with PASSED (rolled back). Next: publish route.
- 2026-12-26: M2 publish route: `POST /messes/:messId/publish` (`backend/modules/messes/`). Needs a verified token and one `Idempotency-Key`; no body. 200 `{ id, code, name, status, publishedAt }`. 404 `not_found` (unknown or not your mess), 409 `mess_archived`, `email_not_confirmed`. Limit: 30 per 10 minutes per user (in memory, per instance). Unit and database tests passed on local PostgreSQL 16 with stubs. Live check on mymess-dev (`node scripts/check-publish.js`) passed before this commit.
- 2026-12-26: M2 Join & Approval Part 2 Step A: `017_join_request_reads.sql` and `tests/verify_017.sql` written (`app.list_mess_join_requests`, `app.list_my_join_requests`; no table grant). The owner sees the customer's display name only, no phone or email. A pending request past its expiry reads as `expired`. Pages of 1-100, newest first. verify_017 (37 checks) and all earlier verify scripts passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev.
- 2026-12-26: `017_join_request_reads.sql` applied to mymess-dev (`fafd4e4`). verify_017 (37 checks) ended with PASSED (rolled back). Next: join request routes.
- 2026-12-26: M2 Join & Approval Part 2 Step B: join request routes (`backend/modules/joins/`). Customer: `POST /join-requests` `{ messCode, planRevisionId }` and `GET /join-requests/mine`. Owner: `GET /messes/:messId/join-requests` and `POST .../:requestId/approve` or `/reject` (no body). Writes need one `Idempotency-Key`. Lists take `limit` (1-100, default 20) and `before` (last id of the previous page); the owner list also takes `status`. 409: `own_mess`, `plan_not_available`, `meal_slots_overlap`, `join_request_pending`, `request_already_decided`, `request_expired`, `mess_archived`, `mess_not_published`, `idempotency_key_conflict`. Limits per user per 10 minutes: 10 join requests, 30 approve and reject together. No migration. Unit and database tests passed on local PostgreSQL 16 with stubs. The live check (`node scripts/check-joins.js`) must pass on mymess-dev before the commit; it leaves a permanent dev membership and charge for test user B.
- 2026-12-27: M2 Customer Mess Lookup Part 1: `018_mess_lookup.sql` and `tests/verify_018.sql` written (`app.lookup_mess(code)`, read only, no table grant). It returns the mess id, code and name, and each active plan's highest published revision. Unknown, draft and archived codes all give `P0002`. verify_018 (22 checks) and all earlier verify scripts passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev.
- 2026-12-27: `018_mess_lookup.sql` applied to mymess-dev (`f210ae6`). verify_018 (22 checks) ended with PASSED (rolled back). Next: the lookup route.
- 2026-12-27: M2 Customer Mess Lookup Part 2: `GET /messes/lookup/:code` (`backend/modules/lookup/`). Needs a verified token. 200 `{ id, code, name, plans: [{ id, name, planRevisionId, planType, pricePaise, mealSlots }] }`. 404 `not_found` (unknown, draft or archived), 400 `bad_request`. Limit: 20 per 10 minutes per user, wrong codes included (in memory, per instance). Unit and database tests passed on local PostgreSQL 16 with stubs. The live check (`node scripts/check-lookup.js`, read only) must pass on mymess-dev before the commit.
- 2026-12-27: M2 closed on dev. `node scripts/check-m2-isolation.js` passed on mymess-dev: A and B each got the same 404 on 16 attempts against the other mess (reads, plan and revision writes, publish, approve, reject, also with the other mess's ids behind their own mess id), and the owner and customer lists showed no cross-tenant rows, phone, email or user id. It published "Live check B" (permanent) and created no membership or charge. B's confirmed email on mymess-dev was set by hand. Fixed the erased `Type APPROVE` prompt in `check-joins.js`. No migration. Next: M3.
- 2026-12-27: M3 Task 1: `019_menu.sql` and `tests/verify_019.sql` written (weekly menu, `app.set_menu_entry`, `app.list_weekly_menu`; no table grant). verify_019 (41 checks) and all earlier verify scripts passed on local PostgreSQL 16 (UTF8) with stubs, plus a two-session check. NOT yet applied to mymess-dev.
- 2026-12-27: `019_menu.sql` applied to mymess-dev (`02f78b5`). verify_019 (41 checks) ended with PASSED (rolled back).
- 2026-12-27: M3 Task 2: menu routes (`backend/modules/menu/`). Owner: `PUT /messes/:messId/menu/:dayOfWeek/:mealSlot` `{ description, dietaryTag }` (no `Idempotency-Key`: a repeat writes nothing). Owner or active customer: `GET /messes/:messId/menu` returns `{ menu: [...] }`. 404 `not_found` (unknown, not your mess, or a customer writing), 409 `mess_archived`. Write limit: 60 per 10 minutes per user (in memory, per instance). No migration. Unit and database tests passed on local PostgreSQL 16 with stubs. The live check (`node scripts/check-menu.js`) must pass on mymess-dev before the commit; it leaves one permanent menu entry in "Live check A".
- 2026-12-27: M3 Task 2 menu routes: `node scripts/check-menu.js` passed on mymess-dev, pushed (`ac02cd2`).
- 2026-12-27: M3 Task 3 Part 1: `020_tiffin.sql` and `tests/verify_020.sql` written (`app.tiffin_entries`, `app.record_tiffin`, `app.list_tiffin_entries`; no table grant). verify_020 (55 checks) and all earlier verify scripts passed on local PostgreSQL 16 with stubs, plus two-session checks. NOT yet applied to mymess-dev.
- 2026-12-27: `020_tiffin.sql` applied to mymess-dev (`9f2c02e`). verify_020 (55 checks) ended with PASSED (rolled back).
- 2026-12-27: M3 Task 4: tiffin entry routes (`backend/modules/tiffin/`). Owner: `POST /messes/:messId/tiffin-entries` `{ subscriptionId, serviceDate, mealSlot, additional? }` with one `Idempotency-Key`, 201 for a first call and a replay. Owner or active customer (own membership only): `GET /messes/:messId/tiffin-entries`, newest first, with `membershipId`, `from`, `to`, `limit` (1-100, default 20), `before` (last id of the previous page). 404 `not_found`; 409 `idempotency_key_conflict`, `mess_archived`, `service_date_not_allowed`, `tiffin_already_recorded`, `additional_not_allowed`, `first_tiffin_required`, `subscription_not_active`, `meal_slot_not_in_subscription`. Write limit: 300 per 10 minutes per user (in memory, per instance); the global limit of 100 requests a minute per IP still applies. No migration. 131/131 tests passed on local PostgreSQL 16 with stubs. The live check (`node scripts/check-tiffin.js`) must pass on mymess-dev before the commit; after you type RECORD it leaves one permanent unpriced entry per day in "Live check A" and no ledger row.
- 2026-12-27: M3 Task 4: `node scripts/check-tiffin.js` passed on mymess-dev, pushed (`681239e`).
- 2026-12-27: M3 Task 5: `021_member_reads.sql`, `tests/verify_021.sql` and `GET /messes/:messId/members` (`backend/modules/members/`). Active owner only: `{ members: [{ membershipId, displayName, status, joinedAt, subscriptions: [{ subscriptionId, planId, planName, planType, planRevisionId, mealSlots, status, startDate, endDate }] }] }`, newest first, with `status`, `limit` (1-100, default 20) and `before` (last membership id). Only active subscriptions are listed; dates are IST. 404 `not_found`. Passed on local PostgreSQL 16 with stubs. `021` is NOT yet applied to mymess-dev; the live check (`node scripts/check-members.js`, read only) must pass there before the commit.
- 2026-12-27: M3 Task 5: `021` applied to mymess-dev and verified, `node scripts/check-members.js` passed, pushed (`130f87e`).
- 2026-12-27: M3 booking DB layer: `022_booking.sql` and `tests/verify_022.sql` written (`app.bookings`, `app.tiffin_cancellations`, request, approve, reject, cancel and two lists; no table grant). It replaces the `020` entry guard and adds `cancelledAt` to the entry JSON. verify_022 (90 checks), all earlier verify scripts, 140/140 backend tests and two-session race checks passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev. No booking routes yet.
- 2026-12-28: booking routes: customer `POST /messes/:messId/bookings` and `GET .../bookings/mine`; owner `GET .../bookings`, approve and reject; cancel by the customer before the cut-off or by the owner. Tiffin entries now return `cancelledAt`. Limits per user per 10 minutes (in memory, per instance): 60 requests, 300 approve and reject together, 60 cancels. 157/157 tests passed on local PostgreSQL 16 with stubs.
- 2026-12-28: `node scripts/check-bookings.js` passed on mymess-dev (`BOOKINGS CHECK PASSED`), pushed (`5ef9bad`).
- 2026-12-28: M3 extras DB layer: `023_extras.sql` and `tests/verify_023.sql` written (flat price, catalogue, `extra_charge` posting; no table grant). verify_023 (85 checks), all earlier verify scripts, three two-session checks and 157/157 tests passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev.
- 2026-12-28: `023` applied to mymess-dev. verify_023 (85 checks) ended with PASSED (rolled back), pushed (`c71cc86`).
- 2026-12-28: M3 extra charge reads and reversals: `024_extra_charge_reads_and_reversals.sql` and `tests/verify_024.sql` written (`app.list_extra_charges`, `app.reverse_extra_charge`, `MM026`; one index, no table grant). verify_024 (86 checks), all earlier verify scripts, 157/157 tests and two-session checks passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev.
- 2026-12-28: `024` applied to mymess-dev. verify_024 (86 checks) ended with PASSED (rolled back), pushed (`4aae927`).
- 2026-12-28: extras routes (`backend/modules/extras/`). Owner: `POST /messes/:messId/extras` `{ name, pricePaise }` (201), `PATCH .../extras/:extraId` `{ name?, pricePaise?, active? }`, `POST /messes/:messId/extra-charges` `{ membershipId, extraId, quantity, serviceDate?, note? }` (201), `POST .../extra-charges/:ledgerEntryId/reverse` `{ reason }`; writes need one `Idempotency-Key`. Owner or active customer: `GET .../extras` (`limit`, `before`) and `GET .../extra-charges` (`membershipId`, `from`, `to`, `limit`, `before`). 409: `idempotency_key_conflict`, `mess_archived`, `service_date_not_allowed`, `extra_not_available`, `membership_not_active`, `extra_name_taken`, `charge_already_reversed`. Limits per user per 10 minutes (in memory, per instance): 60 catalogue writes, 300 charges, 60 reversals. No migration. 173/173 tests passed on local PostgreSQL 16 with stubs. The live check (`node scripts/check-extras.js`) must pass on mymess-dev before the commit; after you type EXTRAS it leaves a permanent inactive extra and one reversed charge per day for test user B.
- 2026-12-28: extras routes: `check-extras.js` passed on mymess-dev (`EXTRAS CHECK PASSED`), pushed (`e162a7a`).
- 2026-12-28: M3 closing check `backend/scripts/check-m3-dayflow.js` written (no migration, no route change). It compares what A and B read across menu, members, tiffin entries, bookings, extras and extra charges, then tries the M3 routes across both tenants. Every database transaction it makes is rolled back. Rehearsed on local PostgreSQL 16 with a fake auth server, after the real live checks: passed, and every `app` table was unchanged. NOT yet run on mymess-dev.

## Task 2: SQL migrations (001-008) - applied to mymess-dev
- 001-008 applied on 2026-12-25; tests/verify_dev.sql passed (11 negative checks and the positive flow).
- Not yet tested: the plan revision mismatch check (008) and refund event deduplication (005).
- Decided: Monthly-Fixed billing is in advance (1st of month, IST).
- Added ledger_entries.replaces_ledger_entry_id for re-entry after a reversal.
- Extras catalogue has no price column until the dual-pricing question is decided (before M3).
- Pending tests: tenant isolation, concurrency, FIFO, refunds (see tests/README.md).
- 2026-12-28: `check-m3-dayflow.js` passed on mymess-dev (`1f7b640`). M3 closed on dev.
- 2026-12-28: M4 Task 1: `025_money_core.sql` and `tests/verify_025.sql` written (automatic FIFO allocation, `app.payment_voids`; no grant to `app_backend`). `verify_024.sql`, `verify_dev.sql` and one extras database test updated for automatic allocation. All verify scripts, 173/173 backend tests and a two-session check passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev.
- 2026-12-28: `025` applied to mymess-dev (`5d2052b`). verify_025 (26 checks), verify_024 (86 checks) and verify_dev (11 negative checks) ended with PASSED (rolled back).
- 2026-12-28: M4 Task 2: `026_manual_payments.sql` and `tests/verify_026.sql` written (`method`, `ist_received_date` and `note` on `app.payments`; `app.record_manual_payment`, `app.void_payment`; `MM027`, `MM028`; no table grant). verify_026 (83 checks), all earlier verify scripts, 173/173 backend tests and two-session checks passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev. No payment routes yet.
- 2026-12-28: `026` applied to mymess-dev (`a2c4796`). verify_026 (83 checks), verify_025 (26), verify_024 (86) and verify_dev (11 negative checks) ended with PASSED (rolled back).
- 2026-12-28: M4 Task 3: `027_money_reads.sql` and `tests/verify_027.sql` written (`app.get_member_balance`, `app.list_mess_dues`, `app.list_ledger`, `app.list_payments`; two indexes; no table grant). verify_027 (129 checks), all earlier verify scripts and 173/173 backend tests passed on local PostgreSQL 16 with stubs. NOT yet applied to mymess-dev. No money routes yet.
