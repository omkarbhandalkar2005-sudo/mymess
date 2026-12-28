# SPEC — My Mess V2 (messs.online)

Design reference. Rules are in `AGENTS.md`, progress is in `docs/STATUS.md`.
This file describes approved design. Progress is tracked in `docs/STATUS.md`.

## ADR-001: Identity and relationships

- One global `app.user_profiles` row per Supabase Auth user. It is created by a minimal, idempotent `AFTER INSERT` trigger on `auth.users`.
- `app.platform_admins` is a separate privileged store.
- `app.mess_staff` links a user to a mess. V1 has the `owner` role only. Rows carry a soft status and keep history.
- `app.memberships` is the customer relationship. Statuses: `pending`, `active`, `left`, `closed`.
- The same user can own one mess and be a customer of another.
- Accounts are never merged silently. Phone conflicts and recovery need a safe, explicit process.
- Replacing an owner revokes the old owner's access immediately.

## ADR-002: Multiple messes and tenancy

- One owner can have several messes. Default soft limit: 5 active messes, configured in `app.owner_mess_limits`. Archived messes are not counted.
- Mess creation takes a lock that also works for an owner who has no limit row yet.
- Any signed-in user with a profile can create a mess, without admin approval. It starts as `draft`. Drafts count toward the limit. A verified email is not needed to create, only to publish.
- `app_backend` creates a mess only through `app.create_mess(name, idempotency_key)` (`011`, SECURITY DEFINER) and has no direct write grant. The owner comes from `app.user_id`. The function writes the mess, the owner row, an audit event and the idempotency record in one transaction.
- Idempotency is per user, operation `mess.create` and key. The same key with the same trimmed name returns the first response. With another name it fails (`MM001`, HTTP 409).
- An active owner publishes with `app.publish_mess(mess_id, idempotency_key)` (`016`): `draft` → `published`. The first publish needs `auth.users.email_confirmed_at`, read in the database and never from a token claim (`MM013`). There is no unpublish. An archived mess cannot be published (`MM002`).
- Tenants are strictly isolated. V1 has no shared plans, shared analytics or transfers between messes.
- Archive is soft. It closes pending requests (`cancelled`, reason `mess_archived`), stops future renewals and new tiffins, and preserves history.
- SaaS subscription is per mess. Its payment integration is outside V1.

## ADR-003: Owner as customer

- An owner cannot request customer membership in the same `mess_id` they own. This is enforced on the server.
- UI message: "Aap is mess ke owner hain. Owner dashboard use karein."
- An owner can join other messes.
- The schema stays decoupled so that V2 can add staff meal tracking.

## ADR-004: Authentication

- Supabase Auth.
- Customers and owners: phone OTP through a custom Send SMS Hook with an Indian DLT-compliant provider.
- Customers: verified email is optional.
- Owners: a verified email is required before the first public publish of a mess.
- `platform_admin`: email, password and mandatory TOTP MFA.
- Access token lifetime: 15 minutes. Every protected request is also authorized against the database.
- OTP expiry 5 minutes, resend cooldown 60 seconds, maximum 5 verify attempts.
- Per-phone and per-IP rate limits, Cloudflare Turnstile CAPTCHA, daily SMS spend cap.
- How each limit is enforced (Supabase setting, hook or backend) must be verified before the auth task.
- Checked on mymess-dev (25 Dec 2026): OTP expiry 300 s and access token 900 s are Supabase settings; tokens are signed with ES256. Per-IP limits are 30 requests per 5 minutes for OTP requests and for verification. The project SMS limit is 30 per hour, which is not a daily spend cap.
- Not confirmed: the 60 s SMS resend cooldown (an immediate resend was blocked, but no reason was returned).
- Gap: no setting was found for 5 verify attempts per OTP. A backend-only limit would not cover clients calling Supabase Auth directly.
- M1 costs nothing: development uses Supabase Auth test phone numbers. No real SMS is sent.
- The Send SMS Hook verifies the request signature and calls a provider adapter, so that a DLT provider (MSG91 or 2Factor) can be added before public launch without changing auth.
- A fake adapter is allowed in development only. In production the hook fails closed until a real provider is configured. OTPs are never logged.
- Before public launch: real provider, daily SMS spend cap, per-phone and per-IP limits, Turnstile.

## ADR-005: Data platform

- Supabase PostgreSQL in `ap-south-1` (Mumbai), with a production tier that does not pause, and connection pooling.
- Application tables are in the `app` schema. Internal helpers are in a `private` schema that is never exposed.
- RLS is enabled and tested as defense in depth. Backend authorization stays primary.
- API routes connect as `app_backend`, never as `postgres` or with the service-role key.
- `app_backend`: NOSUPERUSER, NOBYPASSRLS, NOCREATEDB, NOCREATEROLE, NOINHERIT. No DDL, DELETE or TRUNCATE. Grants are minimal and added per milestone. Its password is set by hand and never committed.
- Each request runs in one transaction that sets `app.user_id` with `set_config(..., true)` from the verified JWT `sub`. A missing or empty value matches no rows.
- Tenant context (`app.mess_id`) is added in M2, only after a server-side relationship check.
- M1 access: SELECT on own rows of `user_profiles`, `platform_admins`, `mess_staff` and `memberships`; SELECT on `messes` where the user is owner or member; UPDATE of `user_profiles.display_name` on the own row.
- Backups are verified before the production launch.
- Money is integer paise (`BIGINT`). Business dates are in IST (`Asia/Kolkata`). Timestamps are stored in UTC.
- `public_mess_catalog` is a whitelisted, read-only discovery surface for published, non-archived messes.
- A mess has a unique code and QR. Customers find it by name, code or QR. The code is 6 random characters from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789` (no 0, O, 1, I).

## ADR-006: Plans, subscriptions and pricing

### Structure

- Plan types: `monthly_fixed`, `per_tiffin`. Each owner sets their own plans and prices. There are no platform default prices.
- A plan price is from 1 to 10,000,000 paise (Rs 1,00,000). `app.create_plan` (`012`) enforces the cap.
- `plans` → immutable `plan_revisions` → `plan_meal_slots` (`breakfast`, `lunch`, `dinner`).
- A membership can hold several `plan_subscriptions` at once if their meal slots do not overlap.
- `plan_subscription_slots` enforces this with composite foreign keys (including `plan_revision_id`) and a partial unique index on active `(membership_id, meal_slot_id)`.

### Join requests

- One plan per `join_requests` row. Statuses: `pending`, `approved`, `rejected`, `cancelled`, `expired`.
- A request stores the original revision and price. Normal expiry: 7 days.
- Price increase before approval, one of:
  - a revised offer, with a 48-hour acceptance window and explicit customer acceptance; or
  - an individual owner override that does not change the public plan.
- Price decrease: applied automatically, with a notification.
- Deactivating a plan blocks new approvals. It does not end active memberships.
- Only a `published` mess accepts join requests and approvals. A request names the current (highest published) revision of an active plan.
- Transitions (`015`): `pending` → `approved`, `rejected` or `expired` (`cancelled` comes with mess archive). Nothing leaves the other statuses. An expired request is marked `expired` when the customer requests that plan again.
- The membership is created at approval, directly `active`. A later approval reuses it. A rejected request creates none.
- Until the revised-offer and override flows are built, approval is refused after a price increase, or a change of plan type or meal slots.
- A pro-rata share that rounds to 0 paise posts no ledger entry.

### Active members

- Future price changes are recorded in append-only `plan_subscription_price_versions`.
- Monthly-Fixed: from the next billing cycle. Per-Tiffin: for new entries.
- Monthly-Fixed join: pro-rata from the approval day (inclusive, IST), method `daily_prorata`, rounding `half_up` to the nearest paise. Inputs are saved in `charge_details`.
- Mid-month leave: the owner sets the final monthly fee by hand. It is frozen and audited.
- A customer cannot normally leave with an outstanding balance.
- Monthly-Fixed: tiffin entries are recorded but not priced. A day without a tiffin does not reduce the fee.
- Extras come from a separate per-mess list and are billed on top, at the owner's rates.
- Monthly-Fixed billing is in advance, posted on the 1st (IST).
- A reduced final fee on mid-month leave is a reversal of the original charge plus a new frozen monthly_charge linked by replaces_ledger_entry_id. Originals are never updated.

## Ledger and payments

- `ledger_entries` is immutable. Types:
  - `monthly_charge`
  - `tiffin_charge` (at most one base charge per subscription, IST date and slot)
  - `additional_tiffin_charge`
  - `tiffin_charge_correction` (linked by `corrects_ledger_entry_id`)
  - `extra_charge`
  - `charge_reversal` (never targets another `charge_reversal`)
- Separate tables: `payments`, `payment_allocations`, `allocation_reversals`, `payment_refunds`, `payment_refund_events`.
- Balance is always derived. It is never stored.
- Allocation is FIFO within `(mess_id, membership_id)`, oldest unpaid `(created_at, id)` first. Extra money stays as credit.
- Allocation is automatic (`025`): deferred triggers run `private.allocate_credit` at commit of any transaction that adds a charge or payment, or frees credit (allocation reversal, failed refund). The oldest payment with credit is used first.
- A wrong payment is cancelled by one append-only `payment_voids` row (whole amount, reason 1-200 characters). Its allocations are reversed first. A voided payment has no credit. A payment with a pending or succeeded refund cannot be voided. Allowed for a member who left and in an archived mess.
- `payment_refunds`: `(provider, provider_refund_id)` is unique. A pending refund reserves available credit. Accounting statements show only `succeeded` refunds. Money already allocated needs an explicit reversal before it is refunded.
- `payment_refund_events` are deduplicated by provider event ID.
- Lock order: `memberships` → `payments` (ascending) → `ledger_entries` (ascending) → allocations and refunds. A transaction that writes money for several memberships takes them in ascending membership id.
- Payments go through Cashfree direct (M5). Manual recording works without it.
- The one-charge-per-period and one-base-tiffin-per-slot rules apply to original charges. A replacement is allowed only for a reversed charge.

## Manual payments (`026`)

- `app.payments` has `method` (`cash`, `upi`, `bank`, `other`), `ist_received_date` and an optional `note`. They are NULL on rows made before `026`; `record_manual_payment` always sets method and date.
- `app.record_manual_payment(mess, membershipId, amountPaise, method, receivedDate, note, idempotency_key)`: active owner only. Amount 1 to 10,000,000 paise (Rs 1,00,000). `receivedDate` is required: an IST date from 90 days ago to today. The note is trimmed (blank means none), at most 200 characters, one line.
- `app.void_payment(mess, paymentId, reason, idempotency_key)`: active owner only, always the whole payment. The reason is required (1-200 characters, one line). It is stored on `payment_voids`, is not copied into the audit and is not returned. It reverses the payment's allocations, then inserts the void. The freed charges are paid from other credit at commit.
- Both return `paymentId`, `membershipId`, `amountPaise`, `method`, `receivedDate`, `note`, `createdAt`, `voidedAt`. No allocation or balance figures: allocation runs at commit (`027` reads them).
- Allowed for a member who is `active`, `left` or `closed` and in an archived mess. A `pending` membership is `P0002`.
- A replay returns the first response, also after the date has aged past 90 days, and for a record also after a later void.
- FIFO uses the time the payment was recorded (`created_at`), not the date received.
- There is no duplicate detection beyond the idempotency key: a wrong second entry is voided.
- Audit: `payment.recorded` (membership, amount, method, date) and `payment.voided` (membership, amount, reversed allocation amount). Never the note or the reason.
- SQLSTATEs: `28000` no user; `P0002` unknown id, another tenant or wrong role; `22023` bad input; `MM001` idempotency key reused with another request; `MM014` date received not allowed; `MM027` payment already voided; `MM028` payment has a pending or succeeded refund.
- `app_backend` can execute the two functions and has no grant on the tables. There are no routes yet.

## Money reads (`027`)

- Read only. `app_backend` can execute the four functions and has no grant on the tables. There are no routes yet.
- The active owner reads the whole mess, including `left` and `closed` members. A customer with an `active` membership reads only their own; a member who left cannot read (as in `024`). An archived mess can be read. A `pending` membership has no money: it is not listed and is `P0002`.
- `balancePaise` = all ledger amounts - payments not voided + succeeded refunds. Positive: the member owes money. Negative: advance. A charge counts from posting, so an approved future booking counts at once.
- A balance object: `membershipId`, `status`, `balancePaise`, `chargesPaise`, `paymentsPaise`, `refundedPaise`, `pendingRefundPaise`, `unpaidChargesPaise`, `creditPaise` (free to allocate). `balancePaise` = `unpaidChargesPaise` - `creditPaise` - `pendingRefundPaise`.
- `app.get_member_balance(mess, membershipId)`: the owner must name the membership; a customer may pass NULL.
- `app.list_mess_dues(mess, status?, balance?, limit, before)`: owner only. A balance object plus `displayName` per member. `status`: `active`, `left` or `closed`. `balance`: `due` (above 0) or `advance` (below 0). Newest membership first, not largest due, so that pages stay stable. `before` is a `membershipId` of the mess.
- `app.list_ledger(mess, membershipId?, from?, to?, limit, before)`: every entry, reversals included. `from` and `to` filter the IST date of posting (`postedDate`), not the service date. A row: `ledgerEntryId`, `membershipId`, `entryType`, `amountPaise`, `postedDate`, `serviceDate`, `billingPeriod`, `mealSlot`, `extraName` (current name), `quantity`, `unitPricePaise`, `note` (extra charges only), `createdAt`, `reversedAt`, `reversalLedgerEntryId`, `reversesLedgerEntryId`, `correctsLedgerEntryId`. A reversed entry keeps its amount.
- `app.list_payments(mess, membershipId?, limit, before)`: voided payments included. The `026` payment fields (with the note) plus `source`. Newest recorded first.
- `displayName` is added for the owner only. Never phone, email, user id, void reason or reversal reason.
- Lists: newest first by (`created_at`, `id`), pages of 1-100, `before` is the last id of the previous page.
- SQLSTATEs: `28000` no user; `P0002` unknown id, another tenant or wrong role; `22023` bad limit, filter, date range or cursor (also the owner's balance call without a membership).

## Governance

- `audit_events`: append-only, redacted, `mess_id` is null for platform events.
- `idempotency_records`: unique on `(scope_type, scope_id, operation, idempotency_key)`.

## Tiffin entries (`020`, decided 27 Dec 2026)

- One table, `app.tiffin_entries`, for both plan types. Rows are append-only. `app_backend` has no grant on it.
- Monthly-Fixed: an entry is recorded unpriced, with no ledger entry.
- Per-Tiffin: every entry posts one frozen ledger row in the same transaction: `tiffin_charge` for the first entry of a subscription, date and slot, `additional_tiffin_charge` for further ones.
- Price: the `per_tiffin_fee_paise` of the subscription's plan revision. V1 has no separate fast, veg or non-veg rate. `plan_subscription_price_versions` is not read yet; the price change flow must change this.
- Service date (IST): from 7 days ago to today, in the future only through an approved booking (`022`), and not before the subscription's start date.
- Additional tiffin: Per-Tiffin only, only after the first entry, and only when asked for explicitly (`p_additional`), so a repeated tap cannot charge twice.
- Posting needs an active subscription and membership, a slot held by that subscription and a mess that is not archived.
- `app.record_tiffin` (active owner, idempotency key, audit event) and `app.list_tiffin_entries` (active owner: the whole mess; customer with an `active` membership: their own entries only; anyone else gets `P0002`).
- Errors: `MM014` date not allowed, `MM015` already recorded, `MM016` additional on Monthly-Fixed, `MM017` additional without a first entry, `MM018` subscription not active, `MM019` slot not in the subscription.
- An entry is cancelled only through its booking (`022`). Not built: correcting or cancelling an entry that has no booking. It needs a compensating record, never an update or delete.

## Booking (`022`, decided 27 Dec 2026)

- `app.bookings`; `app_backend` has no grant on it. `pending` → `approved` or `rejected`; `approved` → `cancelled`. A trigger enforces this for every writer. A pending booking cannot be withdrawn by the customer.
- Cut-offs (IST): breakfast 21:00 on the previous day, lunch 10:00, dinner 17:00 on the service date. Open strictly before the cut-off, at most 7 IST days ahead.
- One pending or approved booking per membership, date and slot. A rejected or cancelled one does not block a new request.
- `app.request_booking` (customer, own active subscription). `app.approve_booking` and `app.reject_booking` (active owner). `app.cancel_booking` (customer before the cut-off, active owner at any time). All take an idempotency key.
- Approval creates the tiffin entry and, for Per-Tiffin, its `tiffin_charge` in the same transaction, also for a future date. If the owner already recorded that tiffin directly, the booking links to it and nothing new is charged.
- Approval is not limited by the cut-off, but a service date more than 7 days in the past is refused (`MM014`). Reject works on any date.
- The owner can record a tiffin directly, without a booking. A pending booking does not allow a future-dated direct record.
- Cancellation updates nothing financial: the entry gets a row in the append-only `app.tiffin_cancellations`, and its charge a `charge_reversal`. Money already allocated to the charge is first returned to the payment's credit (`allocation_reversals`). Entry lists show `cancelledAt`.
- The next entry of the same subscription, date and slot (booked or recorded directly) carries `replaces_tiffin_entry_id`, and its charge `replaces_ledger_entry_id`. Triggers set both.
- Cancelling a booking does not cancel additional tiffins recorded for that date and slot.
- `app.list_mess_bookings` (active owner; of the customer only the display name) and `app.list_my_bookings` (own bookings of one mess, active membership). Latest service date first, id cursor.
- Errors: `MM014`, `MM015`, `MM018`, `MM019` as in `020`; `MM020` booking window closed; `MM021` date and slot already booked; `MM022` booking not in the required state.

## Reminders

- A reminder log with a unique key (customer, reminder type, period) prevents duplicate sends.

## Extras (`023`)

- Open question 3, decided 27 Dec 2026: V1 has one flat `price_paise` per extra, with or without a tiffin.
- `app.extras.price_paise`: 1 to 10,000,000 paise. It is NULL only for a row made before `023`; such a row cannot be charged and members do not see it until it gets a price. `app_backend` has no grant on the table.
- `app.create_extra` and `app.update_extra` (active owner, idempotency key, audit event; an archived mess is refused). Update changes name, price and/or active status; NULL keeps a value. Two active extras of one mess cannot share a name (case and outer spaces ignored). There is no delete.
- `app.list_extras`: active owner sees all; a customer with an `active` membership sees active, priced ones; anyone else gets `P0002`. Also on an archived mess. Newest first, pages of 1-100, id cursor.
- `app.record_extra_charge` (active owner, idempotency key, audit event) posts one `extra_charge`: quantity 1-100, `unit_price_paise` frozen from the catalogue, amount = quantity x unit price, optional note of up to 200 characters in `ledger_entries.reason`. Service date (IST): 7 days ago to today (default today), not before the member joined. No subscription or tiffin is needed.
- Errors: `MM002` mess archived, `MM014` date not allowed, `MM023` extra inactive or without a price, `MM024` membership not active, `MM025` name already used by an active extra.
- A later price or name change never alters a charge amount. The name is not stored in the ledger, so a list of old charges would show the current name.
- `app.membership_extras` is not used in V1.
- Routes for `023` and `024`: `backend/modules/extras/`.

## Extra charge list and reversal (`024`, decided 28 Dec 2026)

- `app.list_extra_charges(mess, membership?, from?, to?, limit, before)`: active owner sees the whole mess or one membership; a customer with an `active` membership sees only their own (naming another membership is `P0002`); anyone else gets `P0002`. Also on an archived mess.
- `from` and `to` filter the service date. Newest posting first (`created_at`, `id`), pages of 1-100. `before` is a `ledgerEntryId` inside the caller's list, else `22023`.
- A row: `ledgerEntryId`, `membershipId`, `displayName`, `extraId`, `extraName` (the current catalogue name), `quantity`, `unitPricePaise`, `amountPaise`, `serviceDate`, `note`, `createdAt`, `reversedAt`, `reversalLedgerEntryId`. No phone, email or user id. A reversed charge keeps its amount: clients must not show it as live.
- `app.reverse_extra_charge(mess, ledgerEntryId, reason, idempotency_key)`: active owner only, always the whole charge. The reason is required (1-200 characters, one line). It is stored on the `charge_reversal`, is not copied into the audit and is not returned by the list.
- Money allocated to the charge first returns to the payment's credit (`allocation_reversals`). Since `025` it then moves to the oldest unpaid charge automatically.
- Allowed in an archived mess and for a member who is no longer `active`: a billing mistake must stay correctable.
- Any entry that is not an `extra_charge` of this mess is `P0002`. `MM026`: already reversed.
- A replay of `app.record_extra_charge` returns its original response, also after a reversal. The list shows the current state.

## Menu (decision A, 27 Dec 2026)

- A weekly repeating menu: one entry per `(mess_id, day_of_week, meal_slot_id)` in `app.menu_entries`. `day_of_week` is ISO: 1 = Monday, 7 = Sunday.
- An entry is a free-text description (trimmed, 1-500 characters, one line, no control characters) and a dietary tag: `veg`, `non_veg` or `both`.
- Date-wise overrides are not in scope. There is no route or function to delete an entry yet.
- `app.set_menu_entry` (`019`): the active owner creates or replaces one entry, also in a draft mess; an archived mess is refused (`MM002`). Saving the same values again writes nothing. A change writes an audit event without the menu text.
- `app.list_weekly_menu` (`019`): the active owner or a customer with an `active` membership of that mess. Everyone else, and an unknown mess, get `P0002`. An archived mess can still be read by them.
- `app_backend` has no grant on the table.
- The menu text is written by owners: clients must show it with `textContent`, never `innerHTML` (audit F2).

## Migration plan

- Files `001` to `008` in `supabase/migrations/`. Each table ships with its own primary key, foreign keys, composite foreign keys, checks and indexes.
- `008` holds only cross-table triggers and immutability guards.
- `009` adds the `app_backend` role, its grants and RLS policies. Applied migrations are never edited.
- M2 prerequisite, before any write grant to `app_backend`: a new migration converts the `008` guard triggers to SECURITY DEFINER with an empty `search_path` and fully qualified names, and runs REVOKE ALL on them FROM PUBLIC, `anon` and `authenticated`. Otherwise RLS can hide rows from a guard. Definer functions bypass RLS, so each query in them must be scoped to the right tenant.
- `010` is that conversion. `011` adds `app.create_mess`. `015` adds `app.request_join`, `app.approve_join_request` and `app.reject_join_request`. `016` adds `app.publish_mess`. `017` adds `app.list_mess_join_requests` and `app.list_my_join_requests` (read only; no grant on `join_requests`). `018` adds `app.lookup_mess` (read only): a signed-in user gets a published mess by code, with each active plan's highest published revision; unknown, draft and archived codes are all `P0002`. `019` adds `app.menu_entries`, `app.set_menu_entry` and `app.list_weekly_menu`. `020` adds `app.tiffin_entries`, `app.record_tiffin` and `app.list_tiffin_entries`. `021` adds `app.list_mess_members` (read only; no new table grant): the active owner sees each member's display name, membership and active subscriptions, never phone, email or user id. `022` adds `app.bookings`, `app.tiffin_cancellations` and the six booking functions, and changes the `020` entry guard and entry JSON. `023` adds `app.extras.price_paise`, `app.create_extra`, `app.update_extra`, `app.list_extras` and `app.record_extra_charge`. `024` adds `app.list_extra_charges`, `app.reverse_extra_charge` and an index on extra charges (no table grant). `025` adds automatic FIFO allocation and `app.payment_voids` (no grant to `app_backend`). `026` adds three columns on `app.payments`, `app.record_manual_payment` and `app.void_payment` (no table grant). `027` adds `app.get_member_balance`, `app.list_mess_dues`, `app.list_ledger`, `app.list_payments` and two indexes (read only; no table grant).
- Tests live in `tests/`, never in a production migration.

### Fixes required in the DDL task

- `UNIQUE (id, membership_id, mess_id, plan_id)` on `plan_subscriptions`.
- Lock for `owner_mess_limits` that works before the row exists.
- `provider` column on `payment_refunds`, and deduplication on `payment_refund_events`.
- Lifecycle checks: `plan_subscriptions.ended_at`, `memberships.joined_at`, `messes.published_at`.
- Unused columns are NULL on `extra_charge`.
- `charge_reversal` cannot target another `charge_reversal`.

## Not specified yet (do not assume)

Resolve each one before the task that needs it.

- Which events move a membership to `closed`.
- How a wrong monthly charge is re-entered correctly.
- How a wrongly recorded tiffin entry is corrected.
- Notification channel and delivery proof for price changes.
