#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
DEFAULT_KEY_FILE="${AGE_IDENTITY_FILE:-/keys/key.txt}"

make_keypair() {
  local out="${1:-$DEFAULT_KEY_FILE}"
  require_cmd age-keygen
  [ -e "$out" ] && die "refusing to overwrite existing key file: $out"
  mkdir -p "$(dirname "$out")"
  chmod 700 "$(dirname "$out")" 2>/dev/null || true
  age-keygen -o "$out" 2>/dev/null
  chmod 600 "$out"
  grep -E '^# public key:' "$out" | sed 's/^# public key: //'
}

case "${1:-backup}" in
  backup|restore|retention|encrypt|decrypt|verify|preflight)
    command="$1"
    shift
    exec "$SCRIPT_DIR/${command}.sh" "$@"
    ;;
  keygen)
    shift
    make_keypair "$@"
    ;;
  shell)
    shift
    exec bash "$@"
    ;;
  *)
    exec "$@"
    ;;
esac
