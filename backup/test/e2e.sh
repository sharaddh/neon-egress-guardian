#!/usr/bin/env bash
set -Eeuo pipefail

export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$BACKUP_DIR"

PROJECT="kmj-backup-e2e"
COMPOSE_FILE="docker-compose.test.yml"
COMPOSE=(docker compose -p "$PROJECT" -f "$COMPOSE_FILE")
SOURCE_DB="kmj_source"
TARGET_DB="kmj_restored"
TARGET_URL="postgresql://kmj:kmjpass@target-db:5432/${TARGET_DB}"

fail() {
  echo "E2E FAIL: $*" >&2
  exit 1
}

show_logs() {
  "${COMPOSE[@]}" logs --no-color 2>&1 | tail -n 150 >&2 || true
}

cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    show_logs
  fi
  "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  exit "$status"
}
trap cleanup EXIT

wait_for_sql() {
  local service="$1"
  local db="$2"
  local sql="$3"
  local attempt
  for attempt in {1..60}; do
    if "${COMPOSE[@]}" exec -T "$service" psql -U kmj -d "$db" -Atq -c "$sql" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

psql_count() {
  local service="$1"
  local db="$2"
  local sql="$3"
  "${COMPOSE[@]}" exec -T "$service" psql -U kmj -d "$db" -Atq -c "$sql"
}

compare_count() {
  local label="$1"
  local sql="$2"
  local source_value target_value
  source_value="$(psql_count source-db "$SOURCE_DB" "$sql")"
  target_value="$(psql_count target-db "$TARGET_DB" "$sql")"
  [ "$source_value" = "$target_value" ] || fail "${label} mismatch: source=${source_value} target=${target_value}"
  echo "  ${label}=${source_value}"
}

echo "==> preparing disposable databases"
"${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
"${COMPOSE[@]}" up -d --wait source-db target-db redis
wait_for_sql source-db "$SOURCE_DB" "SELECT 1 FROM seed_marker LIMIT 1" || fail "seed did not become ready"
wait_for_sql target-db "$TARGET_DB" "SELECT 1" || fail "target database did not become ready"

echo "==> building backup image"
"${COMPOSE[@]}" build backup

echo "==> generating disposable age identity"
recipient="$("${COMPOSE[@]}" run --rm --no-deps backup keygen | grep -E '^age1' | tail -n 1)"
[[ "$recipient" == age1* ]] || fail "could not generate age recipient"

echo "==> running preflight"
"${COMPOSE[@]}" run --rm -e AGE_RECIPIENTS="$recipient" backup preflight

echo "==> checking Redis lock skip behavior"
"${COMPOSE[@]}" exec -T redis redis-cli SET kmj:backup:lock manual NX PX 60000 >/dev/null
skip_out="$("${COMPOSE[@]}" run --rm -e AGE_RECIPIENTS="$recipient" backup backup 2>&1)"
echo "$skip_out" | grep -q "backup skipped" || fail "overlapping backup was not skipped"
"${COMPOSE[@]}" run --rm --no-deps backup shell -c 'test ! -f /backups/status/latest.json' || fail "skipped run updated status/latest.json"
"${COMPOSE[@]}" exec -T redis redis-cli DEL kmj:backup:lock >/dev/null

echo "==> running backup"
"${COMPOSE[@]}" run --rm -e AGE_RECIPIENTS="$recipient" backup backup

lock_value="$("${COMPOSE[@]}" exec -T redis redis-cli GET kmj:backup:lock | tr -d '\r\n')"
[ -z "$lock_value" ] || fail "backup lock was not released: ${lock_value}"

echo "==> checking stored artifacts and status"
status="$("${COMPOSE[@]}" run --rm --no-deps backup shell -c 'jq -r .status /backups/status/latest.json')"
object="$("${COMPOSE[@]}" run --rm --no-deps backup shell -c 'jq -r .file /backups/status/latest.json')"
daily_object="$("${COMPOSE[@]}" run --rm --no-deps backup shell -c 'jq -r .dailyFile /backups/status/latest.json')"
server_version_num="$("${COMPOSE[@]}" run --rm --no-deps backup shell -c 'jq -r .sourceServerVersionNum /backups/status/latest.json')"
[ "$status" = "success" ] || fail "status is not success: ${status}"
[[ "$server_version_num" == 1[78]* ]] || fail "unexpected source server version: ${server_version_num}"
[[ "$object" == hourly/*.dump.age ]] || fail "unexpected hourly object: ${object}"
[[ "$daily_object" == daily/*.dump.age ]] || fail "unexpected daily object: ${daily_object}"
"${COMPOSE[@]}" run --rm --no-deps backup shell -c 'find /backups -type f | sort'
"${COMPOSE[@]}" run --rm --no-deps backup shell -c 'test -f /backups/'"${object}"' && test -f /backups/'"${object}"'.sha256' || fail "hourly artifact or checksum missing"
"${COMPOSE[@]}" run --rm --no-deps backup shell -c 'test -f /backups/'"${daily_object}"' && test -f /backups/'"${daily_object}"'.sha256' || fail "daily artifact or checksum missing"

echo "==> verifying remote object checksums"
"${COMPOSE[@]}" run --rm --no-deps backup verify --remote "$object"
"${COMPOSE[@]}" run --rm --no-deps backup verify --remote "$daily_object"

echo "==> restoring newest backup into empty target"
"${COMPOSE[@]}" run --rm \
  -e AGE_IDENTITY_FILE=/keys/key.txt \
  -e TARGET_DATABASE_URL="$TARGET_URL" \
  backup restore --latest --yes

echo "==> comparing source and restored data"
compare_count "prisma_migrations" 'SELECT count(*) FROM "_prisma_migrations";'
compare_count "customers" 'SELECT count(*) FROM customers;'
compare_count "orders" 'SELECT count(*) FROM orders;'
compare_count "bills" 'SELECT count(*) FROM bills;'
compare_count "invoices" 'SELECT count(*) FROM invoices;'
compare_count "app_settings" 'SELECT count(*) FROM app_settings;'
compare_count "tables" "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema');"
compare_count "foreign_keys" "SELECT count(*) FROM information_schema.table_constraints WHERE constraint_type='FOREIGN KEY' AND table_schema NOT IN ('pg_catalog','information_schema');"
compare_count "sequence_last_value" 'SELECT last_value FROM invoices_id_seq;'
compare_count "view_rows" 'SELECT count(*) FROM customer_totals;'

unicode_count="$(psql_count target-db "$TARGET_DB" "SELECT count(*) FROM customers WHERE name LIKE '%ग्राहक%';")"
[ "$unicode_count" = "500" ] || fail "unicode data not restored correctly: ${unicode_count}"

echo "==> checking non-empty target guard"
set +e
guard_out="$("${COMPOSE[@]}" run --rm \
  -e AGE_IDENTITY_FILE=/keys/key.txt \
  -e TARGET_DATABASE_URL="$TARGET_URL" \
  backup restore --latest --yes 2>&1)"
guard_code=$?
set -e
[ "$guard_code" -ne 0 ] || fail "restore into non-empty target should fail without --allow-nonempty"
echo "$guard_out" | grep -q "target has" || fail "non-empty target guard message not found"

echo "==> checking production/source target guard"
set +e
production_out="$("${COMPOSE[@]}" run --rm \
  -e DATABASE_URL="$TARGET_URL" \
  -e AGE_IDENTITY_FILE=/keys/key.txt \
  -e TARGET_DATABASE_URL="$TARGET_URL" \
  backup restore --latest --yes --allow-nonempty 2>&1)"
production_code=$?
set -e
[ "$production_code" -ne 0 ] || fail "restore into configured source target should fail"
echo "$production_out" | grep -q "refusing to restore into" || fail "production target guard message not found"

echo "==> retention smoke test"
"${COMPOSE[@]}" run --rm --no-deps backup shell -c 'echo expired > /backups/hourly/old-retention.dump.age; touch -t 202001010000 /backups/hourly/old-retention.dump.age'
"${COMPOSE[@]}" run --rm --no-deps \
  -e HOURLY_RETENTION_DAYS=7 \
  -e DAILY_RETENTION_DAYS=30 \
  backup retention
"${COMPOSE[@]}" run --rm --no-deps backup shell -c 'test ! -f /backups/hourly/old-retention.dump.age' || fail "retention did not remove an expired object"

echo "E2E PASS: backup, checksum, upload verification, restore, guards, and retention succeeded"
