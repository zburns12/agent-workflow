# LYS-482 — middleware matcher skips the auth gate for any path containing `.svg`

## What changed

**`apps/shell/middleware.ts`**
- Dropped the `.*\.svg` clause from the matcher entirely (shell has no
  `public/` dir and serves no `.svg` from the route tree, so the clause
  excluded nothing real).
- New matcher: `/((?!_next/static|_next/image|favicon.ico).*)`
- Added a comment explaining the anchoring defect and why there's no `.svg`
  clause at all, modelled on `apps/outreach/middleware.ts`.

**`apps/launch/src/middleware.ts`**
- Replaced the unanchored `.*\.svg` clause with an exactly-pinned one,
  because launch does serve `src/app/icon.svg` at `/icon.svg`.
- New matcher: `/((?!_next/static|_next/image|favicon.ico|icon\.svg$).*)`
- Added the same style of anchoring comment.

**Tests (new, per app):**
- `apps/shell/vitest.config.ts`, `apps/shell/tests/middleware.test.ts`
- `apps/launch/vitest.config.ts`, `apps/launch/tests/middleware.test.ts`
- Both compile `config.matcher[0]` into `new RegExp('^' + pattern + '$')` and
  assert: real routes gate, paths merely containing `.svg` still gate,
  `_next/*` and `favicon.ico` still skip. Launch additionally asserts
  `/icon.svg` skips while `/foo/icon.svg` and `/launch/icon.svg/foo` still
  gate (proving the pin is anchored at both ends, not just a `.svg` suffix
  check).
- Structure and reasoning comments copied from
  `apps/outreach/tests/middleware.test.ts`, adapted to each app's real routes
  (`/dashboard`, `/login`, `/auth/callback` for shell; `/launch/[id]`,
  `/checklists/[id]`, `/403` for launch).

**Vitest setup (new, per app):**
- `vitest.config.ts` — node environment, no jsdom/React plugin (these are
  regex-only tests), `@` alias matched to each app's existing tsconfig path
  alias (shell: app root; launch: `src/`).
- `"test": "vitest run"` added to both `package.json` scripts.
- `vitest@^4.0.18` added as a devDependency in both, pinned to match the copy
  already in the workspace (`apps/outreach/package.json`) so pnpm resolves a
  single version. Ran `pnpm install` at the root to update `pnpm-lock.yaml`
  accordingly — this is the only lockfile change.

## Gate results

- `pnpm --filter @betterblend/shell test` — **13 passed**
- `pnpm --filter @betterblend/launch test` — **14 passed**
- `./gates.sh` (from repo root) — **PASS** (lint, typecheck, outreach-schema)
  - As the spec anticipated, `gates.sh` does not yet run either app's new
    `test` script — that wiring is on `agent/betterblend-gates-run-tests`,
    out of scope here. Verified via the two `pnpm --filter ... test` commands
    above instead.

## New dependency flagged

`vitest@^4.0.18` added as a devDependency to `apps/shell` and `apps/launch`
(no runtime/production dependency changes). Version pinned to match the
existing `apps/outreach` devDependency.

## Assumptions / judgment calls (beyond what the spec already fixed)

The spec pre-decided most open questions (drop-in-shell vs pin-in-launch,
reject `(?!.*\.svg$)`, vitest version/placement) — those were followed as
written and are not repeated here. Only new judgment calls made during
implementation:

- Test case paths were chosen against each app's actual route tree (checked
  via `apps/launch/src/app/**` and `apps/shell/app/**`) rather than reusing
  outreach's admin/API paths verbatim, since neither shell nor launch has
  those routes.
- For launch's anchoring test, added `/foo/icon.svg` and
  `/launch/icon.svg/foo` as explicit "still gated" cases beyond what the spec
  listed, to prove the `icon\.svg$` pin doesn't degrade into a bare suffix
  check (which would ungate any path ending in `/icon.svg`, not just the
  literal top-level one).

## Other unanchored-extension-in-lookahead finding (not fixed — out of scope)

Grepped both apps plus `apps/library` for the `.*\.` inside a matcher
lookahead tell, per the spec's "while you're in there" instruction:

- `apps/library/src/middleware.ts:10` —
  `'/((?!_next/static|_next/image|favicon.ico|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)'`
  This is **not the same defect**: it's anchored with a trailing `$`, so it
  does not suffer the "excludes any path merely containing `.svg`" bug this
  ticket fixes. It does carry the *other* defect the spec explicitly named
  and rejected for launch/shell — `(?!.*\.svg$)`-style suffix matching ungates
  any path that merely *ends* in one of those extensions, including a
  dynamic route segment like `/api/thing/[id]` reached with
  `id = "x.png"`. Per the spec ("Fix only if it is the same defect in the
  same two files; anything else is a finding, not scope" and "Do not modify
  files unrelated to the task"), this was left untouched. Recommend a
  follow-up ticket for `apps/library`.

No other matcher declarations exist in `apps/shell`, `apps/launch`, or
`apps/outreach` beyond the ones already covered by this ticket and PR #11.

## Drafted client-facing message

> We found and closed an auth gap in two of the internal Better Blend tools
> (the main login/launcher app and the Launch store-opener tool). A regex bug
> in the login-check logic meant that any web address containing the letters
> ".svg" anywhere in it — not just actual image files — would skip the login
> check entirely. We've fixed the underlying pattern, added automated tests
> in both apps so this specific class of bug can't silently come back, and
> confirmed the fix doesn't affect any real images the apps serve. No user
> action needed; this is now live on the `agent/betterblend-svg-matcher-auth-bypass`
> branch awaiting review.

(Adjust "now live" language before sending — per the spec this branch is not
merged or deployed; the message above assumes it will be by the time it's
sent.)

## Status

Branch: `agent/betterblend-svg-matcher-auth-bypass`. Not merged, not pushed,
not deployed — stopped at the branch per the spec.
