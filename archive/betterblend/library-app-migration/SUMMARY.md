# SUMMARY — LYS-426 · Phase 4 of LYS-421 (library-app-migration)

Repoint `apps/hub` (Library) off the old dedicated `franchise-hub` Supabase
project onto the shared **betterblend-platform** project, make it aware its data
now lives in a dedicated **`library`** Postgres schema while the scoping spine +
RPCs stay in **`public`**, delete the two-project `/auth/bridge` session flow,
and move realtime to the `library` schema.

**Pure code change.** No DB/cloud access; no data moved; no supabase/psql/curl
run. Stopped at the branch. `./gates.sh` (pnpm lint + pnpm typecheck) is green.

---

## Approach chosen: single `library`-default client + `.schema('public')` per query

The spec offered two equivalent options. I used the per-query variant, but with
the **`library` schema as the client default** (not `public`):

- The three data-client factories now default to the `library` schema:
  `db: { schema: 'library' }` in `server.ts` (`createServerClient`),
  `client.ts` (`createBrowserClient`), and `admin.ts` (`createClient`).
  → Every existing Library `.from('documents')` / `.from('folders')` / etc.
  resolves to `library.documents` **unchanged** (the bulk of call sites, zero
  edits).
- Spine tables and RPCs (which live in `public`) are routed explicitly per
  query with `.schema('public').from(...)` / `.schema('public').rpc(...)`.

Why this over two named factories: it keeps the many Library call sites
untouched (smallest diff, matching the spec's stated goal), and — critically for
the #1 risk — makes **every** spine/RPC access a visible, greppable
`.schema('public')` at the call site, so the audit surface is exactly the set of
changed lines. It also avoids threading a second client variable through the
functions that touch both schemas (e.g. `inviteUser`, `getDocumentDetail`,
`completeInvite`), and avoids any divergence in cookie/auth handling between two
clients. `@supabase/supabase-js@^2.98` fully supports both `db.schema` and the
per-query `.schema()` override.

Central helper `getCurrentProfile()` (`src/lib/auth.ts`) reads `profiles`, so its
one `.schema('public').from('profiles')` fix covers every caller regardless of
which client they pass in.

---

## Full routing audit — every `.from()` / `.rpc()` in apps/hub

Audited all `.from(...)` and `.rpc(...)` in `src/**` and `scripts/**`.

### Routed to the `public` client (`.schema('public')`) — spine + RPCs
| File | Table / RPC | Sites |
|------|-------------|-------|
| `src/lib/auth.ts` | `profiles` | `getCurrentProfile` |
| `src/hooks/useProfile.ts` | `profiles` (+embeds `organizations`,`locations`) | fetchProfile |
| `src/app/(dashboard)/actions.ts` | `profiles` (×13), `locations` (×2) | all dashboard stat/list actions |
| `src/app/(dashboard)/settings/actions.ts` | `profiles` | `updateMyProfile` |
| `src/app/(dashboard)/announcements/actions.ts` | `profiles` (×2, totalUsers counts) | `getAnnouncements`, `getAnnouncement` |
| `src/app/(dashboard)/team/actions.ts` | `profiles` (×6), `locations` (×3), `organizations` (×1) | getLocations/Members/Users, inviteUser(org), updateUserRole, deactivateUser (×2), createLocation, updateLocation, completeInvite(profile insert on admin client) |
| `src/app/(dashboard)/documents/actions.ts` | `folder_doc_counts` RPC; `profiles` (admin ack view) | `getFolders` (rpc), `getDocumentDetail` |
| `src/app/(dashboard)/knowledge-base/chat/route.ts` | `match_chunks` RPC | POST |
| `scripts/load-documents.mjs` | `profiles` (uploader lookup) | main |
| `scripts/create-user.mjs` | `profiles` | *(default `public` schema — client has no `db.schema` override; only touches `profiles`, so no change needed beyond the env repoint)* |

### Left on the `library` client (default schema)
`folders`, `documents`, `document_versions`, `document_acknowledgments`,
`document_chunks`, `announcements`, `announcement_reads`,
`announcement_comments`, `invitations`, `produce_snapshot`, `audit_logs`.
Files: `(dashboard)/{documents,announcements,team(invitations only),produce}/actions.ts`,
`lib/audit.ts`, `lib/produce-sync.ts` (admin), `scripts/{load-documents,ingest-rag}.mjs`.

Note: **`invitations` is a `library` table** (per the routing table) — all
invitation reads/writes (incl. the admin-client ones in `getInvitationByToken`
and `completeInvite`) stay on the library default. `kb_categories`/`kb_articles`
are in the routing table as `library` but have **no `.from()` call sites** in
the current code.

### Scripts
- `load-documents.mjs`, `ingest-rag.mjs`: client now `db: { schema: 'library' }`
  (they read `folders`/`documents`/`document_versions`/`document_chunks`).
  `load-documents` additionally routes its one `profiles` lookup to `public`.
- `create-user.mjs`: only `profiles` (public) → left on the default schema; a
  clarifying comment was added so it doesn't read as an oversight.
- All three read `NEXT_PUBLIC_SUPABASE_URL` / `SUPABASE_SERVICE_ROLE_KEY` from
  env, so the env repoint (below) points them at the platform project with no
  URL edits.

---

## ⚠️ Runtime prerequisites & the biggest residual risk (cross-schema embeds)

Several Library queries **embed a spine table via a foreign key** (PostgREST
resource embedding), which after the split is a **cross-schema embed**
(`library.*` → `public.*`). These were left as-is (routing the base table is
this task's mandate; refactoring joins into separate round-trips would be a
large, out-of-scope change and is likely unnecessary):

- `documents` → `creator:profiles`, `uploader:profiles` (getDocuments,
  searchDocuments, getDocumentDetail, getDocumentVersionHistory)
- `announcements` → `creator:profiles` (dashboard actions, getAnnouncements,
  getAnnouncement)
- `announcement_comments` → `commenter:profiles` (getAnnouncement, addComment)
- `invitations` → `inviter:profiles`, `organization:organizations`,
  `location:locations` (getInvitations, getInvitationByToken)

**Deploy prerequisites (outside this code change — cannot be done here, no DB/
Vercel access):**
1. **Exposed schemas:** both `public` **and** `library` must be in the platform
   project's PostgREST "Exposed schemas" list (Supabase → Settings → API). This
   is required for *any* library query to work at all, and for the cross-schema
   FK embeds above to resolve. If `library` is not exposed, every `library`
   `.from()` fails; if `public` is not co-exposed, the embeds fail.
2. **Realtime publication:** the `library` announcement tables must be added to
   the realtime publication for the subscriptions to fire (see Realtime below).

These are the primary things to validate once the data lands (LYS-425 applied
the schema; this app is not fully runtime-testable until then).

---

## Bridge removal (`/auth/bridge` + two-project middleware)

- **Deleted** `src/app/auth/bridge/route.ts` (and the now-empty `auth/bridge`,
  `auth` dirs). This removed: the second (franchise-hub) Supabase session mint
  via admin magic-link → `verifyOtp`, and the invitation-based
  auto-provisioning-on-first-login (`provisionFromInvite` /
  `findUserIdByEmail`). Its only import of `createServerClientFromCookies` from
  `@betterblend/auth/next` went with it (no other hub file used it — verified).
- **Rewrote** `src/lib/supabase/middleware.ts`: dropped the second platform
  client + the `/auth/bridge` redirect. It now refreshes the **single platform
  (SSO) session** and gates unauthenticated users straight to the shell login.
  `PUBLIC_PATHS` is now `['/no-access', '/api/produce/sync']` (dropped
  `/auth/bridge`). `src/middleware.ts` (matcher) is unchanged.
- `auth.uid()` now matches `public.profiles.id` directly (one project), so no
  session translation is needed.

**Decision — inline vs `@betterblend/auth/middleware`:** I first delegated to the
package's `refreshPlatformSession(req)`, but that helper is typed against
**Next 15**'s `NextRequest` while hub is on **Next 14**; the two `NextRequest`
types are structurally incompatible (`MapIterator` vs `IterableIterator` cookie
iterators) and it fails `tsc`. So I **inlined** the platform-session refresh in
hub using hub's own `@supabase/ssr`, faithfully mirroring
`createSupabaseServerClient`'s cookie contract — including applying
`NEXT_PUBLIC_COOKIE_DOMAIN` to the rotated session cookies so one login still
carries across every tool's subdomain. This keeps the change confined to
`apps/hub` (per the spec's "don't modify @betterblend/auth internals") and
Next-14-type-safe. Middleware uses `NEXT_PUBLIC_PLATFORM_SUPABASE_URL/ANON_KEY`
(the identity project); the data clients use `NEXT_PUBLIC_SUPABASE_URL/ANON_KEY`
— now the **same** project, so the session cookie name matches and the data
clients read the SSO session.

**Consequence to flag:** the bridge's auto-provisioning from a pending invite on
first Google login is gone. Explicit invite acceptance still works via the
existing `/invite/[token]` flow (`getInvitationByToken` / `completeInvite`).
`/no-access` remains a standalone public page but is no longer reached from
middleware (the bridge was its only referrer). If first-login auto-provisioning
is still desired, it now belongs at the platform layer / a later unit — out of
scope here.

---

## Realtime

`src/hooks/useRealtimeAnnouncements.ts`: all three `postgres_changes`
subscriptions (`announcements`, `announcement_reads`, `announcement_comments`)
changed from `schema: 'public'` → `schema: 'library'`. (These tables must be in
the platform project's realtime publication — see prerequisite #2 above.)

---

## Env repoint & the service-role-key placeholder

- `apps/hub/.env.local` **does not exist in this worktree** (git-ignored, not
  created). So the committable artifact is `apps/hub/.env.example`, which I
  updated to describe the new single-project / two-schema model:
  `NEXT_PUBLIC_SUPABASE_URL` / `NEXT_PUBLIC_SUPABASE_ANON_KEY` now point at the
  **platform** project (same project as `NEXT_PUBLIC_PLATFORM_SUPABASE_*`), and
  `SUPABASE_SERVICE_ROLE_KEY` is left as the documented placeholder
  **`REPLACE_WITH_PLATFORM_SERVICE_ROLE_KEY`** (no key invented). Removed the
  stale "used by the session bridge" note.
- **Must be set at deploy (cannot be done here):**
  - In `apps/hub/.env.local` (local dev): copy the platform project's URL/anon
    key into `NEXT_PUBLIC_SUPABASE_URL` / `NEXT_PUBLIC_SUPABASE_ANON_KEY`, and
    set the real platform **service-role key** in `SUPABASE_SERVICE_ROLE_KEY`.
  - In the **betterblend-library Vercel project**: set the same three vars
    (platform URL, anon key, and the real service-role key). I cannot touch
    Vercel.

---

## Type-safety note (why `client.ts` changed shape)

Setting `db: { schema: 'library' }` makes the browser client's type
`SupabaseClient<…, string, …>` instead of the default `…"public"…`, which broke
the module-level singleton's `let browserClient: SupabaseClient` annotation (and
cascaded into "possibly undefined" errors in every consumer). Fixed by capturing
the client type from a small `makeBrowserClient()` factory
(`let browserClient: ReturnType<typeof makeBrowserClient>`), preserving the
singleton behavior with no explicit `any`. Note: `apps/hub` has no `typecheck`
script so `./gates.sh` does not tsc it — I additionally ran
`tsc --noEmit -p apps/hub/tsconfig.json` directly and it is clean (0 errors).

---

## Assumptions made (conservative calls, no questions asked)

1. **Cross-schema FK embeds left in place**, flagged as the key runtime risk +
   documented the exposed-schemas prerequisite (above). Routing base tables is
   the task; refactoring joins is not, and PostgREST resolves cross-schema FK
   embeds when both schemas are exposed.
2. **Middleware uses the platform-identity env vars** and inlines the session
   refresh (rationale above) rather than importing the Next-15-typed shared
   helper.
3. **`create-user.mjs` left on the default `public` schema** — it only touches
   `profiles`; the env repoint handles the project change.
4. **`.env.example` (not `.env.local`) updated**, since `.env.local` is absent
   from the worktree; operator must set local + Vercel values at deploy.
5. Confined all changes to `apps/hub`; did not modify `@betterblend/auth`
   internals or any other app/package.

---

## Gates

`./gates.sh` from repo root → **lint: pass, typecheck: pass**. (Plus a direct
`tsc --noEmit` on `apps/hub`: clean.)
