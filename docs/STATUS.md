# STATUS — mymess (messs.online)

Last updated: 20 Dec 2026
Rules live in `AGENTS.md`. Design lives in `docs/SPEC.md`. This file is progress only.

## Project

Multi-mess platform at messs.online. New repo (`mymess`, public) and a new database. The old site (mymes.online, repo `omkarbhandalkar2005-sudo/my_mess`) keeps running and is used only as a reference.


## Milestones

- [x] M0: audit of the old site (`my_mess`), `docs/AUDIT.md` created
- [ ] M1: schema, register, OTP, login (both OTP routes working)
- [ ] M2: mess, join, approval (2 test messes with separate data)
- [ ] M3: menu, booking, tiffin (full day flow works)
- [ ] M4: ledger, manual payment (tests pass, 2-3 real customers checked)
- [ ] M5: Cashfree direct (one sandbox payment recorded exactly once)
- [ ] M6a: push notifications and reminders
- [ ] M6b: admin panel and legal pages (ready to go live)

## Done

- Blueprint written (14 Dec 2026)
- `messs.online` bought and active on Cloudflare
- `messs.online` authenticated in Brevo, sender `noreply@messs.online` verified
- Public GitHub repo `mymess` created; `AGENTS.md`, `docs/STATUS.md` and `.gitignore` pushed (19 Dec 2026)
- M0 session (a): backend audit done, `docs/AUDIT.md` committed (19 Dec 2026)
- M0 session (b): frontend audit done, `docs/AUDIT.md` completed and committed. M0 closed (19 Dec 2026)
- Audit rules added to `AGENTS.md` (sections 4, 6 and 7, 13 new rules) and `.gitignore` extended with key, certificate and dump patterns, committed and pushed (20 Dec 2026)

## Now

**Task: decide the open questions below, one at a time, and record each answer under "Decisions". No code and no `docs/SPEC.md` yet.**

Scope: the two items left under "Open questions" below (advance left over when a customer wants to leave, plan change and extras pricing). Both must be decided before the ledger task, so they do not block `docs/SPEC.md`. Each answer is added under "Decisions" and its question is removed from "Open questions". Done when both are answered, the change is committed and pushed, and this file is updated.

M0 is closed (ticked above). Its original description is kept below as a record.

Source: the old repo `omkarbhandalkar2005-sudo/my_mess` (public). The whole repo is audited, in 2 sessions:

- Session (a): backend (`backend/`). DONE, `docs/AUDIT.md` committed (19 Dec 2026)
- Session (b): frontend (`docs/`). DONE, `docs/AUDIT.md` completed and committed (19 Dec 2026)
- The old repo is cloned read-only at `C:\my_mess_old` (outside the project folder). Never edit or commit there.

Output: `docs/AUDIT.md` (started in session (a), finished in session (b)) with

1. A feature list of the old site.
2. The mistakes, each with file and line, what is wrong and why it matters.
3. For each mistake, how v2 will avoid it or upgrade it (point to the rule in `AGENTS.md` where there is one).
4. The files read with line counts. Anything not read is named.

Done when: `docs/AUDIT.md` is committed, every claim in it points to a file and line, and M0 is ticked here.

## Next

1. Create `docs/SPEC.md` from the blueprint, plus these additions: `users.token_version`, `voided_at` and `voided_by` on money and tiffin tables, an `audit_log` table.
2. Add the schema-affecting items of `docs/AUDIT.md` section 6 to `docs/SPEC.md` (M8 booking status and transitions, M24 reminder log table). Decide the open questions below before the related part of `SPEC.md` is written.
3. M1 tasks, one per session (small and testable). Decide them after the audit.

## Open questions (undecided, decide before the related task)

- Advance left over when a customer wants to leave: there is no write-off or refund entry, and nobody can leave or be removed with a non-zero balance (see Decisions), so a customer who still has an advance cannot reach zero by paying. Still to decide: how an advance is cleared (for example the customer takes more tiffin until it is used up, or leaving is allowed while an advance remains and the owner returns it outside the app).
- Plan change and extras pricing: each owner creates plans for their mess and a customer picks one in the join request (see Decisions). Still to decide: can a customer's plan be changed in the middle of a month (by the customer or the owner, and how is that month split), and do extras keep two prices (taken with a tiffin and taken alone) as on the old site. Decide before the ledger task.

## Decisions

- Repo is public, named `mymess`. No secrets and no real user data in it.
- Code comes only from Claude. Antigravity only applies the edits. One session, one task.
- New files are given in full. Existing files use one Find → Replace at a time. Test steps come before each commit.
- Email OTP uses the `otp_challenges` table. Phone OTP is Firebase, the backend verifies the ID token.
- `localStorage` holds only the JWT.
- JWT carries user id and `token_version`. A password reset bumps `users.token_version`.
- Money and tiffin records are never hard-deleted (void them). An audit log is kept.
- Backend runs locally with a gitignored `.env` and a separate dev database.
- Mid-month leave (20 Dec 2026): when a monthly-package customer leaves mid-month, the owner decides that month's fee each time. The owner enters the amount, the server stores it frozen on the membership billing record and writes an audit log entry.
- Mid-month join (20 Dec 2026): the first month is charged pro-rata by days: monthly fee × days remaining (including the join day) ÷ days in that month, rounded to 2 decimals, computed on the server in IST and stored frozen.
- Leaving needs a zero balance (20 Dec 2026): a customer can leave a mess only when the computed balance (pending and advance) is zero. Schema details (status values, `left_at`) are decided in `docs/SPEC.md`.
- Customers join by request (20 Dec 2026): an owner cannot add customers. A customer finds a mess and sends a join request, and the owner approves or rejects it. There are no unclaimed customer rows and no claim flow. The customer's phone is verified by the customer through Firebase OTP, never typed in by an owner.
- Finding a mess (20 Dec 2026): after a mess is registered it gets a unique code and a QR. A customer finds the mess by searching its name or code, or by scanning the QR, and sends a join request. Code format and permanence are decided in `docs/SPEC.md`.
- One customer, many messes (20 Dec 2026): one customer account (one phone) can be a member of several messes, with a separate membership and a separate balance in each.
- No data from the old site (20 Dec 2026): nothing is imported from mymes.online. The old site keeps running unchanged because the family uses it, and the new platform starts with an empty database. No migration script is needed.
- Plans (20 Dec 2026): each owner creates plans for their mess. There are two kinds: monthly-fixed (for example 3000 a month) and per-tiffin / daily (for example 70 a tiffin). A customer picks one plan when sending the join request, and the owner approves or rejects the request. The plan belongs to the membership, so the same customer can have a different plan in each mess.
- Monthly-fixed plan (20 Dec 2026): the customer sees the fixed monthly amount the owner set. Tiffin entries are recorded the same way as on the old site but are not priced. Extras (chapati, bhakari, etc.) are always billed on top at the owner's rates. A day without a tiffin never reduces the fixed amount.
- Per-tiffin plan (20 Dec 2026): the owner sets a rate for each item. Every tiffin entry stores its own amount at the time of entry. Extras (chapati, bhakari, etc.) are billed on top at the owner's rates. A day without a tiffin has no entry and therefore no charge. Bill = tiffin entries + extras.
- No write-off or refund entries (20 Dec 2026): a customer must pay the whole pending balance before leaving a mess, and an owner cannot remove a customer who has a non-zero balance. The ledger has no adjustment entry that forgives or returns money. How a leftover advance is cleared is still open (see Open questions).
- M6 is split into two milestones (20 Dec 2026): M6a is push notifications and reminders, M6b is admin panel and legal pages. The legal pages are static and may be pulled forward if the payment gateway needs them before M5.

## Known issues

No v2 code exists yet, so there are no v2 issues. The problems of the old site are listed in `docs/AUDIT.md` (25 backend findings M1-M25, 15 frontend findings F1-F15). They are the checklist for v2.

## Session log

- 2026-12-14: blueprint written. Nothing else started.
- 2026-12-19: project folder, git repo and public GitHub repo `mymess` created, docs pushed. Old repo cloned read-only to `C:\my_mess_old`. M0 session (a) done: backend audit in `docs/AUDIT.md` (25 findings). Next: session (b), frontend audit.
- 2026-12-19: M0 session (b) done: frontend audit added to `docs/AUDIT.md` (15 findings, F1-F15). M0 closed. Next: add the rules from `docs/AUDIT.md` section 6 to `AGENTS.md`.
- 2026-12-20: audit rules (13) added to `AGENTS.md` and `.gitignore` extended; `docs/AUDIT.md` section 6 is fully applied. Next: decide the five open questions one at a time, then write `docs/SPEC.md`.
