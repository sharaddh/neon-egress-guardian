#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

INPUT="${1:-}"
OUTPUT="${2:-}"
if [ -z "$OUTPUT" ] && [ -n "$INPUT" ]; then
  case "$INPUT" in
    *.age) OUTPUT="${INPUT%.age}" ;;
    *) OUTPUT="${INPUT}.decrypted" ;;
  esac
fi
if [ -z "$INPUT" ] || [ -z "$OUTPUT" ]; then
  die "usage: decrypt.sh <input-file.age> [output-file]"
fi

decrypt_file "$INPUT" "$OUTPUT"
log "decrypted $(basename "$INPUT") -> $(basename "$OUTPUT")"
