#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat >&2 <<'EOF'
Usage:
  restore.sh --file <hourly/YYYY/MM/DD/file.dump.age> --target-url <url> --yes [options]
  restore.sh --latest --target-url <url> --yes [options]
  restore.sh --latest --verify-only

Options:
  --file <path>         Remote backup object (relative to storage root)
  --latest              Use newest hourly object
  --latest-daily        Use newest daily object
  --target-url <url>    Destination PostgreSQL URL (required unless --verify-only)
  --yes                 Confirm restore into the target database
  --allow-nonempty      Allow restoring into a database that already has tables
  --verify-only         Download, checksum, decrypt, and list only; do not restore
  --skip-postcheck      Skip Prisma/table verification after restore
  -h, --help            Show this help
EOF
}

FILE=""
LATEST=0
LATEST_DAILY=0
TARGET_URL="${TARGET_DATABASE_URL:-}"
CONFIRMED=0
ALLOW_NONEMPTY=0
VERIFY_ONLY=0
SKIP_POSTCHECK=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --file) FILE="${2:?--file requires a value}"; shift 2 ;;
    --latest) LATEST=1; shift ;;
    --latest-daily) LATEST_DAILY=1; shift ;;
    --target-url) TARGET_URL="${2:?--target-url requires a value}"; shift 2 ;;
    --yes) CONFIRMED=1; shift ;;
    --allow-nonempty) ALLOW_NONEMPTY=1; shift ;;
    --verify-only) VERIFY_ONLY=1; shift ;;
    --skip-postcheck) SKIP_POSTCHECK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

url_identity() {
  local url="$1"
  local rest="${url#*://}"
  rest="${rest%%\?*}"
  rest="${rest%%#*}"
  local authority="${rest%%/*}"
  local database=""
  if [ "$rest" != "$authority" ]; then
    database="${rest#*/}"
    database="${database%%/*}"
  fi
  authority="${authority##*@}"
  local host="${authority%:*}"
  local port="${authority##*:}"
  [ "$port" = "$authority" ] && port="5432"
  host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]' | sed 's/-pooler\././')"
  printf '%s|%s|%s' "$host" "$port" "$database"
}

guard_target() {
  [ -n "$TARGET_URL" ] || die "--target-url (or TARGET_DATABASE_URL) is required"
  local target_id
  target_id="$(url_identity "$TARGET_URL")"
  local candidate
  for candidate in "${DATABASE_URL:-}" "${DATABASE_URL_UNPOOLED:-}" "${BACKUP_DATABASE_URL:-}"; do
    [ -n "$candidate" ] || continue
    if [ "$target_id" = "$(url_identity "$candidate")" ]; then
      die "refusing to restore into the configured source/production database"
    fi
  done
}

table_count() {
  psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c \
    "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema');"
}

postcheck() {
  log "running post-restore checks"
  local prisma_present
  prisma_present="$(psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c "SELECT to_regclass('public._prisma_migrations') IS NOT NULL;")"
  if [ "$prisma_present" != "t" ]; then
    die "post-check failed: _prisma_migrations table is missing"
  fi

  local migrations
  migrations="$(psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c 'SELECT count(*) FROM "_prisma_migrations";')"
  local tables
  tables="$(psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema');")"
  local foreign_keys
  foreign_keys="$(psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c "SELECT count(*) FROM information_schema.table_constraints WHERE constraint_type='FOREIGN KEY' AND table_schema NOT IN ('pg_catalog','information_schema');")"

  log "post-check tables=${tables} prisma_migrations=${migrations} foreign_keys=${foreign_keys}"

  local table
  for table in ${POSTCHECK_TABLES:-customers orders bills invoices}; do
    local present
    present="$(psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c "SELECT to_regclass('public.${table}') IS NOT NULL;")"
    if [ "$present" = "t" ]; then
      local rows
      rows="$(psql "$TARGET_URL" -v ON_ERROR_STOP=1 -Atq -c "SELECT count(*) FROM \"${table}\";")"
      log "post-check ${table}=${rows}"
    fi
  done
}

cleanup() {
  rm -rf "$TMP_DIR"/* 2>/dev/null || true
}
trap cleanup EXIT

configure_storage

if [ "$LATEST" = "1" ] && [ "$LATEST_DAILY" = "1" ]; then
  die "choose either --latest or --latest-daily"
fi
if [ -z "$FILE" ]; then
  if [ "$LATEST_DAILY" = "1" ]; then
    FILE="$(storage_latest daily)"
  else
    FILE="$(storage_latest hourly)"
  fi
fi
[ -n "$FILE" ] || die "no backup object found"
log "selected backup object ${FILE}"

if [ "$VERIFY_ONLY" != "1" ]; then
  [ "$CONFIRMED" = "1" ] || die "refusing to restore without --yes"
  guard_target
fi

obj_dir="$TMP_DIR/remote"
mkdir -p "$obj_dir"
base_name="$(basename "$FILE")"
storage_get "$FILE" "$obj_dir/$base_name"
storage_get "${FILE}.sha256" "$obj_dir/${base_name}.sha256"
verify_checksum_sidecar "$obj_dir/$base_name"
log "checksum verified for ${base_name}"

enc_file="$obj_dir/$base_name"
raw_file="$TMP_DIR/${base_name%.age}"
decrypt_file "$enc_file" "$raw_file"
pg_restore --list "$raw_file" >/dev/null
log "archive decrypted and readable"

if [ "$VERIFY_ONLY" = "1" ]; then
  log "archive source major=$(archive_source_major "$raw_file")"
  log "verify-only completed"
  exit 0
fi

log "target=$(mask_conn "$TARGET_URL")"
check_restore_version "$raw_file" "$TARGET_URL"
existing_tables="$(table_count)" || die "cannot connect to target database"
if [ "$existing_tables" -gt 0 ] && [ "$ALLOW_NONEMPTY" != "1" ]; then
  die "target has ${existing_tables} tables; pass --allow-nonempty only if intentional (no tables will be dropped)"
fi

log "restoring into target (single transaction, no clean)"
pg_restore \
  --no-owner \
  --no-privileges \
  --exit-on-error \
  --single-transaction \
  --dbname="$TARGET_URL" \
  "$raw_file"

if [ "$SKIP_POSTCHECK" != "1" ]; then
  postcheck
fi

log "restore completed successfully"
