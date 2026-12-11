#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

BACKUP_STAGE="init"
BACKUP_RESULT=""
ERROR_MSG=""
BACKUP_OBJECT=""
BACKUP_DAILY_OBJECT=""
BACKUP_SHA256=""
BACKUP_SIZE=0

on_exit() {
  local code=$?
  trap - EXIT
  set +e

  local result="${BACKUP_RESULT:-}"
  if [ -z "$result" ]; then
    if [ "$code" -eq 0 ]; then
      result="success"
    else
      result="failed"
    fi
  fi
  if [ "$code" -ne 0 ] && [ -z "$ERROR_MSG" ]; then
    ERROR_MSG="failed at stage ${BACKUP_STAGE}"
  fi

  if [ "$result" = "skipped" ]; then
    write_status "$result" "${ERROR_MSG:-}" 0 || true
  else
    local status_rc=0
    write_status "$result" "${ERROR_MSG:-}" 1 || status_rc=$?
    if [ "$status_rc" -ne 0 ] && [ "$result" = "success" ] && [ "${REQUIRE_STATUS_UPLOAD:-1}" = "1" ]; then
      result="failed"
      ERROR_MSG="backup object verified but status publication failed"
      code=1
      BACKUP_STAGE="status"
      write_status "failed" "$ERROR_MSG" 1 || true
    fi
  fi

  case "$result" in
    success)
      hc_ping ""
      notify_webhook "KMJ ERP backup succeeded: ${BACKUP_OBJECT:-unknown} (${BACKUP_SIZE:-0} bytes)"
      ;;
    skipped)
      hc_ping ""
      log "backup skipped: ${ERROR_MSG:-lock held}"
      ;;
    *)
      hc_ping "/fail"
      notify_webhook "KMJ ERP backup FAILED at ${BACKUP_STAGE}: ${ERROR_MSG:-unknown error}"
      ;;
  esac

  release_lock
  rm -rf "$TMP_DIR"/* 2>/dev/null || true
  exit "$code"
}
trap on_exit EXIT

main() {
  BACKUP_STAGE="config"
  configure_storage

  BACKUP_STAGE="lock"
  if ! acquire_lock; then
    BACKUP_RESULT="skipped"
    ERROR_MSG="another backup is already running"
    exit 0
  fi
  hc_ping "/start"

  local db_url="${BACKUP_DATABASE_URL:-${DATABASE_URL_UNPOOLED:-${DATABASE_URL:-}}}"
  [ -n "$db_url" ] || die "DATABASE_URL_UNPOOLED, DATABASE_URL, or BACKUP_DATABASE_URL is required"

  BACKUP_STAGE="version-check"
  check_source_version "$db_url"
  log "starting backup run=${RUN_ID} source=$(mask_conn "$db_url")"

  local base_name="kmj-erp_${RUN_ID}"
  local raw_dump="$TMP_DIR/${base_name}.dump"
  local enc_dump="$TMP_DIR/${base_name}.dump.age"
  local date_path
  # Object paths and the daily-copy decision are UTC so they always match the
  # UTC Render schedule, even if the container TZ is misconfigured.
  date_path="$(date -u +%Y/%m/%d)"
  local hourly_rel="hourly/${date_path}/${base_name}.dump.age"
  local daily_rel="daily/${date_path}/${base_name}.dump.age"
  local is_daily=0
  if [ "$(date -u +%H)" = "00" ] || [ "${FORCE_DAILY:-0}" = "1" ]; then
    is_daily=1
  fi

  BACKUP_STAGE="dump"
  pg_dump \
    --format=custom \
    --compress=9 \
    --no-owner \
    --no-privileges \
    --dbname="$db_url" \
    --file="$raw_dump"
  [ -s "$raw_dump" ] || die "pg_dump produced an empty archive"

  BACKUP_STAGE="validate"
  pg_restore --list "$raw_dump" >/dev/null

  BACKUP_STAGE="encrypt"
  encrypt_file "$raw_dump" "$enc_dump"
  [ -s "$enc_dump" ] || die "encrypted archive is empty"

  BACKUP_STAGE="checksum"
  BACKUP_SHA256="$(sha256_of "$enc_dump")"
  BACKUP_SIZE="$(stat -c '%s' "$enc_dump")"
  write_checksum_sidecar "$enc_dump"

  BACKUP_STAGE="upload"
  storage_put "$enc_dump" "$hourly_rel"
  storage_put "$enc_dump.sha256" "${hourly_rel}.sha256"
  BACKUP_OBJECT="$hourly_rel"
  log "uploaded ${hourly_rel} (${BACKUP_SIZE} bytes)"

  if [ "$is_daily" = "1" ]; then
    storage_put "$enc_dump" "$daily_rel"
    storage_put "$enc_dump.sha256" "${daily_rel}.sha256"
    BACKUP_DAILY_OBJECT="$daily_rel"
    log "uploaded daily copy ${daily_rel}"
  fi

  BACKUP_STAGE="verify-upload"
  local verify_dir="$TMP_DIR/verify"
  mkdir -p "$verify_dir"
  storage_get "$hourly_rel" "$verify_dir/${base_name}.dump.age"
  storage_get "${hourly_rel}.sha256" "$verify_dir/${base_name}.dump.age.sha256"
  verify_checksum_sidecar "$verify_dir/${base_name}.dump.age"
  verify_sha_equals "$verify_dir/${base_name}.dump.age" "$BACKUP_SHA256"
  [ "$(storage_size "$hourly_rel")" = "$BACKUP_SIZE" ] || die "remote object size mismatch"

  if [ "$is_daily" = "1" ]; then
    local daily_verify_dir="$TMP_DIR/verify-daily"
    mkdir -p "$daily_verify_dir"
    storage_get "$daily_rel" "$daily_verify_dir/${base_name}.dump.age"
    storage_get "${daily_rel}.sha256" "$daily_verify_dir/${base_name}.dump.age.sha256"
    verify_checksum_sidecar "$daily_verify_dir/${base_name}.dump.age"
    verify_sha_equals "$daily_verify_dir/${base_name}.dump.age" "$BACKUP_SHA256"
    [ "$(storage_size "$daily_rel")" = "$BACKUP_SIZE" ] || die "daily remote object size mismatch"
  fi

  BACKUP_STAGE="retention"
  retention_run || log "WARN: retention failed"

  BACKUP_STAGE="done"
  BACKUP_RESULT="success"
  log "backup completed run=${RUN_ID} sha256=${BACKUP_SHA256}"
}

main "$@"
