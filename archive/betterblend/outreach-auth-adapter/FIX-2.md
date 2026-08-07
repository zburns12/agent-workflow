# Fix request 2 — LYS-412 (from the orchestrator, after the audit pass)

Fix 1 verified clean: 29 unit tests, 16/16 e2e from a wiped database, and my
original reproduction (homing `dev-admin` at Mason) now passes — the fix
generalises rather than just satisfying the new `dev-owner` fixture. Good call
adding a third user instead of mutating `dev-admin`.

An audit pass over the full diff found one more real bug. One line.

## The defect

**`middleware.ts:50` — the matcher's `.svg` exclusion is unanchored, so any path
*containing* `.svg` skips the auth gate entirely.**

```ts
matcher: ['/((?!_next/static|_next/image|favicon.ico|.*\\.svg).*)'],
```

The negative lookahead `.*\.svg` succeeds if `.svg` appears anywhere in the
remaining path, not just at the end. Verified against the compiled regex:

```
/admin/territories/abc       middleware runs
/admin/territories/abc.svg   SKIPPED
/api/campaigns/abc.svg       SKIPPED
/api/blast/x.svg/send        SKIPPED   <- not even a plausible asset path
```

An unauthenticated request to `/api/blast/<id>.svg/send` reaches the route
handler with no session check from middleware.

## Note on where it came from — do not "fix" it beyond this app

Outreach's matcher at `88e4860` did **not** have this clause:

```
'/((?!_next/static|_next/image|favicon.ico).*)'
```

It arrived when you copied Launch's middleware structure, which was the right
thing to do — Launch is the canonical example and the spec told you to imitate
it. `apps/shell` and `apps/launch` both carry the identical bug in production.
**That is being handled in a separate platform ticket. Do not touch
`apps/shell` or `apps/launch` in this branch.**

## What to change

1. Fix the matcher in `apps/outreach/middleware.ts` only. Either anchor it
   (`(?!.*\.svg$)`) or drop the `.svg` clause entirely — `_next/static` already
   covers build assets, and Outreach serves no top-level `.svg` from the app
   route tree that I can find. Pick whichever you can justify; say which and why
   in the commit message.
2. Add a regression test asserting the matcher's behaviour — that a path
   containing `.svg` mid-path is still gated. A unit test over the matcher
   pattern is fine; you do not need a running server. Put it wherever it sits
   most naturally alongside the existing auth tests.
3. Add a short comment at the matcher explaining the anchoring, so the next
   person copying this file does not reintroduce it.
4. Re-run root `./gates.sh` and the full `db:verify`; confirm all 16 checks
   still pass.
5. Update `.agent/SUMMARY.md`.

## Explicitly NOT in scope

- `apps/shell` and `apps/launch` — separate ticket, hands off.
- No refactors, no cleanups, no legacy call-site porting.
- Do not revisit anything else from the audit. Two other findings
  (`requireOrgWideAccess` vs the old `requireAdmin` semantics, and the absence of
  a server-component-callable guard) are real but are being folded into LYS-413
  rather than fixed here. Leave them.
- `db:local` idempotency still stays as-is.

## When done

Commit as `fix(LYS-412): …`, then:

```
~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/outreach-auth-adapter finished
```
