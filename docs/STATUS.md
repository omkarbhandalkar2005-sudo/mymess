# STATUS — mymess (messs.online)

Last updated: 19 Dec 2026
Rules live in `AGENTS.md`. Design lives in `docs/SPEC.md`. This file is progress only.

## Project

Multi-mess platform at messs.online. New repo (`mymess`, public) and a new database. The old site (mymes.online, repo `omkarbhandalkar2005-sudo/my_mess`) keeps running and is used only as a reference.


## Milestones

- [ ] M0: audit of the old site (`my_mess`), `docs/AUDIT.md` created
- [ ] M1: schema, register, OTP, login (both OTP routes working)
- [ ] M2: mess, join, approval (2 test messes with separate data)
- [ ] M3: menu, booking, tiffin (full day flow works)
- [ ] M4: ledger, manual payment (tests pass, 2-3 real customers checked)
- [ ] M5: Cashfree direct (one sandbox payment recorded exactly once)
- [ ] M6: push, reminders, admin, legal pages (ready to go live)

## Done

- Blueprint written (14 Dec 2026)
- `messs.online` bought and active on Cloudflare
- `messs.online` authenticated in Brevo, sender `noreply@messs.online` verified
- Public GitHub repo `mymess` created; `AGENTS.md`, `docs/STATUS.md` and `.gitignore` pushed (19 Dec 2026)
- M0 session (a): backend audit done, `docs/AUDIT.md` committed (19 Dec 2026)

## Now

**Task: M0 audit of the old site. Read only, no code changes.**

Source: the old repo `omkarbhandalkar2005-sudo/my_mess` (public). The whole repo is audited, in 2 sessions:

- Session (a): backend (`backend/`). DONE, `docs/AUDIT.md` committed (19 Dec 2026)
- Session (b): frontend (`docs/`). NEXT
- The old repo is cloned read-only at `C:\my_mess_old` (outside the project folder). Never edit or commit there.

Output: `docs/AUDIT.md` (started in session (a), finished in session (b)) with

1. A feature list of the old site.
2. The mistakes, each with file and line, what is wrong and why it matters.
3. For each mistake, how v2 will avoid it or upgrade it (point to the rule in `AGENTS.md` where there is one).
4. The files read with line counts. Anything not read is named.

Done when: `docs/AUDIT.md` is committed, every claim in it points to a file and line, and M0 is ticked here.

## Next

1. Create `docs/SPEC.md` from the blueprint, plus these additions: `users.token_version`, `voided_at` and `voided_by` on money and tiffin tables, an `audit_log` table.
2. After audit session (b): add the "No rule yet" and "Add" items of `docs/AUDIT.md` (M8, M9, M13, M16, M22, M24) to `AGENTS.md`, and to `docs/SPEC.md` where the schema is affected. Extend `.gitignore` with key, certificate and dump patterns (M25).
3. M1 tasks, one per session (small and testable). Decide them after the audit.

## Open questions (undecided, decide before the related task)

- Membership leaving: what happens when a customer leaves or an owner removes them, and how the monthly package fee is charged for a mid-month join or leave.
- Unclaimed customers: what happens when the phone is already registered, when two owners add the same phone, and what protects against a wrong phone number.
- Importing the 26 Bhandalkar Mess customers from the old site: when and how.
- M6 is heavy, possibly split into push/reminders and admin/legal pages.
- Monthly package members: whether tiffin entries and extras (chapati, bhakari) are billed on top of the monthly fee. Decide before the ledger task.

## Decisions

- Repo is public, named `mymess`. No secrets and no real user data in it.
- Code comes only from Claude. Antigravity only applies the edits. One session, one task.
- New files are given in full. Existing files use one Find → Replace at a time. Test steps come before each commit.
- Email OTP uses the `otp_challenges` table. Phone OTP is Firebase, the backend verifies the ID token.
- `localStorage` holds only the JWT.
- JWT carries user id and `token_version`. A password reset bumps `users.token_version`.
- Money and tiffin records are never hard-deleted (void them). An audit log is kept.
- Backend runs locally with a gitignored `.env` and a separate dev database.

## Known issues

None yet. The audit (M0) will fill this.

## Session log

- 2026-12-14: blueprint written. Nothing else started.
- 2026-12-19: project folder, git repo and public GitHub repo `mymess` created, docs pushed. Old repo cloned read-only to `C:\my_mess_old`. M0 session (a) done: backend audit in `docs/AUDIT.md` (25 findings). Next: session (b), frontend audit.
