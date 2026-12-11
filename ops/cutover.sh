#!/usr/bin/env bash
#
# Neon slot cutover.
#
# Moves the ERP from the active Neon project to the standby project:
#   1. preflight: verify standby is a different DB, same-or-newer major version,
#      and that the dump fits inside the active project's remaining transfer
#   2. enable maintenance mode (writes stop, including provider webhooks)
#   3. encrypted backup of the active database + permanent dated archive
#   4. reset the standby schema and restore that exact archive into it
#   5. point Render at the standby, disable maintenance, verify health
#   6. flip the A/B slot in object storage
#
# Defaults to a dry run. Pass --live to perform the cutover.
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-ops.sh
source "$SCRIPT_DIR/lib-ops.sh"

REASON="manual"
FORCE=0

usage() {
  cat >&2 <<'EOF'
Usage: cutover.sh [options]

Options:
  --reason <text>  Free-form reason recorded in emails (default: manual)
  --force          Continue even if the egress-headroom check fails
  --live           Perform the cutover (default is dry-run)
  --dry-run        Explicitly stay in dry-run mode
  -h, --help       Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --reason) REASON="${2:?--reason requires a value}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --live) DRY_RUN=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

materialize_age_identity
require_durable_state

read -r ACTIVE_SLOT STANDBY_SLOT <<<"$(rotation_load)"

ACTIVE_PID="$(project_for_slot "$ACTIVE_SLOT")"
STANDBY_PID="$(project_for_slot "$STANDBY_SLOT")"
ACTIVE_POOLED="$(pooled_url_for_slot "$ACTIVE_SLOT")"
ACTIVE_UNPOOLED="$(unpooled_url_for_slot "$ACTIVE_SLOT")"
STANDBY_POOLED="$(pooled_url_for_slot "$STANDBY_SLOT")"
STANDBY_UNPOOLED="$(unpooled_url_for_slot "$STANDBY_SLOT")"

require_env RENDER_API_KEY RENDER_SERVICE_ID NEON_API_KEY

[ -n "$ACTIVE_PID" ] || die "NEON_PROJECT_ID_${ACTIVE_SLOT} is required"
[ -n "$STANDBY_PID" ] || die "NEON_PROJECT_ID_${STANDBY_SLOT} is required"
[ -n "$ACTIVE_UNPOOLED" ] || die "DATABASE_URL_UNPOOLED_${ACTIVE_SLOT} is required"
[ -n "$STANDBY_UNPOOLED" ] || die "DATABASE_URL_UNPOOLED_${STANDBY_SLOT} is required"
[ -n "$STANDBY_POOLED" ] || die "DATABASE_URL_${STANDBY_SLOT} is required"

if [ "$DRY_RUN" != "1" ]; then
  require_env R2_ACCOUNT_ID R2_BUCKET R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY \
    AGE_RECIPIENTS AGE_IDENTITY_FILE
fi

ACTIVE_ID="$(db_identity "$ACTIVE_UNPOOLED")"
STANDBY_ID="$(db_identity "$STANDBY_UNPOOLED")"
[ "$ACTIVE_ID" != "$STANDBY_ID" ] ||
  die "standby ${STANDBY_SLOT} resolves to the same database as active ${ACTIVE_SLOT} (${ACTIVE_ID})"

log "cutover plan: ${ACTIVE_SLOT} (${ACTIVE_ID}) -> ${STANDBY_SLOT} (${STANDBY_ID})"
log "reason: ${REASON}"
log "dry_run: ${DRY_RUN}"

# --- 1. preflight -----------------------------------------------------------

CUTOVER_STAGE="preflight"
LIMIT="${NEON_FREE_TRANSFER_LIMIT_BYTES:-5000000000}"
MARGIN="${EGRESS_SAFETY_MARGIN_BYTES:-52428800}"

active_major="$(db_major "$ACTIVE_UNPOOLED")"
standby_major="$(db_major "$STANDBY_UNPOOLED")"
log "postgres major: active=${active_major} standby=${standby_major}"
if [ "$standby_major" -lt "$active_major" ] && [ "${ALLOW_TARGET_OLDER_VERSION:-0}" != "1" ]; then
  send_email \
    "[KMJ ERP] Cutover aborted: standby Postgres is older" \
    "Active slot ${ACTIVE_SLOT} runs PostgreSQL ${active_major}; standby ${STANDBY_SLOT} runs ${standby_major}.\nRestoring a newer archive into an older server is not supported. Recreate the standby project on PostgreSQL ${active_major}, or set ALLOW_TARGET_OLDER_VERSION=1 only if you know it is safe."
  die "standby major ${standby_major} < active major ${active_major}"
fi

used="$(neon_transfer_bytes "$ACTIVE_PID")"
logical="$(neon_logical_size "$ACTIVE_PID")"
remaining=$((LIMIT - used))
[ "$remaining" -lt 0 ] && remaining=0
need=$((logical + MARGIN))

log "egress used=$(human_bytes "$used") remaining=$(human_bytes "$remaining") dump_estimate=$(human_bytes "$logical") need=$(human_bytes "$need")"

if [ "$need" -gt "$remaining" ] && [ "$FORCE" != "1" ]; then
  send_email \
    "[KMJ ERP] Cutover aborted: not enough Neon egress headroom" \
    "Active slot ${ACTIVE_SLOT} (${ACTIVE_PID}) has $(human_bytes "$remaining") of transfer left.\nThe dump needs about $(human_bytes "$logical") plus a $(human_bytes "$MARGIN") safety margin.\nAborting so the dump cannot push the project past 100% and suspend the compute.\nUpgrade to Launch, or re-run cutover.sh --force if you accept that risk."
  die "insufficient egress headroom: need $(human_bytes "$need"), have $(human_bytes "$remaining")"
fi

# --- rollback trap ----------------------------------------------------------
# Arming this only after preflight means a preflight abort never redeploys.

fail_cutover() {
  local code=$?
  trap - ERR
  log "cutover FAILED at stage ${CUTOVER_STAGE} (exit ${code})"
  send_email \
    "[KMJ ERP] Neon cutover FAILED at ${CUTOVER_STAGE}" \
    "reason: ${REASON}
source: ${ACTIVE_SLOT} ${ACTIVE_ID}
target: ${STANDBY_SLOT} ${STANDBY_ID}
stage: ${CUTOVER_STAGE}

If maintenance mode was enabled, it is being turned off so the app keeps using ${ACTIVE_SLOT}. Check the cron logs before retrying."
  if [ "$DRY_RUN" != "1" ]; then
    log "rolling back: disabling maintenance mode so the app keeps using ${ACTIVE_SLOT}"
    render_set_env_for "$RENDER_SERVICE_ID" MAINTENANCE_MODE "false" || true
    local rollback_id
    rollback_id="$(render_deploy_for "$RENDER_SERVICE_ID" || true)"
    if [ -n "$rollback_id" ]; then
      render_wait_deploy_for "$RENDER_SERVICE_ID" "$rollback_id" || true
    fi
  fi
  exit "$code"
}
trap fail_cutover ERR

# --- 2. maintenance on ------------------------------------------------------

CUTOVER_STAGE="maintenance"
log "enabling maintenance mode"
render_set_env_for "$RENDER_SERVICE_ID" MAINTENANCE_MODE "true"
deploy_id="$(render_deploy_for "$RENDER_SERVICE_ID")"
render_wait_deploy_for "$RENDER_SERVICE_ID" "$deploy_id"
wait_health

# --- 3. backup --------------------------------------------------------------

CUTOVER_STAGE="backup"
CUTOVER_RUN_ID="cutover-$(date -u +%Y%m%dT%H%M%SZ)"
log "taking encrypted backup of ${ACTIVE_SLOT} as ${CUTOVER_RUN_ID}"

if [ "$DRY_RUN" = "1" ]; then
  log "[dry-run] backup/backup.sh against ${ACTIVE_SLOT} (RUN_ID=${CUTOVER_RUN_ID})"
  BACKUP_OBJECT="hourly/YYYY/MM/DD/kmj-erp_${CUTOVER_RUN_ID}.dump.age"
else
  (
    cd "$BACKUP_DIR"
    # Clear the fallback URLs so backup.sh can only see the active source.
    env -u DATABASE_URL -u DATABASE_URL_UNPOOLED -u BACKUP_DATABASE_URL \
      RUN_ID="$CUTOVER_RUN_ID" \
      BACKUP_DATABASE_URL="$ACTIVE_UNPOOLED" \
      ./backup.sh
  )

  status_tmp="$STATE_DIR/cutover-backup-status.json"
  state_get_object "status/history/${CUTOVER_RUN_ID}.json" "$status_tmp"
  [ -s "$status_tmp" ] || die "backup status was not published for ${CUTOVER_RUN_ID}"
  jq -e '.status == "success"' "$status_tmp" >/dev/null ||
    die "backup did not succeed: $(jq -r '.status + ": " + (.message // "")' "$status_tmp" 2>/dev/null)"
  BACKUP_OBJECT="$(jq -r '.file // empty' "$status_tmp")"
  [ -n "$BACKUP_OBJECT" ] || die "backup status has no object path"
  log "backup object ${BACKUP_OBJECT}"
fi

# --- 3b. permanent dated archive -------------------------------------------
# backup.sh prunes hourly/ after HOURLY_RETENTION_DAYS. The requirement is to
# keep every cutover backup forever, so copy it under a retention-exempt prefix.

CUTOVER_STAGE="archive"
ARCHIVE_REL="${ROTATION_BACKUP_PREFIX}/$(date -u +%Y-%m-%d)/$(basename "$BACKUP_OBJECT")"
if [ "$DRY_RUN" = "1" ]; then
  log "[dry-run] archive ${BACKUP_OBJECT} -> ${ARCHIVE_REL}"
else
  storage_copy "$BACKUP_OBJECT" "$ARCHIVE_REL"
  storage_copy "${BACKUP_OBJECT}.sha256" "${ARCHIVE_REL}.sha256" || true
  log "archived ${ARCHIVE_REL}"
fi

# --- 4a. reset standby ------------------------------------------------------

CUTOVER_STAGE="reset-target"
log "resetting schema on standby ${STANDBY_SLOT}"
if [ "$DRY_RUN" = "1" ]; then
  log "[dry-run] DROP SCHEMA public CASCADE; CREATE SCHEMA public; on ${STANDBY_SLOT}"
else
  psql "$STANDBY_UNPOOLED" -X -v ON_ERROR_STOP=1 -q \
    -c 'DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public;' >/dev/null
fi

# --- 4b. restore ------------------------------------------------------------

CUTOVER_STAGE="restore"
log "restoring ${BACKUP_OBJECT} into standby ${STANDBY_SLOT}"
if [ "$DRY_RUN" = "1" ]; then
  log "[dry-run] backup/restore.sh --file ${BACKUP_OBJECT} --target-url ${STANDBY_SLOT}"
else
  (
    cd "$BACKUP_DIR"
    # Clear any source URLs so restore.sh's target guard cannot see them.
    env -u DATABASE_URL -u DATABASE_URL_UNPOOLED -u BACKUP_DATABASE_URL \
      TARGET_DATABASE_URL="$STANDBY_UNPOOLED" \
      ./restore.sh --file "$BACKUP_OBJECT" --target-url "$STANDBY_UNPOOLED" --yes
  )
fi

# --- 5. switch Render -------------------------------------------------------

CUTOVER_STAGE="switch"
log "pointing ${RENDER_SERVICE_ID} at standby ${STANDBY_SLOT}"
render_set_env_for "$RENDER_SERVICE_ID" DATABASE_URL "$STANDBY_POOLED"
render_set_env_for "$RENDER_SERVICE_ID" DATABASE_URL_UNPOOLED "$STANDBY_UNPOOLED"
render_set_env_for "$RENDER_SERVICE_ID" MAINTENANCE_MODE "false"
deploy_id="$(render_deploy_for "$RENDER_SERVICE_ID")"
render_wait_deploy_for "$RENDER_SERVICE_ID" "$deploy_id"

CUTOVER_STAGE="verify"
wait_health

# --- 6. flip slots ----------------------------------------------------------

CUTOVER_STAGE="rotation"
if ! rotation_save "$STANDBY_SLOT" "$ACTIVE_SLOT"; then
  log "WARN: could not persist rotation state; the watcher may keep monitoring slot ${ACTIVE_SLOT}"
  send_email \
    "[KMJ ERP] Cutover done, but rotation state was not saved" \
    "The app now runs on ${STANDBY_SLOT} (${STANDBY_PID}), but ops/state/rotation.json could not be written.
Until it is fixed the egress watcher will keep polling ${ACTIVE_SLOT}, so future alerts would be wrong.
Publish rotation.json by hand: {\"active\":\"${STANDBY_SLOT}\",\"standby\":\"${ACTIVE_SLOT}\"}."
fi

log "cutover complete: ${ACTIVE_SLOT} -> ${STANDBY_SLOT}"
send_email \
  "[KMJ ERP] Neon cutover complete" \
  "reason: ${REASON}
source: ${ACTIVE_SLOT} ${ACTIVE_ID}
target: ${STANDBY_SLOT} ${STANDBY_ID}
egress at switch: $(human_bytes "$used") of $(human_bytes "$LIMIT")
archived backup: ${ARCHIVE_REL}
The app is serving from ${STANDBY_SLOT}. ${ACTIVE_SLOT} is now the standby and its quota resets next billing period."
