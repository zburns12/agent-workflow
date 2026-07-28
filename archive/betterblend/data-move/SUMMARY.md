# SUMMARY — LYS-427 / Phase 2 of LYS-421 (data-move)

**Result:** SUCCESS. Spine + Library content copied franchise-hub → betterblend-platform
via `postgres_fdw`, content attribution re-keyed to Zach's platform profile,
reconciliation matches baseline exactly, fdw link dropped. franchise-hub was only ever
read (foreign-table SELECT). No storage moved, no users deleted, no projects paused, no
platform DDL changed.

## What moved (target = platform `herahfrfgdstijhduaqf`, source = franchise-hub `muszfnqanwigcmkcefyw`)

All copies used explicit column lists introspected from the live target (and confirmed to
match the source foreign tables). IDs preserved throughout.

### Spine → `public`
| table | rows | notes |
|---|---|---|
| public.organizations | 1 | as-is |
| public.locations | 16 | as-is |
| public.profiles | 1 | Zach only — re-keyed to platform auth id `080bb4c1-e594-452a-a976-dc34df1345d4`, `role='super_admin'`; org/location/name/email/avatar/created_at/disabled_at from his `zach@lysten.dev` franchise-hub row |

### Library → `library`
| table | rows | re-key |
|---|---|---|
| library.folders | 250 | none (preserved id + parent_folder_id) |
| library.documents | 948 | `created_by` → Zach |
| library.document_versions | 949 | `uploaded_by` → Zach |
| library.document_chunks | 591 | none — embedding vector + org/folder/document FKs preserved |
| library.announcements | 1 | `created_by` → Zach |
| library.produce_snapshot | 1 | none |

**Dropped / not copied** (per ticket): `announcement_reads`, `announcement_comments`,
`document_acknowledgments`, `audit_logs`, `invitations`, `kb_categories`, `kb_articles`.

## Reconciliation vs baseline — ALL MATCH EXACTLY
public.organizations=1, public.locations=16, public.profiles=1, library.folders=250,
library.documents=948, library.document_versions=949, library.document_chunks=591,
library.announcements=1, library.produce_snapshot=1.

Integrity checks (all passed):
- documents ⋈ profiles on created_by = **948** (all attribution points at Zach)
- document_chunks with embedding not null = **591** (vectors intact)
- document_chunks ⋈ folders on folder_id = **591**
- document_versions ⋈ profiles on uploaded_by = **949** (bonus re-key check)
- announcements ⋈ profiles on created_by = **1** (bonus re-key check)

Source foreign-table counts were verified to equal the baseline BEFORE any copy
(organizations 1 / locations 16 / folders 250 / documents 948 / document_versions 949 /
document_chunks 591 / announcements 1 / produce_snapshot 1 / zach profile 1). No mismatch,
so no reversal was needed.

## Cleanup
`drop schema fh_import cascade; drop user mapping for postgres server fh_src; drop server
fh_src cascade;` — verified 0 foreign servers, 0 user mappings, 0 `fh_import` schema
remaining. FH password is NOT persisted on platform. `postgres_fdw` extension left
installed (allowed). User-mapping password was injected via `jq --arg` from
`$FH_DB_PW_FILE`, never echoed or committed; the temp request body was deleted immediately.

## Assumptions / conservative calls
- **pgvector type location (only deviation from the literal spec steps).** `import foreign
  schema public ... into fh_import` failed atomically: franchise-hub types
  `document_chunks.embedding` as `public.vector(1536)`, but on the platform pgvector lives
  in the `extensions` schema, so `public.vector` does not resolve. This was NOT a
  connection failure — the fdw read franchise-hub's remote DDL successfully. Conservative
  fix, still pure postgres_fdw: imported the schema with `EXCEPT (document_chunks)`, then
  hand-declared the single `fh_import.document_chunks` foreign table with the column typed
  as `extensions.vector(1536)`. Same server, same read-only path; no alternate move method.
  Sanity read then returned documents=948 / chunks=591 as expected, and embeddings
  reconciled at 591 non-null.
- `role='super_admin'` inserted as a text literal; auto-cast to the platform's role enum
  succeeded (value exists).
- Each write ran inside a `begin/commit` transaction so any partial failure would roll back
  and leave the target empty (TRUNCATE-equivalent). None failed.

## SQL saved for the record
`data-move/01_fdw_server.sql`, `02_user_mapping.sql` (password redacted),
`03_import_schema.sql`, `04_spine.sql`, `05_library.sql`, `06_reconcile.sql`,
`07_cleanup.sql`, plus the runner `data-move/run_sql.sh`.
