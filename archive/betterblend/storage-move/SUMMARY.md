# SUMMARY — betterblend / storage-move (LYS-428 · Phase 3 of LYS-421)

**Result: PASS — reconciliation green.** All 949 objects in the `documents`
bucket were copied from **franchise-hub** (`muszfnqanwigcmkcefyw`) to
**betterblend-platform** (`herahfrfgdstijhduaqf`), paths and mimetypes
preserved. 0 failures.

## What ran

- Copy script: `.agent/copy.sh` (curl streaming, one temp file reused per
  object: download → verify size → upload with `x-upsert: true` → next).
  Service-role keys fetched at runtime from `$SUPABASE_ACCESS_TOKEN` via the
  Management API `api-keys?reveal=true` endpoint and held in shell vars only —
  never echoed, never written to disk, never committed.
- Authoritative object list came from FH `storage.objects` via the Management
  API (`database/query`), ordered by name → **949 rows** (matched the spec's
  expected count; run aborts if not 949).
- Object paths URL-encoded per segment (`/` kept literal; spaces → `%20`, etc.)
  for both download and upload URLs.

## Reconciliation (the green bar)

| Check | Expected | Actual | Status |
|-------|----------|--------|--------|
| Platform object count | 949 | **949** | ✅ |
| Platform total bytes | 1,967,306,273 | **1,967,306,273** | ✅ |
| Path integrity (objects with < 3 path segments) | 0 | **0** | ✅ |
| FH names missing on platform | 0 | **0** | ✅ |
| Extra names on platform (not in FH) | 0 | **0** | ✅ |
| Mimetype mismatches vs FH | 0 | **0** | ✅ |

All 949 source objects have 5-segment paths (`org/.../v1/<file>`), so the
`< 3` path-integrity floor is comfortably satisfied.

## Spot-check (byte-for-byte, FH vs platform)

Downloaded each object from both projects; compared `wc -c` and `shasum -a 256`.
All 3 **MATCH** (size + hash identical, and equal to the list's expected size):

1. `550e8400-.../v1/2023-11-07 Better Blend Independence KY CheckSet.pdf`
   — 11,616,788 B — `sha256=77b27001ffee3bdf85b2d69fca642111234a671c9326206fc1586d395c9c3711`
2. `550e8400-.../v1/Floor Plan Food Truck copy.PNG`
   — 76,518 B — `sha256=963256ef51fa6e89e16a284adf212a86241eb6e224f2f0f0e6fecc1db228e08c`
3. `550e8400-.../v1/Louisville Concrete2.MOV` (largest object)
   — 52,329,814 B — `sha256=07d8c04d5ce508723cb21a8af99fc5e70757f49d3368795518ebc1d6f1bc25cf`

## Mimetype handling

Each upload's `Content-Type` was set from FH's stored
`metadata->>'mimetype'`, falling back to `application/octet-stream` when null.
Platform's post-copy mimetype distribution is identical to FH's across all 12
distinct types (285 pdf, 204 jpeg, 170 docx, 103 heic, 72 png, 45
octet-stream, 22 svg, 20 quicktime, 20 xlsx, 5 csv, 2 mp4, 1 msword).
Conservative call: the 45 `application/octet-stream` objects were carried over
as-is (that is FH's stored value / the null fallback) rather than re-sniffed —
this task is a faithful copy, not a re-typing.

## Skips / failures

**None.** Loop processed 949, ok=949, fail=0. `failures.log` is empty. No
download was non-2xx and no size mismatch occurred, so the one-retry/STOP path
was never triggered. The single temp file was cleaned up at the end; peak disk
stayed at one object (largest ~52 MB), never accumulating the 1.83 GiB total.

## Boundaries honored

- franchise-hub treated strictly as read-only source — **no deletes**.
- No user or project-setting changes (Phase 6 untouched); no DDL; no app code.
- No merge/deploy. Keys never echoed or committed.

## Conservative calls recorded

- **List source of truth:** used FH `storage.objects` metadata (not a bucket
  `list` API) as the authoritative inventory and size reference, per spec.
- **octet-stream fallback:** preserved FH's stored mimetype verbatim including
  the 45 `application/octet-stream` entries; did not attempt content sniffing.
- **Set-difference verification:** beyond count/bytes, diffed the full FH vs
  platform name sets (0 missing, 0 extra) to prove path-exact 1:1 coverage.
