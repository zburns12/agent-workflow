# SUMMARY — LYS-425 platform target DDL (part of LYS-421)

**Status: FINISHED — dry-run PASSED (fully local Docker).**

## What I authored

Platform target DDL for the LYS-421 consolidation, committed under
`apps/hub/supabase/platform-migrations/` (numbered by apply order), plus
`APPLY-ORDER.md`. It stands up, on `betterblend-platform`, the scoping spine in
`public` and the Library module in a dedicated `library` schema that FKs the
spine — a faithful port of franchise-hub `migrations/001…015`, with Library
objects re-homed into `library` and cross-schema FKs re-qualified.

| File | Purpose | Source folded in |
|------|---------|------------------|
| `001_extensions.sql` | `create extension vector` | 013 |
| `002_spine.sql` | enums + `public.organizations/locations/profiles` (+ `disabled_at`, active partial index); enable RLS | 001, 012 |
| `003_rls_helpers.sql` | `public.get_user_org_id/get_user_role/role_tier`, `search_path`-pinned | 001, 008 |
| `004_spine_policies.sql` | spine SELECT/manage policies | 001 |
| `005_library_schema.sql` | `create schema library` + 13 Library tables (final shapes) + indexes + RLS + API-role grants | 001,003,004,005,007,008,012,013,015 |
| `006_library_policies.sql` | all Library RLS policies (final form) + realtime publication adds | 001,003,004,005,007,008,011,013,015 |
| `007_storage.sql` | `documents` bucket + final storage.objects policies | 002,006,008,010 |
| `008_rpcs.sql` | `match_chunks` (final 013→014) + `folder_doc_counts` (009) | 009,013,014 |

Library tables created: folders, documents, document_versions,
document_acknowledgments, document_chunks, announcements, announcement_reads,
announcement_comments, invitations, kb_categories, kb_articles,
produce_snapshot, audit_logs (13).

## Dry-run method + results

Fully local, throwaway Docker rehearsal — **no cloud access at any point**:

1. `supabase init` + `supabase start` in a scratchpad dir (`project_id=dryrun`),
   its own local Postgres 17.6 stack (pgvector available).
2. Applied all 8 files in order via `psql -v ON_ERROR_STOP=1` — **all exit 0**
   on a clean DB (verified after a `supabase db reset` clean re-apply too).
3. Seeded a minimal fixture inside a single transaction (2 orgs — for a
   meaningful scoping test — 1 location, 2 profiles vs. test `auth.users` rows,
   2 folders, 2 documents, 1 version, 1 `document_chunks` row with a dummy
   1536-dim vector, 1 announcement), ran the checks, then `ROLLBACK` (DB left
   untouched), then `supabase stop`.

Verification outputs (all PASS):

- **(a) FK integrity across `public`↔`library`:** every cross-schema join
  resolved — `docs_valid_org=2, docs_valid_folder=2, docs_valid_creator=2,
  versions_valid_doc=1, chunks_valid_org=1`. Bonus **(a2):** inserting a
  `library.documents` row with a non-existent `public.organizations` id raised
  `foreign_key_violation` → cross-schema FK is genuinely enforced.
- **(b) RLS scoping:** as `authenticated` with JWT `sub` = org1 admin,
  `get_user_org_id()`=org1 / `get_user_role()`=admin, and
  `library.documents` / `library.folders` / `library.announcements` each
  returned **only the org1 row** (org2 rows correctly hidden).
- **(c) `match_chunks`:** returned the org1 sample chunk with `similarity=1.0000`
  for a matching query vector (iterative-scan RPC works under RLS).
- **(d) `folder_doc_counts`:** returned `Org1 Folder = 1`.

## Port decisions / assumptions (conservative calls)

- **Enums in `public`.** `user_role`, `announcement_category` created in
  `public` (they're spine vocabulary; helpers return `user_role`, Library tables
  reference them). Library refs qualified as `public.user_role` etc.
- **Helpers pinned `search_path = public, pg_temp` + `public.profiles`.**
  Because they're invoked from policies on `library.*` tables where the caller's
  search_path may not include `public`; pinning makes `profiles`/enum resolution
  deterministic (spec item 3). `get_user_org_id`/`get_user_role` stay
  `SECURITY DEFINER STABLE`; `role_tier` stays `IMMUTABLE`.
- **Fully-qualified every helper call and table ref in policies/RPCs**
  (`public.get_user_org_id()`, `library.folders`, …) so nothing depends on the
  session search_path — the safest re-qualification of the trickiest storage /
  cross-schema policies (008/010/013/014).
- **Folded all ALTERs into final CREATE shapes**: `documents.folder_id` nullable
  (007), `folders.min_role` (008), `profiles.disabled_at` + partial index (012),
  and only the *surviving* final policies (007 drops of the anon/authenticated
  invitation policies; 011 owner/admin manage split; 010 storage SELECT fix).
- **NEW: API-role grants on the `library` schema** (`005`). Supabase auto-grants
  the `public` schema to `anon/authenticated/service_role`, which is why the
  source migrations never needed GRANTs; a *new* schema does not get this, so
  without `GRANT USAGE ON SCHEMA library` + table privileges an `authenticated`
  request would hit "permission denied for schema library" instead of RLS
  filtering. Added USAGE + `SELECT/INSERT/UPDATE/DELETE` on all tables +
  `ALTER DEFAULT PRIVILEGES`, mirroring Supabase's public-schema grant pattern
  (RLS still gates rows; `service_role` bypasses RLS by design). This is the one
  addition beyond a literal port — required for the re-homed schema to function.
- **`create extension vector` (unqualified, per spec)** lands the extension in
  `public` on a default project; verified `vector`/`vector_cosine_ops`/`<=>`
  resolve from the RPCs. RPCs also pin `search_path = public, library, pg_temp`.
- **Realtime:** replicated 001's `ALTER PUBLICATION supabase_realtime ADD TABLE`
  for announcements/reads/comments, re-pointed at `library.*`.
- **`user_roles` NOT recreated** (already exists on platform, per spec).
- **`audit_logs` placed in `library`** (per spec item 4) with `organization_id`
  → `public.organizations`, `actor_id` → `auth.users` (unchanged).

## Phase-1 project setting (documented, NOT applied here)

For PostgREST to serve `library.*` tables and the `match_chunks` /
`folder_doc_counts` RPCs, the platform project's **Exposed schemas** must include
`library` (final: `public, graphql_public, library`) — a project config flag
applied at Phase 1, not DDL. Documented in `APPLY-ORDER.md`; intentionally not in
any `.sql` file.

## Scope attestation

- Did **NOT** apply anything to the real `betterblend-platform`
  (`herahfrfgdstijhduaqf`) — no cloud access; I have no cloud credentials.
- Did **NOT** touch `franchise-hub` (`muszfnqanwigcmkcefyw`) live — its
  `migrations/*` were read-only source.
- Did **NOT** move any data. The DDL is pure structure/RLS/RPCs; no
  `INSERT ... SELECT` from any source project. The dry-run fixture was synthetic
  and rolled back.
- Did **NOT** apply Phase 1 (orchestrator checkpoint). Stopped at the branch — no
  merge/push/deploy.

## Retry note

No retries needed — the DDL applied clean on first pass (the only mid-run change
was proactively adding the `library` schema GRANTs, made before running the RLS
test, not in response to a failure).
