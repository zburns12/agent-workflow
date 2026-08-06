# LYS-448 — `apps/hub` (Library) → Next 15 + React 19

Branch: `agent/betterblend-next15-hub-upgrade` · Base: `origin/main` @ `83042b6`

## Result

Gates green, production build green, diff confined to `apps/hub` (+ two doc lines).
**Not verified against a real client session** — see the checklist at the bottom.

| Check | Command | Result |
|---|---|---|
| Lint | `pnpm lint` (via `./gates.sh`) | **pass** |
| Typecheck | `pnpm typecheck` (via `./gates.sh`) | **pass** |
| Production build | `pnpm --filter @betterblend/hub build` | **pass**, exit 0, 17/17 static pages |

No retry was needed — gates and build passed on the first attempt after the migration edits.

## What changed

Seven files. Full diff is ~40 lines of source.

### 1. `apps/hub/package.json` — the dependency bump

| Package | Before | After | Resolves to |
|---|---|---|---|
| `next` | `14.2.35` | `^15.5.16` | 15.5.19 |
| `react` / `react-dom` | `^18` | `^19.0.0` | 19.2.7 |
| `eslint-config-next` | `14.2.35` | `^15.5.16` | 15.5.20 |
| `@types/react` | `^18` | `^19.0.7` | 19.2.17 |
| `@types/react-dom` | `^18` | `^19.0.3` | 19.2.3 |
| `@types/node` | `^20` | `^22.10.7` | 22.19.21 |
| `eslint` | `^8` | `^8.57.1` | 8.57.1 (unchanged install) |

**Every one of these is inside the Next/React set the spec authorised. No dependency
was added, and no other package changed version.** The `eslint` edit is a range
tightening only — the resolved install was already 8.57.1 — done to match
`apps/launch`, which the spec named as the canonical shape.

`^15.5.16` was chosen over a pin so the range matches the caret style the rest of the
monorepo uses, while the floor still closes every advisory (all patched in 15.5.x).
It resolves to 15.5.19 today and cannot cross into Next 16.

### 2. `apps/hub/src/app/(dashboard)/documents/[id]/page.tsx` — async `params`

Client component (`'use client'`) that received `params` as a plain prop. In Next 15 that
prop is a Promise even for client pages, so it now unwraps with React's `use()`. Produced
by the `next-async-request-api` codemod; I stripped the semicolons it introduced so the
new lines match the file's existing no-semicolon style.

### 3. `apps/hub/src/app/no-access/page.tsx` — async `searchParams`

Server component. `searchParams` is now `Promise<{ reason?: string }>` and awaited, and
the component became `async`. Also from the codemod; I restored the original destructured
signature rather than keeping the codemod's `props`-object rewrite, to keep the diff to
the semantic change.

### 4. `apps/hub/tsconfig.json` — one line

`next build` auto-writes `"target": "ES2017"` into the tsconfig on Next 15. I kept it
(otherwise every build dirties the working tree) but reverted the array-expansion
reformat Next applied at the same time, so the diff is a single added line. Confirmed
stable: a second build no longer modifies the file.

### 5. `apps/hub/src/lib/supabase/middleware.ts` — comment only, no code

The existing comment stated Library "is on Next 14" and that this was why the platform
session client is inlined rather than taken from `@betterblend/auth`. This commit
falsifies that sentence, so the comment now says the version-mismatch reason is gone and
that consolidating into the shared helper is a separate change. **No executable line
changed in this file.**

### 6–7. `apps/hub/CLAUDE.md` and `AGENTS.md` — stack lines

Both said hub was Next 14 / React 18. Both now say Next 15 / React 19. These are the two
files the next agent reads first; leaving them wrong is a trap.

## Async request API audit — all nine files, read individually

The spec's grep returns nine files. The codemod modified two. I read the other seven to
confirm they need nothing, rather than trusting the codemod's silence:

| File | Surface | Verdict |
|---|---|---|
| `app/(dashboard)/documents/[id]/page.tsx` | `params` prop, client page | **migrated** — `use(props.params)` |
| `app/no-access/page.tsx` | `searchParams` prop, server page | **migrated** — `await searchParams` |
| `app/invite/[token]/page.tsx` | `useParams()` hook | no change — client hooks are unaffected in 15 |
| `app/(dashboard)/announcements/[id]/page.tsx` | `useParams()` hook | no change — same |
| `app/(dashboard)/documents/page.tsx` | `useSearchParams()` hook | no change — same |
| `app/login/page.tsx` | `useSearchParams()` hook | no change — same, and already inside a `<Suspense>` |
| `lib/email.ts` | — | **false positive**: a local arg named `params`, no Next API |
| `lib/supabase/middleware.ts` | `request.cookies` | no change — `NextRequest.cookies` is still sync in 15 |
| `lib/supabase/server.ts` | `cookies()` | **already correct before this commit** — it awaited `cookies()` already |

Separately confirmed there is no `headers()`, no `draftMode()`, no `generateMetadata`,
no `generateStaticParams`, and no route handler taking `params` anywhere in `apps/hub`.
`cookies()` has exactly one call site in the whole app.

## Caching — every decision, including the ones where I changed nothing

This is the section the spec flags as the likeliest source of an invisible bug, so it
enumerates every relevant site rather than only the ones I edited.

**`fetch` is uncached by default in 15 (was force-cache in 14).** Two `fetch` calls exist:

- `src/lib/produce-sync.ts:135` — server-side, already passes an explicit
  `cache: 'no-store'`. It never relied on the 14 default. **Left exactly as-is; behaviour
  is identical before and after.**
- `src/app/(dashboard)/knowledge-base/page.tsx:112` — a browser `fetch` inside a
  `'use client'` component, and a POST. Next's fetch cache never applied to it in either
  version. **No change.**

**Nothing in `apps/hub` was relying on the Next 14 force-cache default**, so there was no
silent behaviour flip to compensate for. I deliberately did *not* add
`fetchCache = 'default-cache'` anywhere — that would have *introduced* caching the app
never had.

**Route handlers are dynamic by default in 15 (GET was cached in 14).** Two handlers:

- `app/api/produce/sync/route.ts` — GET, but already carries
  `export const dynamic = 'force-dynamic'`. Explicit in both versions. **No change.** This
  is the daily cron; had it been relying on the 14 default it would have been a real bug,
  which is why it is called out here even though it needed nothing.
- `app/(dashboard)/knowledge-base/chat/route.ts` — POST only. POST handlers were never
  cached in 14. **No change.**

**Client Router Cache: `staleTimes.dynamic` defaults to 0 in 15, was 30s in 14.** This is
the one default I am *accepting a change on* rather than pinning back. Under 14,
navigating away from a page and back within 30s reused the cached route segment; under 15
it re-renders. I did **not** add a `staleTimes` block to `next.config.mjs` to restore the
old behaviour, for two reasons: the change moves data in the *fresher* direction, which is
the safe direction for a document library where a stale folder listing is the failure mode
the client has already been bitten by twice; and hub's list pages are client components
that load through server actions in `useEffect`, so they re-fetch on mount regardless —
the practical delta is close to zero. **If navigation feels slower to the client, this is
the knob**, and it is a one-block addition to `next.config.mjs`.

**`revalidatePath`** is used in `settings/actions.ts` and `produce/actions.ts`. Its
semantics are unchanged between 14 and 15. **No change.**

**Static/dynamic rendering did not silently tighten.** All 17 routes still prerender, and
no page moved from dynamic to static. The Next 15 default changes only ever move pages
toward *more* dynamic, so there is no path by which a page became more aggressively cached
than it was on 14.

## `@supabase/ssr` under async cookies — the auth path

Checked from `apps/hub`'s side, per the spec, since a mistake here locks out every user.

- `apps/hub/src/lib/supabase/server.ts` already did `const cookieStore = await cookies()`
  before this commit and passes `getAll`/`setAll` closures over the resolved store. That is
  precisely the Next 15 contract and matches `apps/launch/src/lib/supabase/server.ts`, the
  spec's named reference. On Next 14 the `await` was a harmless no-op on a sync value; on
  15 it is load-bearing. **This file needed no edit and got none.**
- The `setAll` try/catch that swallows writes in a Server Component render is still
  correct, and still depends on middleware doing the actual token rotation.
- `apps/hub/src/lib/supabase/middleware.ts` uses `request.cookies` / `response.cookies`,
  which are synchronous `NextRequest`/`NextResponse` APIs — untouched by the async
  request-API change. The shared-cookie-domain rotation is byte-for-byte unchanged.
- Read `packages/auth`'s `/next` and `/middleware` exports to confirm the contract holds:
  `createServerClientFromCookies` also awaits `cookies()`, and `refreshPlatformSession`
  also uses sync `NextRequest.cookies`. **Both already targeted Next 15** (the package
  devDepends on `next@^15.1.0`). hub's inline copy now matches the same contract on the
  same major.

## Scope boundary — verified, not assumed

- **`apps/outreach` untouched.** Still `next@^14.2.35` / `react@^18.2.0` in its
  `package.json`, still 14.2.35 installed. `git status` reports no change under
  `apps/outreach`. Deferred to LYS-472 as the spec directs.
- **No shared package changed.** `git status` reports no change under `packages/`. No edit
  to `packages/auth` or `packages/ui` was needed or made, so the "stop and write it up"
  escape hatch was never reached.
- **`apps/launch` and `apps/shell` unaffected.** Both were already resolving `next` to
  15.5.19 from their `^15.1.x` ranges before this commit, and still do.
- **Lockfile churn is confined to the `apps/hub` importer block** (lines 34–48) plus the
  transitive snapshots those versions pull. No other workspace importer block moved.
- **`fetchSpineByIds` / `src/lib/spine.ts` untouched.** No codemod or edit went near it, and
  no cross-schema resource embed was introduced anywhere — verified by grep. The LYS-429
  pattern is intact.

## Assumptions and judgement calls beyond the spec

1. **`eslint` range tightened `^8` → `^8.57.1`.** Not strictly required. Done to match
   `apps/launch`'s shape as the spec instructed; resolved version is unchanged, so this
   carries no runtime risk. Flagging it because it is a dependency-line edit outside the
   Next/React set proper.
2. **Kept `"target": "ES2017"` in tsconfig** rather than reverting it. Reverting means
   `next build` rewrites the file on every run, which would leave the tree permanently
   dirty. This is Next 15's own recommendation.
3. **Did not restore Next 14's `staleTimes` behaviour.** Reasoned above; recorded as the
   one accepted default change.
4. **Did not fold hub's inline middleware client into `@betterblend/auth`,** even though
   the Next-version reason for the duplication is now gone. That is a refactor touching the
   auth path; the spec forbids both. Worth a follow-up ticket.
5. **`sharp` (spec assumption 2) confirmed a genuine no-op.** `pnpm why -r sharp` shows a
   single version, `0.34.5`, arriving as an optional dep of `next@15.5.19` — which
   `apps/launch` and `apps/shell` were *already* pulling before this commit. `sharp` does
   not appear in the lockfile diff at all. No `pnpm.overrides` block was added, and none is
   needed. Nothing to reconcile with LYS-446.
6. **Pre-existing lint warning left alone.** `announcement-detail.tsx:93` has a
   `react-hooks/exhaustive-deps` warning. It predates this branch, it is a warning not an
   error, and fixing it would be an unrelated behavioural change to a Tier-A app.
7. **Pre-existing Edge-runtime build notice left alone.** `@supabase/supabase-js` triggers a
   Node-API notice when traced into middleware. Present on 14 as well; informational only.

## Verification checklist — needs a human against a preview deploy

I did not deploy and did not touch a hosted database, per the spec. Gates and the build
cannot see any of the following: **both LYS-429 and LYS-445 passed lint, typecheck, and
build, and were visible only to a real non-privileged user.** Assume the same here.

Sign in as a **`staff`** user (the most-restricted tier — it is the one that exposed both
prior bugs; an `admin` session will mask an RLS or spine-join regression).

**Priority 1 — surfaces this commit changed directly**

1. **`/documents/[id]` — document detail.** *The single highest-risk surface.* Its page
   signature changed from a sync `params` prop to `use(props.params)`. Open a document
   from the list and confirm the detail loads, version history populates, download works,
   acknowledgement records, and version upload works. If `params.id` were resolving wrong,
   every one of these would fail together with an empty or errored panel.
2. **`/no-access?reason=…` — the lockout page.** Its `searchParams` handling changed. Hit
   it with `?reason=noinvite`, `?reason=norole`, `?reason=session`, and with no query
   string at all; each must show its distinct message, and a bare hit must fall back to
   the `noinvite` copy rather than rendering blank.

**Priority 2 — the auth path (blast radius = every user)**

3. **Cross-tool SSO.** Sign in at the platform shell, navigate to Library, confirm no
   redirect loop and no second login prompt. Then reverse it. The shared-domain cookie
   contract is the thing to prove.
4. **Session refresh across an expiry.** Keep a Library tab open past the access-token
   lifetime, then act on it (upload, acknowledge, post). Middleware must rotate the cookie
   without bouncing to login. Middleware was recompiled against Next 15 — this is where a
   cookie regression would surface, and it is invisible on a short session.
5. **Signed-out redirect.** Hit a Library URL with no session; confirm the redirect to the
   shell login carries a correct `returnTo` and lands back on the requested page.

**Priority 3 — the LYS-448 done-list surfaces (unchanged by this diff, but they are the
ones with a track record)**

6. **Document lists and folder counts.** Recursive counts must be non-zero on top-level
   folders. A zero here is the LYS-429 signature.
7. **Folder navigation via `?folder=<id>`,** including browser back. `/documents` reads
   `useSearchParams()` and prerenders as static, so the query string is applied on the
   client — confirm a deep-linked `?folder=` URL opens the right folder on a cold load,
   not the root.
8. **Announcements** — list, detail, comments, read-state, and creator names populated
   (a blank creator name is the LYS-445 signature).
9. **Knowledge Base RAG search.** Ask a question, confirm streaming NDJSON renders and
   citations resolve. It is a POST route handler, unchanged, but it is on the done-list.
10. **Role boundary holds.** As `staff`, confirm only `Store Management Operations` is
    visible and no owner-only folder appears.

**Priority 4 — scheduled**

11. **`/api/produce/sync` cron.** Confirm the next 08:00 UTC run returns 200 and the
    produce matrix updates. Route config is unchanged, but it runs on the new runtime.

## Draft message for the client

> Hi — we've completed a scheduled maintenance upgrade of the Better Blend Library.
>
> The application has been moved onto the current major version of its web framework. This
> closes roughly 28 outstanding security advisories, none of which had a fix available on
> the version the Library was previously running — the upgrade was the only route to
> resolving them.
>
> There are no changes to how the Library works. No feature has been added, removed, or
> redesigned, and no document, folder, announcement, or user permission has been altered.
> Sign-in, your single login across Better Blend tools, and role-based access all behave
> exactly as before.
>
> One small improvement you may notice: pages now refresh their contents slightly more
> eagerly when you navigate between them, so a newly uploaded document or announcement
> shows up a little faster.
>
> The change is going out to a preview environment for verification first and will be
> promoted to the live site once we've confirmed everything checks out. We'll confirm when
> it's live. If anything looks off afterwards, tell us and we can revert quickly.

## Stopping point

Work is committed to `agent/betterblend-next15-hub-upgrade`. Not merged, not pushed to
`main`, not deployed. The client-user verification above is an orchestrator checkpoint and
was deliberately not attempted here.
