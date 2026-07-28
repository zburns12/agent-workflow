# Spec: betterblend / data-move (LYS-427 · Phase 2 of LYS-421)

- Linear issue: https://linear.app/lysten/issue/LYS-427
- Repo: ~/code/betterblend/platform · worktree root is your cwd · tier: A
- Routing: T3 (Opus) — intricate live cross-project data copy + identity re-key

## Task

Copy the scoping spine + Library content from **franchise-hub** (source, `muszfnqanwigcmkcefyw`) into **betterblend-platform** (target, `herahfrfgdstijhduaqf`) using `postgres_fdw`, re-keying content attribution to Zach's new platform profile. The platform schema is already live (spine in `public`, Library in `library`). The platform target is currently **empty** (no rows in these tables), so this is additive and reversible by `TRUNCATE`.

**Hard boundaries:**
- **franchise-hub is READ-ONLY.** You only ever SELECT from it (through the foreign tables). Never run INSERT/UPDATE/DELETE/DDL against franchise-hub.
- **No storage** (the 949 document files = Phase 3, a later unit). **No user deletion / project pausing** (Phase 6). **No DDL changes** to the platform schema (LYS-425 owns it). **No app code.**
- If `postgres_fdw` can't be enabled or can't connect to franchise-hub, **STOP and report** — do not improvise another data-move method.

## How you run SQL

All SQL runs on the **platform** project via the Management API:
`POST https://api.supabase.com/v1/projects/herahfrfgdstijhduaqf/database/query`, header `Authorization: Bearer $SUPABASE_ACCESS_TOKEN`, body `{"query":"<sql>"}`. Build the body with `jq` (e.g. `jq -Rs '{query:.}' < file.sql` or `jq -n --arg q "$SQL" '{query:$q}'`) and check each response (`[]` = success; an object with `message`/`error` = failure — stop and report). Save the SQL you run into `platform-migrations/`-style files under the worktree (e.g. `data-move/NN_*.sql`) for the record.

## Credentials (from your environment — never echo or commit them)

- `$SUPABASE_ACCESS_TOKEN` — the platform Management API token.
- The franchise-hub DB password is in the file at `$FH_DB_PW_FILE` (read with `PW=$(cat "$FH_DB_PW_FILE")`). **It contains a `$`** — inject it into the user-mapping DDL with `jq --arg` (never via a double-quoted shell string, which would mangle it).

## Steps

**1. Foreign server → franchise-hub.**
- `create extension if not exists postgres_fdw;`
- `create server fh_src foreign data wrapper postgres_fdw options (host 'aws-1-us-east-1.pooler.supabase.com', port '5432', dbname 'postgres', sslmode 'require');`
- `create user mapping for postgres server fh_src options (user 'postgres.muszfnqanwigcmkcefyw', password '<FH_PW>');` (inject `<FH_PW>` via `jq --arg`)
- `create schema if not exists fh_import; import foreign schema public from server fh_src into fh_import;`
- Sanity: `select count(*) from fh_import.documents;` should return **948** (confirms the link + read work).

**2. Zach's platform profile** (must exist before Library content, which FKs it). Insert from his franchise-hub profile row but keyed to his **platform** auth id, super_admin:
```
insert into public.profiles (id, organization_id, location_id, role, name, email, avatar_url, created_at, disabled_at)
select '080bb4c1-e594-452a-a976-dc34df1345d4', organization_id, location_id, 'super_admin', name, email, avatar_url, created_at, disabled_at
from fh_import.profiles where email = 'zach@lysten.dev';
```
(Introspect `public.profiles` columns first and match them exactly; the source row's `organization_id`/`location_id` are valid once step 3 has run — so **run step 3 before this insert**, or defer the profile insert until after org+locations are copied.)

**3. Spine → `public`** (preserve IDs; org/locations first so the profile + Library FKs resolve):
- `insert into public.organizations (<cols>) select <cols> from fh_import.organizations;` (1 row)
- `insert into public.locations (<cols>) select <cols> from fh_import.locations;` (16 rows)
- then the profile insert from step 2.

**4. Library content → `library`** (FK dependency order; **explicit column lists** — introspect each target table's columns and list them; do NOT `select *`). Re-key exactly these creator columns to Zach's id `080bb4c1-e594-452a-a976-dc34df1345d4`:
- `library.folders` ← `fh_import.folders` (preserve id + parent_folder_id; no creator column). 250 rows.
- `library.documents` ← re-key **`created_by`** → Zach. 948 rows.
- `library.document_versions` ← re-key **`uploaded_by`** → Zach. 949 rows.
- `library.document_chunks` ← as-is (preserve embedding vector, org/folder/document FKs). 591 rows.
- `library.announcements` ← re-key **`created_by`** → Zach. 1 row.
- `library.produce_snapshot` ← as-is. 1 row.

**DROP / do NOT copy** (per ticket — cleaner than re-keying tiny per-user rows): `announcement_reads`, `announcement_comments`, `document_acknowledgments` (0), `audit_logs`, `invitations`, `kb_categories` (0), `kb_articles` (0).

**5. Reconcile** — query the platform counts and assert they match the baseline exactly:
`public.organizations=1, public.locations=16, public.profiles=1, library.folders=250, library.documents=948, library.document_versions=949, library.document_chunks=591, library.announcements=1, library.produce_snapshot=1`. Also run these sample integrity checks:
- Cross-schema FK re-key resolves: `select count(*) from library.documents d join public.profiles p on p.id = d.created_by;` → **948** (all attribution points at Zach).
- Vectors intact: `select count(*) from library.document_chunks where embedding is not null;` → **591**.
- A join used by the app: `select count(*) from library.document_chunks c join library.folders f on f.id=c.folder_id;` → 591.

**6. Clean up the fdw link** (so the franchise-hub password is not left stored on platform): `drop schema fh_import cascade; drop user mapping for postgres server fh_src; drop server fh_src cascade;` (leaving the `postgres_fdw` extension is fine).

## Definition of done

- [ ] All copies applied; reconciliation matches the baseline **exactly** (any mismatch → stop, report the delta, do not "fix" by guessing).
- [ ] Sample integrity checks pass (cross-schema re-key join = 948; embeddings = 591).
- [ ] fdw server + user mapping + staging schema dropped (FH password not persisted on platform).
- [ ] SQL saved under the worktree for the record; `.agent/SUMMARY.md` written: what moved, the re-key, per-table counts vs baseline, the cleanup, and any assumption.
- [ ] STOP. No storage, no franchise-hub writes, no user deletion, no merge/deploy. When done: `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/data-move finished` (or `gates-failed` if reconciliation can't be made to match after one retry).

## Constraints

- Single pass; conservative calls recorded in SUMMARY; no questions.
- Introspect real column lists before every INSERT (schemas must match; explicit columns for the re-keyed tables).
- If a foreign-table read count doesn't match the expected source count, STOP (the link or a filter is wrong) — do not proceed to copy.
- Reversal if anything is off: `truncate` the copied platform tables (they were empty) and re-run. Note this in SUMMARY; don't leave a half-populated state silently.
