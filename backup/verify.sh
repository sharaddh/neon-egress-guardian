#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

REMOTE=""
EXPECTED_SHA=""
FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --remote) REMOTE="${2:?--remote requires a value}"; shift 2 ;;
    --sha) EXPECTED_SHA="${2:?--sha requires a value}"; shift 2 ;;
    -h|--help)
      echo "usage: verify.sh <file> [--sha <expected>] | verify.sh --remote <object> [--sha <expected>]" >&2
      exit 0
      ;;
    -*) die "unknown argument: $1" ;;
    *) FILE="$1"; shift ;;
  esac
done

cleanup() {
  rm -rf "$TMP_DIR"/* 2>/dev/null || true
}
trap cleanup EXIT

if [ -n "$REMOTE" ]; then
  configure_storage
  mkdir -p "$TMP_DIR/remote"
  base_name="$(basename "$REMOTE")"
  storage_get "$REMOTE" "$TMP_DIR/remote/$base_name"
  storage_get "${REMOTE}.sha256" "$TMP_DIR/remote/${base_name}.sha256"
  FILE="$TMP_DIR/remote/$base_name"
fi

[ -n "$FILE" ] || die "no file specified"
[ -f "$FILE" ] || die "file not found: $FILE"
[ -s "$FILE" ] || die "file is empty: $FILE"

if [ -n "$EXPECTED_SHA" ]; then
  verify_sha_equals "$FILE" "$EXPECTED_SHA"
fi

if [ -f "${FILE}.sha256" ]; then
  verify_checksum_sidecar "$FILE"
fi

printf 'OK %s size=%s sha256=%s\n' "$(basename "$FILE")" "$(stat -c '%s' "$FILE")" "$(sha256_of "$FILE")"
