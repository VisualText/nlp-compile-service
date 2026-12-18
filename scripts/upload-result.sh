#!/usr/bin/env bash
#
# Push build outputs from a GH Actions runner to the dispatcher.
# Uploaded blobs are stored under deterministic R2 keys derived from
# the job ID, so the dispatcher's /callback step doesn't need to
# round-trip storage keys back to itself.
#
# Usage:
#   bash scripts/upload-result.sh \
#     --job   <jobId> \
#     --lib   <path>           # optional; omitted on build failure
#     --log   <path>           # optional but recommended
#     --errors <path>          # optional; JSON file from parse-errors.py
#
# Required env vars (set as workflow secrets):
#   DISPATCHER_URL    e.g. https://compile.visualtext.org
#   JOB_TOKEN         shared secret known to dispatcher

set -euo pipefail

JOB=""
LIB=""
LOG=""
ERRORS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --job)     JOB="$2";     shift 2 ;;
    --lib)     LIB="$2";     shift 2 ;;
    --log)     LOG="$2";     shift 2 ;;
    --errors)  ERRORS="$2";  shift 2 ;;
    *) echo "upload-result.sh: unknown arg: $1" >&2; exit 2 ;;
  esac
done

[ -n "$JOB" ] || { echo "upload-result.sh: --job required" >&2; exit 2; }
: "${DISPATCHER_URL:?DISPATCHER_URL not set}"
: "${JOB_TOKEN:?JOB_TOKEN not set}"

put() {
  local kind="$1"
  local file="$2"
  local ctype="$3"
  echo "upload-result.sh: PUT $kind ($(wc -c <"$file") bytes)"
  # Retry: a brief dispatcher/R2 error (HTTP 500) must not fail a job whose
  # build succeeded. Safe to repeat, since each PUT writes the same key.
  # --retry-all-errors also covers connections dropped mid-upload.
  # Waits 1+2+4+8 s between attempts.
  curl -fsSL -X PUT \
    --retry 4 --retry-all-errors \
    -H "authorization: Bearer $JOB_TOKEN" \
    -H "content-type: $ctype" \
    --data-binary "@$file" \
    "$DISPATCHER_URL/jobs/$JOB/artifacts/$kind"
}

if [ -n "$LIB" ] && [ -f "$LIB" ]; then
  put lib "$LIB" "application/octet-stream"
fi

# The dispatcher rejects oversized bodies (HTTP 413), and a failed log upload
# also hides the build errors from the user. Cap the log: keep its head
# (configure output, first errors) and its tail (final errors, make summary).
# errors.json is parsed from the full log, so no structured error is lost.
LOG_MAX_BYTES="${LOG_MAX_BYTES:-8000000}"
LOG_HEAD_BYTES=$((LOG_MAX_BYTES / 4))

if [ -n "$LOG" ] && [ -f "$LOG" ]; then
  size=$(wc -c <"$LOG")
  if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
    trimmed="$LOG.trimmed"
    {
      head -c "$LOG_HEAD_BYTES" "$LOG"
      printf '\n\n[... upload-result.sh: build log was %s bytes; middle omitted ...]\n\n' "$size"
      tail -c $((LOG_MAX_BYTES - LOG_HEAD_BYTES)) "$LOG"
    } >"$trimmed"
    put log "$trimmed" "text/plain"
  else
    put log "$LOG" "text/plain"
  fi
fi

if [ -n "$ERRORS" ] && [ -f "$ERRORS" ]; then
  put errors "$ERRORS" "application/json"
fi
