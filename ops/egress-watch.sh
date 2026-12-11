#!/usr/bin/env bash
#
# Neon egress watcher.
#
# Polls the Free-plan-safe project detail endpoint for `data_transfer_bytes`,
# emails at each configured threshold, and (at the switch percentage) hands off
# to cutover.sh, which moves the app to the standby Neon project.
#
# Usage:
#   egress-watch.sh                 # respects DRY_RUN (default: dry run)
#   egress-watch.sh --print         # one-line JSON summary, read-only
#   egress-watch.sh --cutover       # force the cutover path (still dry unless --live)
#   egress-watch.sh --live          # allow real emails/Render/DB actions
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-ops.sh
source "$SCRIPT_DIR/lib-ops.sh"

LIMIT="${NEON_FREE_TRANSFER_LIMIT_BYTES:-5000000000}"
THRESHOLDS="${EGRESS_THRESHOLDS:-50,60,70,80,90,95}"
SWITCH_PCT="${EGRESS_SWITCH_PCT:-90}"
AUTO_CUTOVER="${EGRESS_AUTO_CUTOVER:-1}"

PRINT_ONLY=0
FORCE_CUTOVER=0

usage() {
  cat >&2 <<'EOF'
Usage: egress-watch.sh [options]

Options:
  --print      Print a JSON summary and exit (no email, no state change)
  --cutover    Force the cutover branch even below the switch percentage
  --live       Perform real actions (default is dry-run)
  --dry-run    Explicitly stay in dry-run mode
  -h, --help   Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --print) PRINT_ONLY=1; shift ;;
    --cutover) FORCE_CUTOVER=1; shift ;;
    --live) DRY_RUN=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

materialize_age_identity

read -r ACTIVE_SLOT STANDBY_SLOT <<<"$(rotation_load)"
PROJECT_ID="$(project_for_slot "$ACTIVE_SLOT")"
[ -n "$PROJECT_ID" ] || die "NEON_PROJECT_ID_${ACTIVE_SLOT} is required (active slot: ${ACTIVE_SLOT})"

STATE_FILE="$STATE_DIR/egress-state.json"
STATE_KEY="${ACTIVE_SLOT}:${PROJECT_ID}"

project_json="$(neon_project_json "$PROJECT_ID")"
used="$(printf '%s' "$project_json" | jq -r '.project.data_transfer_bytes // .project.dataTransferBytes // empty')"
period="$(printf '%s' "$project_json" | jq -r '.project.consumption_period_start // .project.consumptionPeriodStart // "unknown"')"

case "$used" in
  ''|*[!0-9]*)
    die "Neon did not return data_transfer_bytes for ${PROJECT_ID} (got: ${used:-empty}); check NEON_API_KEY"
    ;;
esac

pct="$(awk -v u="$used" -v l="$LIMIT" 'BEGIN{
  if (l <= 0) { printf "0.00" } else { printf "%.2f", (u/l)*100 }
}')"

if [ "$PRINT_ONLY" = "1" ]; then
  jq -cn \
    --arg slot "$ACTIVE_SLOT" \
    --arg project "$PROJECT_ID" \
    --arg period "$period" \
    --argjson used "$used" \
    --argjson limit "$LIMIT" \
    --argjson percent "$pct" \
    '{slot:$slot,project:$project,billingPeriodStart:$period,usedBytes:$used,limitBytes:$limit,percent:$percent,switchPercent:('"$SWITCH_PCT"')}'
  exit 0
fi

require_durable_state

# --- load threshold state ---------------------------------------------------
state_get_object "$EGRESS_OBJECT" "$STATE_FILE"

state_period="unknown"
state_key=""
fired="[]"
cutover_done="false"
if [ -s "$STATE_FILE" ] && jq -e . >/dev/null 2>&1 <"$STATE_FILE"; then
  state_period="$(jq -r '.period // "unknown"' "$STATE_FILE")"
  state_key="$(jq -r '.key // ""' "$STATE_FILE")"
  fired="$(jq -c '.fired // []' "$STATE_FILE")"
  cutover_done="$(jq -r '.cutover // false' "$STATE_FILE")"
fi

if [ "$state_period" != "$period" ] || [ "$state_key" != "$STATE_KEY" ]; then
  log "new billing period or active slot (${STATE_KEY} @ ${period}); resetting thresholds"
  fired="[]"
  cutover_done="false"
fi

# --- threshold emails -------------------------------------------------------
alerts_sent=0
IFS=',' read -r -a threshold_list <<<"$THRESHOLDS"
for threshold in "${threshold_list[@]}"; do
  threshold="${threshold//[[:space:]]/}"
  [ -n "$threshold" ] || continue
  if ! awk -v p="$pct" -v t="$threshold" 'BEGIN{exit !(p>=t)}'; then
    continue
  fi
  if jq -e --argjson t "$threshold" 'index($t) != null' <<<"$fired" >/dev/null; then
    continue
  fi

  if [ "$threshold" -ge "$SWITCH_PCT" ]; then
    action="Automatic cutover to the standby project is armed at ${SWITCH_PCT}%. If you are reading this, the switch either just ran or is about to run."
  else
    action="No action is needed yet. The switch happens at ${SWITCH_PCT}%."
  fi

  subject="[KMJ ERP] Neon egress at ${threshold}% (slot ${ACTIVE_SLOT})"
  body="Neon project: ${PROJECT_ID}
Slot: ${ACTIVE_SLOT} (standby: ${STANDBY_SLOT})
Used: $(human_bytes "$used") of $(human_bytes "$LIMIT") = ${pct}%
Billing period started: ${period}

${action}
At 100% Neon suspends the compute and the app goes down, so do not ignore the ${SWITCH_PCT}% mail."

  send_email "$subject" "$body"
  fired="$(jq -c --argjson t "$threshold" '. + [$t] | unique' <<<"$fired")"
  alerts_sent=$((alerts_sent + 1))
done

# --- quota exhausted --------------------------------------------------------
if awk -v u="$used" -v l="$LIMIT" 'BEGIN{exit !(l > 0 && u >= l)}'; then
  if ! jq -e 'index("exhausted") != null' <<<"$fired" >/dev/null; then
    send_email \
      "[KMJ ERP] Neon egress EXHAUSTED on slot ${ACTIVE_SLOT}" \
      "Project ${PROJECT_ID} has used $(human_bytes "$used") of a $(human_bytes "$LIMIT") allowance.
Neon suspends the compute at 100%. The app is down or about to go down.
Run ops/cutover.sh --force --live as soon as the standby has room, or upgrade the plan."
    fired="$(jq -c '. + ["exhausted"] | unique' <<<"$fired")"
    alerts_sent=$((alerts_sent + 1))
  fi
fi

# --- cutover ----------------------------------------------------------------
should_cutover=0
if [ "$FORCE_CUTOVER" = "1" ]; then
  should_cutover=1
elif awk -v p="$pct" -v s="$SWITCH_PCT" 'BEGIN{exit !(p>=s)}' && [ "$cutover_done" != "true" ]; then
  should_cutover=1
fi
if [ "$AUTO_CUTOVER" != "1" ] && [ "$FORCE_CUTOVER" != "1" ]; then
  should_cutover=0
fi

if [ "$should_cutover" = "1" ]; then
  log "egress ${pct}% >= switch ${SWITCH_PCT}%: starting cutover (dry_run=${DRY_RUN})"
  if "$SCRIPT_DIR/cutover.sh" --reason "egress ${pct}% (${used} bytes of ${LIMIT}) on slot ${ACTIVE_SLOT}"; then
    if [ "$DRY_RUN" = "1" ]; then
      log "[dry-run] cutover reported success; state left unchanged"
    else
      # cutover.sh flipped rotation.json; re-read it and reset this period's
      # threshold bookkeeping for the newly active project.
      read -r ACTIVE_SLOT STANDBY_SLOT <<<"$(rotation_load)"
      PROJECT_ID="$(project_for_slot "$ACTIVE_SLOT")"
      STATE_KEY="${ACTIVE_SLOT}:${PROJECT_ID}"
      fired="[]"
      cutover_done="false"
      project_json="$(neon_project_json "$PROJECT_ID")"
      used="$(printf '%s' "$project_json" | jq -r '.project.data_transfer_bytes // .project.dataTransferBytes // 0')"
      period="$(printf '%s' "$project_json" | jq -r '.project.consumption_period_start // .project.consumptionPeriodStart // "unknown"')"
      pct="$(awk -v u="$used" -v l="$LIMIT" 'BEGIN{ if (l <= 0) printf "0.00"; else printf "%.2f", (u/l)*100 }')"
      log "now watching slot ${ACTIVE_SLOT} project ${PROJECT_ID} at ${pct}%"
    fi
  else
    # cutover.sh already emailed the failure and rolled maintenance back.
    log "ERROR: cutover failed; staying on slot ${ACTIVE_SLOT}"
  fi
fi

# --- persist ----------------------------------------------------------------
jq -n \
  --arg period "$period" \
  --arg key "$STATE_KEY" \
  --argjson fired "$fired" \
  --argjson cutover "$cutover_done" \
  --arg ts "$(now_utc)" \
  --argjson used "$used" \
  --argjson pct "$pct" \
  --arg project "$PROJECT_ID" \
  --arg slot "$ACTIVE_SLOT" \
  '{period:$period,key:$key,fired:$fired,cutover:$cutover,lastCheck:$ts,lastBytes:$used,lastPercent:$pct,project:$project,slot:$slot}' \
  >"$STATE_FILE"
state_put_object "$STATE_FILE" "$EGRESS_OBJECT" || true

log "slot=${ACTIVE_SLOT} project=${PROJECT_ID} used=$(human_bytes "$used")/${LIMIT} (${pct}%) alerts=${alerts_sent} cutover=${cutover_done}"
