# Spec: betterblend / library-app-migration (LYS-426 · Phase 4 of LYS-421)

- Linear issue: https://linear.app/lysten/issue/LYS-426
- Repo: ~/code/betterblend/platform · module: apps/hub · tier: A
- Routing: clarity=med blast=high failure-cost=high → T3 (Opus) + Codex review at verify
- Branch: agent/betterblend-library-app-migration

## Task

Repoint the Library app (`apps/hub`) off its old dedicated Supabase project (`franchise-hub`) onto the shared **`betterblend-platform`** project, and make it aware that its data now lives in a dedicated **`library`** Postgres schema while the scoping spine lives in `public`. The target schema is already live on platform (LYS-425 applied it). Data + identity now share one project, so the two-project session bridge is obsolete and comes out. **Code only — you have no DB/cloud credentials, you must not query or migrate any database, and you move no data.** The app won't be fully runtime-testable until the data lands (a later unit); your bar is a correct, gates-green diff that stops at the branch.

## The core change: one project, two schemas → route every table to the right client

Today `apps/hub` has its own client factory in `apps/hub/src/lib/supabase/` (client/server/admin/middleware) pointed at `NEXT_PUBLIC_SUPABASE_*` (franchise-hub), and every `.from('table')` assumes the default `public` schema. After the move:

- **Library tables live in the `library` schema.** Make the primary Library data client schema-aware — pass `{ db: { schema: 'library' } }` to the `@supabase/ssr` `createServerClient`/`createBrowserClient` (and the admin `createClient`). Then existing Library `.from('documents')` etc. resolve to `library.documents` **unchanged**.
- **Spine tables stay in `public`** and must be read through a **separate public-schema client** (default schema). So must the **RPCs**, which live in `public`.

**Routing table — audit EVERY `.from(...)` and `.rpc(...)` in `apps/hub` and send it to the correct client. A mis-route compiles and lints clean but fails at runtime (wrong schema → table/function not found or RLS mismatch) — this is the #1 risk of this task.**

- **`public` client** (default schema): `organizations`, `locations`, `profiles`, `user_roles`, and `.rpc('match_chunks')`, `.rpc('folder_doc_counts')`.
- **`library` client** (`db.schema='library'`): `folders`, `documents`, `document_versions`, `document_acknowledgments`, `document_chunks`, `announcements`, `announcement_reads`, `announcement_comments`, `invitations`, `produce_snapshot`, `audit_logs`, `kb_categories`, `kb_articles`.

Actions that touch both (e.g. read `profiles` then `documents`) need both clients in scope. Recommended: expose two factories from `apps/hub/src/lib/supabase/server.ts` (e.g. `createLibraryServerClient()` + `createPublicServerClient()`), mirror in `client.ts`/`admin.ts`, and update call sites. (Alternatively use `supabase.schema('library').from(...)` per-query — either works; pick one and be consistent. The two-client approach keeps the many Library call sites unchanged and is usually the smaller diff since spine call sites are fewer.)

Known call sites from recon (verify against the actual code — do not treat as exhaustive): spine `.from()` in `apps/hub/src/app/(dashboard)/actions.ts`, `(dashboard)/team/actions.ts`, `lib/auth.ts`, `hooks/useProfile.ts`, `settings/actions.ts`, `auth/bridge/route.ts`. RPCs in `(dashboard)/knowledge-base/chat/route.ts` (`match_chunks`) and `(dashboard)/documents/actions.ts` (`folder_doc_counts`). Library `.from()` across `(dashboard)/{documents,announcements,team,produce,settings}/actions.ts`, `lib/{audit,produce-sync}.ts`, `hooks/*`, and `scripts/*`.

## Also in scope

1. **Repoint env target.** Point the data clients (`client/server/admin/middleware.ts`) + the 3 node scripts (`scripts/{create-user,load-documents,ingest-rag}.mjs`) at the platform project. In `apps/hub/.env.local`, set `NEXT_PUBLIC_SUPABASE_URL`/`NEXT_PUBLIC_SUPABASE_ANON_KEY` to the platform values (already present in the same file as `NEXT_PUBLIC_PLATFORM_SUPABASE_*`). For `SUPABASE_SERVICE_ROLE_KEY`, leave a clearly-marked placeholder like `REPLACE_WITH_PLATFORM_SERVICE_ROLE_KEY` — **do NOT invent a key** — and note in SUMMARY that it + the Vercel env for the `betterblend-library` project must be set at deploy. (You cannot touch Vercel.)
2. **Delete the `/auth/bridge` flow + two-project middleware.** Remove `apps/hub/src/app/auth/bridge/route.ts` and the second-Supabase-client bridge logic in `apps/hub/src/lib/supabase/middleware.ts` + `apps/hub/src/middleware.ts`. Data + identity now share the platform project, so there is no second session to mint: middleware should just refresh the platform session and gate unauthenticated users to the shell login (keep the existing public-path allowances minus `/auth/bridge`). `auth.uid()` now matches `public.profiles.id` directly. Remove any now-dead imports/redirects to `/auth/bridge`.
3. **Realtime:** `apps/hub/src/hooks/useRealtimeAnnouncements.ts` — change the `postgres_changes` `schema:'public'` to `'library'` for the 3 announcement subscriptions.

## Definition of done

- [ ] Every Library `.from()`/`.rpc()` routes to the correct schema client (audit all; list your routing in SUMMARY).
- [ ] `/auth/bridge` + two-project middleware removed; middleware refreshes the platform session and gates correctly; no dangling refs to the bridge.
- [ ] Realtime subscribes on `library`.
- [ ] Env repointed; platform service-role key left as a documented placeholder (not invented).
- [ ] `./gates.sh` passes from the repo root (`pnpm lint` + `pnpm typecheck`). `apps/hub` has no typecheck script (turbo skips it) — do NOT add one.
- [ ] `.agent/SUMMARY.md`: the full spine-vs-library routing decision (which call sites went to which client), what you removed with the bridge, the service-role-key placeholder note, and any assumption made.
- [ ] STOP at the branch. No deploy, no merge, no DB access. When done: `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/library-app-migration finished` (or `gates-failed`).

## Constraints

- Single pass; do not ask questions — make the conservative call, record it in SUMMARY.
- **NO database or cloud access of any kind** — this is a pure code change. Do not run supabase/psql/curl against any project.
- Follow `~/code/betterblend/platform/AGENTS.md` and `apps/hub/CLAUDE.md`. Do NOT instantiate Supabase clients outside the `apps/hub/src/lib/supabase/` factories. Minimal diff; don't touch unrelated files or other apps.
- Do NOT modify `@betterblend/auth` internals unless strictly required to remove the bridge; prefer confining changes to `apps/hub`.
- If gates fail: fix from the output, retry ONCE; if still failing, write the remaining failure to SUMMARY and announce `gates-failed`.

## Canonical examples

- `apps/hub/src/lib/supabase/{client,server,admin,middleware}.ts` — the factories to repoint + split by schema.
- `apps/hub/src/app/auth/bridge/route.ts` + `apps/hub/src/lib/supabase/middleware.ts` — the two-project bridge to remove.
- `apps/hub/src/app/(dashboard)/knowledge-base/chat/route.ts` — `match_chunks` RPC (→ public client).
