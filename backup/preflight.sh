#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

MODE="${1:-backup}"
case "$MODE" in
  backup|restore) ;;
  *) die "usage: preflight.sh [backup|restore]" ;;
esac

log "preflight mode=${MODE}"
require_cmd psql
require_cmd pg_dump
require_cmd pg_restore
require_cmd age
require_cmd age-keygen
require_cmd rclone
require_cmd jq
require_cmd curl
require_cmd sha256sum
require_cmd flock
log "tools: pg_dump=$(tool_version pg_dump) pg_restore=$(tool_version pg_restore) psql=$(tool_version psql) rclone=$(tool_version rclone)"

db_url="${BACKUP_DATABASE_URL:-${DATABASE_URL_UNPOOLED:-${DATABASE_URL:-}}}"
[ -n "$db_url" ] || die "DATABASE_URL_UNPOOLED, DATABASE_URL, or BACKUP_DATABASE_URL is required"
case "$db_url" in
  *-pooler.*) log "WARN: source URL appears to use a connection pooler; use the direct/unpooled URL for pg_dump" ;;
esac
check_source_version "$db_url"

configure_storage
storage_check

if [ "$MODE" = "backup" ]; then
  age_recipient_args >/dev/null
  log "age recipients configured"
else
  [ -n "${AGE_IDENTITY_FILE:-}" ] || die "AGE_IDENTITY_FILE is required for restore"
  [ -f "$AGE_IDENTITY_FILE" ] || die "age identity file not found: $AGE_IDENTITY_FILE"
  log "age identity file present"
fi

if [ -n "${REDIS_URL:-}" ]; then
  redis_prepare "$REDIS_URL"
  if [ "$(redis-cli "${REDIS_CLI_ARGS[@]}" PING 2>/dev/null || true)" = "PONG" ]; then
    log "redis check: PONG"
  elif [ "$REQUIRE_REDIS_LOCK" = "1" ]; then
    die "REQUIRE_REDIS_LOCK=1 but Redis is unavailable"
  else
    log "WARN: redis unavailable; backup will fall back to flock"
  fi
elif [ "$REQUIRE_REDIS_LOCK" = "1" ]; then
  die "REQUIRE_REDIS_LOCK=1 but REDIS_URL is not set"
else
  log "WARN: REDIS_URL not set; backup will use flock"
fi

if [ -n "${AGE_IDENTITY_FILE:-}" ] && [ ! -f "$AGE_IDENTITY_FILE" ]; then
  log "WARN: AGE_IDENTITY_FILE is set but not readable; restore/decrypt will fail"
fi

log "preflight OK mode=${MODE}"
