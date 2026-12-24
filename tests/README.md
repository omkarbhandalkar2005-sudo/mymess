# Database tests

`verify_dev.sql` is a smoke test for `mymess-dev` only. It rolls everything back.

Still required before M4/M5 (not covered by the smoke test):
- Tenant isolation: every composite FK with a mismatched `mess_id` / `membership_id`.
- Concurrency (two sessions): mess limit for a new owner, double allocation, refund vs allocation.
- FIFO order, advance credit, rate change, corrections, refund status transitions.
- Duplicate provider payment, refund and event IDs.
- Data API: `anon` and `authenticated` cannot read any `app` table.
