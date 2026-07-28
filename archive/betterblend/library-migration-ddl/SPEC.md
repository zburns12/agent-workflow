# Spec: betterblend / library-migration-ddl (LYS-425 · part of LYS-421)

- Linear issue: https://linear.app/lysten/issue/LYS-425
- Repo: ~/code/betterblend/platform · worktree root is your cwd · tier: A
- Routing: clarity=med blast=high failure-cost=high → T3 (Opus)
- Branch: agent/betterblend-library-migration-ddl

## Task

Author the **platform target DDL** for the LYS-421 database consolidation and prove it on a throwaway dry-run — then STOP. You produce the vetted SQL that a later step applies to the real `betterblend-platform` project. You do NOT apply anything to the real cloud projects, you do NOT move any data, and you do NOT touch `franchise-hub` live at all.

The target: on `betterblend-platform`, the scoping spine lives in `public` and the Library module lives in a dedicated `library` Postgres schema that FKs the spine. Your job is to write the DDL that stands that structure up, faithfully ported from the franchise-hub source migrations, with the Library objects re-homed into `library`.

**Source of truth (read-only, in-repo):** `apps/hub/supabase/migrations/001_initial_schema.sql` … `015_produce_snapshot.sql`. Port their structure exactly; the only transformation is schema placement + re-qualification (below). Do not invent columns.

## What to author (commit as SQL files under `apps/hub/supabase/platform-migrations/`, numbered by apply order)

1. **Extensions:** `create extension if not exists vector;` (platform lacks it; `document_chunks` needs `vector(1536)`).
2. **Spine → `public`:** `organizations`, `locations`, `profiles` exactly as in `001` (profiles.id FK → `auth.users(id)`; org/location FKs). `user_roles` already exists on platform — do NOT recreate it.
3. **RLS helpers:** `get_user_org_id()`, `get_user_role()`, `role_tier()` (from `001`/`008`). They read `profiles` — schema-qualify as `public.profiles` and set a safe `search_path` so they resolve correctly when called by policies on `library` tables.
4. **Library → `library` schema:** `create schema library;` then all Library tables in it: folders, documents, document_versions, document_acknowledgments, document_chunks, announcements, announcement_reads, announcement_comments, invitations, kb_categories, kb_articles, produce_snapshot, audit_logs. Keep every column/constraint from source; repoint cross-schema FKs (e.g. `organization_id → public.organizations(id)`, `created_by → public.profiles(id)`).
5. **Library RLS policies:** re-create every policy from `001/003/005/007/011/012/013/014/015`, re-qualified for `library.*` tables + `public` helpers/spine.
6. **Storage:** `documents` bucket (private) + the storage.objects policies as they finally stand after `002/006/008/010`, re-qualified so subqueries hit `library.folders` and the `public` helpers.
7. **RPCs:** `match_chunks` (final form from `013`→`014`) and `folder_doc_counts` (`009`), with `search_path`/qualification so they work against `library` tables. Note in your report that the platform project's PostgREST **exposed schemas** must include `library` (a project setting, applied at Phase 1 — document it, don't try to flip it here).

## Dry-run (prove it works, throwaway only)

- **Prefer a fully-local rehearsal:** `supabase init` (if needed) + `supabase start` (local Docker Postgres, `vector` available), apply your DDL in order, load a handful of sample rows (1 org, 1 location, 1 profile against a test `auth.users` row, 1 folder, 1 document, 1 version, 1 `document_chunks` row with a dummy 1536-dim vector, 1 announcement), then verify: (a) all FKs hold across `public`↔`library`; (b) an RLS-scoped `SELECT` as an org-member role returns only that org's rows; (c) `match_chunks` returns the sample chunk for a query vector; (d) `folder_doc_counts` returns a count. Then `supabase stop`.
- **If Docker/local is unavailable:** do NOT attempt any cloud access. STOP, write the blocker to `.agent/SUMMARY.md`, and announce `gates-failed` so the orchestrator can supply a dry-run environment. You have NO cloud credentials and must never reach the real `betterblend-platform` (`herahfrfgdstijhduaqf`) or `franchise-hub` (`muszfnqanwigcmkcefyw`) projects.

## Definition of done

- [ ] Numbered SQL files under `apps/hub/supabase/platform-migrations/` implementing 1–7 above, plus an `APPLY-ORDER.md` documenting the exact Phase-1 apply sequence and the "add `library` to exposed schemas" step.
- [ ] Dry-run performed and PASSED (local preferred); capture the verification outputs in SUMMARY.
- [ ] `.agent/SUMMARY.md`: what you authored, dry-run method + results, every port decision/assumption (esp. any RLS/search_path judgment call), and an explicit statement that you did NOT apply to the real platform, did NOT touch franchise-hub live, and did NOT move data.
- [ ] STOP at the branch. No merge/push/deploy. Do NOT apply Phase 1 to the real project (that's an orchestrator checkpoint).
- [ ] When done, run: `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/library-migration-ddl finished` (or `gates-failed` if the dry-run could not be made to pass after one retry).

## Constraints

- Single pass; do not ask questions — make the conservative call, record it in SUMMARY.
- Read the source migrations carefully before writing; match their structure exactly.
- Hard scope: NO data movement, NO writes to franchise-hub, NO DDL against the real platform project — only local Docker or a throwaway preview branch.
- If the dry-run fails: fix and retry ONCE; if still failing, stop and write the failure to SUMMARY.
- You have NO cloud credentials; the entire dry-run is LOCAL (Docker). Never attempt to reach any Supabase cloud project. If you cannot run locally, stop and report (see fallback above).

## Canonical examples

- `apps/hub/supabase/migrations/001_initial_schema.sql` — the spine + base RLS + helpers to port.
- `apps/hub/supabase/migrations/013_rag_chunks.sql` / `014_rag_iterative_scan.sql` — `document_chunks` + `match_chunks` (vector 1536).
- `apps/hub/supabase/migrations/008_folder_access.sql` / `010_fix_storage_select_policy.sql` — storage policies referencing `folders` + helpers (the trickiest re-qualification).
