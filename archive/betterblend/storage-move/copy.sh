#!/usr/bin/env bash
# LYS-428 / Phase 3 of LYS-421 — copy `documents` bucket FH -> platform.
# Keys are fetched at runtime from $SUPABASE_ACCESS_TOKEN and held in shell
# vars ONLY (never echoed, never written to disk). Streams one object at a
# time (download -> verify size -> upload x-upsert) so disk stays tiny.
set -uo pipefail

FH_REF=muszfnqanwigcmkcefyw
PLAT_REF=herahfrfgdstijhduaqf
API=https://api.supabase.com/v1
FH_BASE="https://$FH_REF.supabase.co/storage/v1/object/documents"
PLAT_BASE="https://$PLAT_REF.supabase.co/storage/v1/object/documents"

WORK="${WORK:?set WORK to scratchpad dir}"
LIST_JSON="$WORK/fh_list.json"
STREAM="$WORK/stream.tsv"
TMP="$WORK/obj.tmp"
FAIL_LOG="$WORK/failures.log"
: > "$FAIL_LOG"

echo "[$(date +%H:%M:%S)] fetching service-role keys..."
FH_SERVICE=$(curl -s -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "$API/projects/$FH_REF/api-keys?reveal=true" | jq -r '.[] | select(.name=="service_role") | .api_key')
PLAT_SERVICE=$(curl -s -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "$API/projects/$PLAT_REF/api-keys?reveal=true" | jq -r '.[] | select(.name=="service_role") | .api_key')
[ -n "$FH_SERVICE" ] && [ "$FH_SERVICE" != null ] || { echo "FATAL: no FH key"; exit 1; }
[ -n "$PLAT_SERVICE" ] && [ "$PLAT_SERVICE" != null ] || { echo "FATAL: no platform key"; exit 1; }

# Authoritative list (re-fetch each run so it's self-contained/resumable).
QUERY="select name, (metadata->>'size')::bigint as size, coalesce(metadata->>'mimetype','application/octet-stream') as mimetype from storage.objects where bucket_id='documents' order by name;"
curl -s -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" -H "Content-Type: application/json" \
  "$API/projects/$FH_REF/database/query" -d "$(jq -n --arg q "$QUERY" '{query:$q}')" > "$LIST_JSON"
CNT=$(jq 'length' "$LIST_JSON")
[ "$CNT" = 949 ] || { echo "FATAL: expected 949 objects, got $CNT"; exit 1; }
echo "[$(date +%H:%M:%S)] authoritative list = $CNT objects"

# One record per line, each text field base64-encoded (names have spaces/UTF-8).
# Fields: b64(name) TAB b64(encoded_name) TAB size TAB b64(mimetype)
# encoded_name: URL-encode per path segment, '/' stays literal.
jq -r '.[] | [ (.name|@base64), ((.name|split("/")|map(@uri)|join("/"))|@base64), (.size|tostring), (.mimetype|@base64) ] | @tsv' \
  "$LIST_JSON" > "$STREAM"

n=0; ok=0; fail=0
while IFS=$'\t' read -r b_name b_enc size b_mime; do
  n=$((n+1))
  name=$(printf %s "$b_name" | base64 -d)
  enc=$(printf %s "$b_enc" | base64 -d)
  mime=$(printf %s "$b_mime" | base64 -d)

  # --- download from FH (one retry on non-2xx or size mismatch) ---
  dl_ok=0
  for attempt in 1 2; do
    code=$(curl -s -o "$TMP" -w '%{http_code}' \
      -H "Authorization: Bearer $FH_SERVICE" "$FH_BASE/$enc")
    if [ "$code" != 200 ] && [ "$code" != 206 ]; then
      [ "$attempt" = 2 ] && { echo "DL_HTTP $code | $name" >> "$FAIL_LOG"; break; }
      sleep 1; continue
    fi
    actual=$(wc -c < "$TMP" | tr -d ' ')
    if [ "$actual" != "$size" ]; then
      [ "$attempt" = 2 ] && { echo "DL_SIZE expected=$size actual=$actual | $name" >> "$FAIL_LOG"; break; }
      sleep 1; continue
    fi
    dl_ok=1; break
  done
  if [ "$dl_ok" != 1 ]; then
    fail=$((fail+1))
    echo "[$(date +%H:%M:%S)] STOP: download failed (non-2xx or size mismatch) for: $name"
    break
  fi

  # --- upload to platform (one retry on non-2xx) ---
  up_ok=0
  for attempt in 1 2; do
    ucode=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $PLAT_SERVICE" \
      -H "Content-Type: $mime" -H "x-upsert: true" \
      --data-binary @"$TMP" "$PLAT_BASE/$enc")
    if [ "$ucode" = 200 ] || [ "$ucode" = 201 ]; then up_ok=1; break; fi
    [ "$attempt" = 2 ] && echo "UP_HTTP $ucode | $name" >> "$FAIL_LOG"
    sleep 1
  done
  if [ "$up_ok" != 1 ]; then
    fail=$((fail+1))
    echo "[$(date +%H:%M:%S)] upload failed for: $name (see failures.log)"
  else
    ok=$((ok+1))
  fi

  if [ $((n % 100)) -eq 0 ]; then
    echo "[$(date +%H:%M:%S)] progress: $n/$CNT  ok=$ok fail=$fail"
  fi
done < "$STREAM"

rm -f "$TMP"
echo "[$(date +%H:%M:%S)] DONE loop: processed=$n ok=$ok fail=$fail"
echo "FAILURES:"; cat "$FAIL_LOG" || true
