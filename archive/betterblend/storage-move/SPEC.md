# Spec: betterblend / storage-move (LYS-428 · Phase 3 of LYS-421)

- Linear issue: https://linear.app/lysten/issue/LYS-428
- Repo: ~/code/betterblend/platform · worktree root is your cwd · tier: A
- Routing: T3 (Opus) — live storage copy across two Supabase projects

## Task

Copy every object in the `documents` storage bucket from **franchise-hub** (source, `muszfnqanwigcmkcefyw`) to **betterblend-platform** (target, `herahfrfgdstijhduaqf`), preserving each object's exact path. The platform `documents` bucket already exists (private) and is empty. This is additive; the franchise-hub bucket is **read-only source**.

**Hard boundaries:** no deletes on franchise-hub; no changes to users or any project settings (Phase 6); no DDL; no app code. If you can't fetch keys or list objects, STOP and report.

## Credentials — fetch at runtime via the PAT (never echo/commit them)

`$SUPABASE_ACCESS_TOKEN` is in your environment. Fetch each project's **service-role** key with:
```
curl -s -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "https://api.supabase.com/v1/projects/<REF>/api-keys?reveal=true" \
  | jq -r '.[] | select(.name=="service_role") | .api_key'
```
for `<REF>` = `muszfnqanwigcmkcefyw` (FH) and `herahfrfgdstijhduaqf` (platform). Keep them in shell vars only. Storage base URLs: `https://<REF>.supabase.co`.

## Method (curl streaming, one temp file at a time)

1. **Authoritative object list** — query FH's `storage.objects` via the Management API (`https://api.supabase.com/v1/projects/muszfnqanwigcmkcefyw/database/query`, Bearer PAT):
   `select name, (metadata->>'size')::bigint as size, coalesce(metadata->>'mimetype','application/octet-stream') as mimetype from storage.objects where bucket_id='documents' order by name;`
   → **949** rows. If the count isn't 949, STOP (list is wrong).
2. **Per object** (loop; a temp file reused per iteration, so disk stays tiny):
   - Download from FH: `curl -s -o "$TMP" -w '%{http_code}' -H "Authorization: Bearer $FH_SERVICE" "https://muszfnqanwigcmkcefyw.supabase.co/storage/v1/object/documents/<URL-ENCODED-name>"`. Service-role bypasses RLS. **URL-encode the object path** (the `/` separators stay literal; encode spaces and special chars per segment).
   - Verify the downloaded size equals the expected size from the list (mismatch → record + STOP).
   - Upload to platform: `curl -s -X POST -H "Authorization: Bearer $PLATFORM_SERVICE" -H "Content-Type: <mimetype>" -H "x-upsert: true" --data-binary @"$TMP" "https://herahfrfgdstijhduaqf.supabase.co/storage/v1/object/documents/<same URL-ENCODED-name>"`. Check the HTTP status (200/201 = ok; anything else → record the failure).
   - Idempotent: `x-upsert: true` makes re-runs overwrite, so the job is resumable.
   - Progress: log every ~100 objects so a stall is visible.
   (A Node script with `@supabase/supabase-js` is an acceptable alternative, but note the worktree has no `node_modules` unless you `pnpm install` — curl needs nothing.)

## Reconcile (the green bar)

Query platform's `storage.objects` (via the platform Management API):
- `select count(*), coalesce(sum((metadata->>'size')::bigint),0) from storage.objects where bucket_id='documents';` → must be **949** objects and **1967306273** bytes exactly.
- **Path integrity:** `select count(*) from storage.objects where bucket_id='documents' and array_length(string_to_array(name,'/'),1) < 3;` → 0 (all keep the nested `org/folder/...` path).
- **Spot-check 3 files byte-for-byte:** download the same object from FH and platform, compare `wc -c` (size) and `shasum` (hash) — must be identical.

## Definition of done

- [ ] All 949 objects uploaded to platform `documents`, paths preserved, mimetypes set.
- [ ] Reconcile: **949 objects / 1,967,306,273 bytes**; path-integrity check = 0; 3 spot-checked files hash-identical.
- [ ] Any object that failed to copy is listed explicitly in SUMMARY (count of failures must be 0 to pass; if any failed after one retry, announce `gates-failed`).
- [ ] `.agent/SUMMARY.md`: object count, total bytes, mimetype handling, spot-check hashes, any skips/failures.
- [ ] STOP. No FH deletes, no user/project changes, no merge/deploy. When done: `~/code/agent-workflow/phase2-kit/bin/announce-done.sh betterblend/storage-move finished` (or `gates-failed`).

## Constraints

- Single pass; conservative calls recorded in SUMMARY; no questions.
- Stream one file at a time (download → verify size → upload → next); do not accumulate 1.83 GiB on disk. Clean up the single temp file at the end.
- Never echo or commit the service-role keys. Save any run script to the worktree with keys read from env/vars, not literals.
- If a download returns a non-2xx or a size mismatch, STOP after one retry and report — do not upload corrupt/short objects.
