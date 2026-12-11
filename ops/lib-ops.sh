#!/usr/bin/env bash
# Shared helpers for ops/egress-watch.sh and ops/cutover.sh.
#
# Reuses backup/lib.sh so storage, encryption and path conventions stay
# identical to the existing backup/restore tooling.
set -Eeuo pipefail

OPS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$OPS_DIR/.." && pwd)"
BACKUP_DIR="$REPO_ROOT/backup"

# backup/lib.sh defaults WORK_DIR to /work; keep it writable outside Docker.
export WORK_DIR="${WORK_DIR:-${TMPDIR:-/tmp}/kmj-ops}"

# shellcheck source=../backup/lib.sh
source "$BACKUP_DIR/lib.sh"

# Dry-run is the default. Nothing touches Neon, Render or the database unless
# the operator explicitly passes --live (or DRY_RUN=0).
DRY_RUN="${DRY_RUN:-1}"

NEON_API_BASE="${NEON_API_BASE:-https://console.neon.tech/api/v2}"
RENDER_API_BASE="${RENDER_API_BASE:-https://api.render.com/v1}"
RESEND_API_BASE="${RESEND_API_BASE:-https://api.resend.com}"

# Rotation state lives in object storage so the watcher and cutover agree
# without redeploying each other. Render cron containers have no disk.
ROTATION_OBJECT="${ROTATION_OBJECT:-ops/state/rotation.json}"
EGRESS_OBJECT="${EGRESS_OBJECT:-ops/state/egress.json}"

# Permanent, retention-exempt archive of every cutover backup. backup.sh prunes
# hourly/ after 7 days; this prefix is never pruned.
ROTATION_BACKUP_PREFIX="${ROTATION_BACKUP_PREFIX:-rotation}"

require_env() {
  local missing=() name
  for name in "$@"; do
    [ -n "${!name:-}" ] || missing+=("$name")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    die "missing required env: ${missing[*]}"
  fi
}

# host/database identity, ignoring the -pooler suffix and credentials.
db_identity() {
  local url="$1" rest authority hostport host db
  rest="${url#*://}"
  rest="${rest%%\?*}"
  rest="${rest%%#*}"
  authority="${rest%%/*}"
  db=""
  if [ "$rest" != "$authority" ]; then
    db="${rest#*/}"
    db="${db%%/*}"
  fi
  hostport="${authority##*@}"
  host="${hostport%:*}"
  host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]' | sed 's/-pooler\././')"
  printf '%s/%s' "$host" "$db"
}

db_major() {
  local url="$1" num
  num="$(server_version_num "$url")" || die "cannot read server version from ${url%%\?*}"
  printf '%s' "$((num / 10000))"
}

human_bytes() {
  awk -v b="${1:-0}" 'BEGIN{
    split("B KB MB GB TB", u, " ");
    i = 1;
    while (b >= 1000 && i < 5) { b /= 1000; i++ }
    printf "%.2f %s", b, u[i];
  }'
}

# Render cron jobs have no persistent disk, so the age private key must be
# supplied as content (AGE_IDENTITY) and materialized into a file. Accepts a
# full age identity file body or a bare AGE-SECRET-KEY line.
materialize_age_identity() {
  if [ -n "${AGE_IDENTITY_FILE:-}" ] && [ -f "${AGE_IDENTITY_FILE}" ]; then
    return 0
  fi
  [ -n "${AGE_IDENTITY:-}" ] || return 0
  local target="${AGE_IDENTITY_FILE:-${WORK_DIR}/keys/key.txt}"
  mkdir -p "$(dirname "$target")"
  umask 077
  printf '%s\n' "$AGE_IDENTITY" >"$target"
  chmod 600 "$target" 2>/dev/null || true
  export AGE_IDENTITY_FILE="$target"
}

# Rotation/egress state must survive between cron invocations. Local disk does
# not, so live mode requires object storage.
require_durable_state() {
  [ "$DRY_RUN" = "1" ] && return 0
  if [ "${STORAGE_BACKEND:-local}" = "local" ]; then
    die "live mode needs durable state: set STORAGE_BACKEND=s3 (R2) so rotation/egress state survives the cron container"
  fi
  state_available || die "object storage credentials missing; cannot persist rotation state"
}

# --- Neon ------------------------------------------------------------------

neon_project_json() {
  local project_id="$1"
  require_env NEON_API_KEY
  curl -fsS -m 30 \
    "${NEON_API_BASE}/projects/${project_id}" \
    -H "Authorization: Bearer ${NEON_API_KEY}"
}

neon_transfer_bytes() {
  local project_id="$1" value
  value="$(neon_project_json "$project_id" | jq -r '.project.data_transfer_bytes // .project.dataTransferBytes // empty')"
  case "$value" in
    ''|*[!0-9]*) die "Neon did not return data_transfer_bytes for ${project_id} (got: ${value:-empty}); check NEON_API_KEY and that the project belongs to your org" ;;
  esac
  printf '%s' "$value"
}

neon_period_start() {
  local project_id="$1"
  neon_project_json "$project_id" |
    jq -r '.project.consumption_period_start // .project.consumptionPeriodStart // "unknown"'
}

neon_logical_size() {
  local project_id="$1" total
  require_env NEON_API_KEY
  total="$(curl -fsS -m 60 \
    "${NEON_API_BASE}/projects/${project_id}/branches" \
    -H "Authorization: Bearer ${NEON_API_KEY}" \
    | jq -r '[.branches[] | (.logical_size // .logicalSize // 0)] | add // 0' 2>/dev/null || printf '0')"
  case "$total" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$total" ;;
  esac
}

# --- Render ----------------------------------------------------------------

render_set_env_for() {
  local service="$1" key="$2" value="$3" body
  require_env RENDER_API_KEY
  body="$(jq -cn --arg v "$value" '{value:$v}')"
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] render env service=${service} ${key}=<redacted>"
    return 0
  fi
  curl -fsS -m 60 -X PUT \
    "${RENDER_API_BASE}/services/${service}/env-vars/${key}" \
    -H "Authorization: Bearer ${RENDER_API_KEY}" \
    -H "Content-Type: application/json" \
    --data "$body" >/dev/null
  log "render env set service=${service} key=${key}"
}

render_deploy_for() {
  local service="$1" response
  require_env RENDER_API_KEY
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] render deploy service=${service}"
    printf 'dry-run-deploy'
    return 0
  fi
  response="$(curl -fsS -m 60 -X POST \
    "${RENDER_API_BASE}/services/${service}/deploys" \
    -H "Authorization: Bearer ${RENDER_API_KEY}" \
    -H "Content-Type: application/json" \
    --data '{"clearCache":"do_not_clear"}')"
  printf '%s' "$response" | jq -r '.id // .deploy.id // empty'
}

render_wait_deploy_for() {
  local service="$1" deploy_id="$2" i status
  [ -n "$deploy_id" ] || die "missing deploy id"
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] wait deploy ${deploy_id}"
    return 0
  fi
  for i in $(seq 1 120); do
    status="$(curl -fsS -m 30 \
      "${RENDER_API_BASE}/services/${service}/deploys/${deploy_id}" \
      -H "Authorization: Bearer ${RENDER_API_KEY}" \
      | jq -r '.status // .deploy.status // empty')"
    case "$status" in
      live) log "deploy ${deploy_id} is live"; return 0 ;;
      build_failed|update_failed|pre_deploy_failed|canceled|cancelled|deactivated)
        die "deploy ${deploy_id} ended as ${status}" ;;
    esac
    sleep 5
  done
  die "deploy ${deploy_id} timed out after 10 minutes"
}

wait_health() {
  local url="${HEALTHCHECK_URL:-https://${API_HOST:-kmjoptical.onrender.com}/api/health}" i
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] health check ${url}"
    return 0
  fi
  for i in $(seq 1 60); do
    if curl -fsS -m 10 "$url" >/dev/null 2>&1; then
      log "health ok ${url}"
      return 0
    fi
    sleep 5
  done
  die "health check failed: ${url}"
}

# --- Email (Resend) --------------------------------------------------------

send_email() {
  local subject="$1" text="${2:-}" body
  if [ -z "${RESEND_API_KEY:-}" ] || [ -z "${ALERT_EMAIL_TO:-}" ]; then
    log "WARN: email not configured (RESEND_API_KEY/ALERT_EMAIL_TO); skipping: ${subject}"
    return 0
  fi
  body="$(jq -cn \
    --arg from "${ALERT_EMAIL_FROM:-onboarding@resend.dev}" \
    --arg to "$ALERT_EMAIL_TO" \
    --arg subject "$subject" \
    --arg text "$text" \
    '{from:$from,to:[$to],subject:$subject,text:$text}')"
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] email: ${subject}"
    return 0
  fi
  if ! curl -fsS -m 30 -X POST "${RESEND_API_BASE}/emails" \
    -H "Authorization: Bearer ${RESEND_API_KEY}" \
    -H "Content-Type: application/json" \
    --data "$body" >/dev/null; then
    log "WARN: failed to send email: ${subject}"
    return 0
  fi
  log "email sent: ${subject}"
}

# --- State in object storage (Render cron has no persistent disk) ----------

state_available() {
  if [ "${STORAGE_BACKEND:-local}" = "local" ]; then
    [ -d "${STORAGE_LOCAL_DIR:-/backups}" ] || return 1
    return 0
  fi
  [ -n "${R2_ACCESS_KEY_ID:-}" ] &&
    [ -n "${R2_SECRET_ACCESS_KEY:-}" ] &&
    [ -n "${R2_ENDPOINT:-}" ]
}

state_get_object() {
  local object="$1" dest="$2"
  rm -f "$dest"
  state_available || return 0
  ( configure_storage && storage_get "$object" "$dest" ) >/dev/null 2>&1 || true
}

state_put_object() {
  local src="$1" object="$2"
  state_available || return 0
  if ( configure_storage && storage_put "$src" "$object" ) >/dev/null 2>&1; then
    return 0
  fi
  log "WARN: could not write ${object} to backup storage"
  return 1
}

# Server-side copy when the backend supports it; avoids downloading the dump
# just to archive it. Falls back to get+put.
storage_copy() {
  local src_object="$1" dest_object="$2"
  configure_storage
  if [ "${STORAGE_BACKEND:-local}" != "local" ]; then
    local remote="${STORAGE_S3_DEST%%:*}"
    rclone copyto "${remote}:${STORAGE_S3_DEST#*:}/${src_object}" \
      "${remote}:${STORAGE_S3_DEST#*:}/${dest_object}" \
      "${RCLONE_FLAGS[@]}" >/dev/null
    return 0
  fi
  local tmp="$TMP_DIR/copy.$$.bin"
  storage_get "$src_object" "$tmp"
  storage_put "$tmp" "$dest_object"
  rm -f "$tmp"
}

# Echoes "<active> <standby>" slots (A/B).
rotation_load() {
  local tmp="$STATE_DIR/rotation.json" active="${ACTIVE_SLOT:-A}" standby=""
  state_get_object "$ROTATION_OBJECT" "$tmp"
  if [ -s "$tmp" ]; then
    active="$(jq -r '.active // "A"' "$tmp" 2>/dev/null || printf 'A')"
    standby="$(jq -r '.standby // ""' "$tmp" 2>/dev/null || true)"
  fi
  if [ -z "$standby" ]; then
    if [ "$active" = "A" ]; then standby="B"; else standby="A"; fi
  fi
  printf '%s %s' "$active" "$standby"
}

# Resolve the per-slot variables (A/B) without eval'ing user input.
project_for_slot() {
  local name="NEON_PROJECT_ID_$1"
  printf '%s' "${!name:-}"
}

pooled_url_for_slot() {
  local name="DATABASE_URL_$1"
  printf '%s' "${!name:-}"
}

unpooled_url_for_slot() {
  local name="DATABASE_URL_UNPOOLED_$1"
  printf '%s' "${!name:-}"
}

rotation_save() {
  local active="$1" standby="$2" tmp="$STATE_DIR/rotation.json"
  jq -n --arg a "$active" --arg s "$standby" --arg ts "$(now_utc)" \
    '{active:$a,standby:$s,updatedAt:$ts}' >"$tmp"
  state_put_object "$tmp" "$ROTATION_OBJECT" || return 1
  log "rotation saved active=${active} standby=${standby}"
}
