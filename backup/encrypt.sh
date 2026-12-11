#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

INPUT="${1:-}"
OUTPUT="${2:-${INPUT:+${INPUT}.age}}"
if [ -z "$INPUT" ] || [ -z "$OUTPUT" ]; then
  die "usage: encrypt.sh <input-file> [output-file.age]"
fi

encrypt_file "$INPUT" "$OUTPUT"
log "encrypted $(basename "$INPUT") -> $(basename "$OUTPUT")"
