#!/usr/bin/env bash
set -Eeuo pipefail

log() {
  printf '%s %s\n' "[$(date -u +%Y-%m-%dT%H:%M:%SZ)]" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

mask_conn() {
  local value="${1:-}"
  printf '%s' "$value" | sed -E 's#(postgres(ql)?|rediss?)://[^@/]*@#\1://***@#'
}

now_utc() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

tool_version() {
  "$1" --version | awk '{print $NF}'
}

version_major() {
  local version="$1"
  printf '%s' "${version%%.*}"
}

server_version_num() {
  local url="$1"
  local num
  num="$(psql "$url" -X -v ON_ERROR_STOP=1 -Atq -c "SELECT current_setting('server_version_num');")" \
    || die "cannot query PostgreSQL server version"
  case "$num" in
    ''|*[!0-9]*) die "unexpected PostgreSQL server_version_num: $num" ;;
  esac
  printf '%s' "$num"
}

server_version_text() {
  local url="$1"
  psql "$url" -X -v ON_ERROR_STOP=1 -Atq -c "SELECT current_setting('server_version');" \
    || die "cannot query PostgreSQL server version"
}

archive_source_major() {
  local archive="$1"
  local major
  major="$(pg_restore --list "$archive" 2>/dev/null \
    | sed -nE 's/.*Dumped from database version:? *([0-9]+).*/\1/p' \
    | head -n 1)"
  [ -n "$major" ] || die "cannot determine source PostgreSQL major from archive"
  printf '%s' "$major"
}

check_source_version() {
  local url="$1"
  require_cmd pg_dump
  require_cmd pg_restore
  require_cmd psql

  local client_version client_major server_num server_major server_text
  client_version="$(tool_version pg_dump)"
  client_major="$(version_major "$client_version")"
  server_num="$(server_version_num "$url")"
  server_major=$((server_num / 10000))
  server_text="$(server_version_text "$url")"

  log "version check: pg_dump=${client_version} source=${server_text} (${server_num})"
  if [ "$client_major" -lt "$server_major" ]; then
    die "pg_dump ${client_version} is older than source PostgreSQL ${server_major}; use matching or newer client tools"
  fi
  if [ "$(version_major "$(tool_version pg_restore)")" -lt "$server_major" ]; then
    die "pg_restore $(tool_version pg_restore) is older than source PostgreSQL ${server_major}"
  fi

  PG_DUMP_VERSION="$client_version"
  PG_CLIENT_MAJOR="$client_major"
  SOURCE_SERVER_VERSION="$server_text"
  SOURCE_SERVER_VERSION_NUM="$server_num"
  export PG_DUMP_VERSION PG_CLIENT_MAJOR SOURCE_SERVER_VERSION SOURCE_SERVER_VERSION_NUM
}

check_restore_version() {
  local archive="$1"
  local target_url="$2"
  require_cmd pg_restore
  require_cmd psql

  local dump_major restore_version restore_major target_num target_major target_text
  dump_major="$(archive_source_major "$archive")"
  restore_version="$(tool_version pg_restore)"
  restore_major="$(version_major "$restore_version")"
  target_num="$(server_version_num "$target_url")"
  target_major=$((target_num / 10000))
  target_text="$(server_version_text "$target_url")"

  log "restore version check: archive_source=${dump_major} pg_restore=${restore_version} target=${target_text} (${target_num})"
  if [ "$restore_major" -lt "$dump_major" ]; then
    die "pg_restore ${restore_version} is older than archive source PostgreSQL ${dump_major}"
  fi
  if [ "$target_major" -lt "$dump_major" ]; then
    if [ "${ALLOW_TARGET_OLDER_VERSION:-0}" = "1" ]; then
      log "WARN: target PostgreSQL ${target_major} is older than archive source ${dump_major}; continuing because ALLOW_TARGET_OLDER_VERSION=1"
    else
      die "target PostgreSQL ${target_major} is older than archive source ${dump_major}; use a matching or newer target"
    fi
  fi

  PG_RESTORE_VERSION="$restore_version"
  export PG_RESTORE_VERSION
}

RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
WORK_DIR="${WORK_DIR:-/work}"
STATE_DIR="${STATE_DIR:-$WORK_DIR/state}"
TMP_DIR="${TMP_DIR:-$WORK_DIR/tmp}"
START_EPOCH="$(date +%s)"
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-30}"
PG_CLIENT_MAJOR=""
PG_DUMP_VERSION=""
PG_RESTORE_VERSION=""
SOURCE_SERVER_VERSION=""
SOURCE_SERVER_VERSION_NUM=""
REQUIRE_REDIS_LOCK="${REQUIRE_REDIS_LOCK:-0}"
RCLONE_FLAGS=(--log-level ERROR --retries 3 --low-level-retries 10 --contimeout 30s --timeout 5m)

mkdir -p "$STATE_DIR" "$TMP_DIR"
chmod 700 "$STATE_DIR" "$TMP_DIR" 2>/dev/null || true

STORAGE_BACKEND="${STORAGE_BACKEND:-local}"
STORAGE_LOCAL_DIR="${STORAGE_LOCAL_DIR:-/backups}"
STORAGE_S3_DEST="${STORAGE_S3_DEST:-}"
R2_BUCKET="${R2_BUCKET:-}"
R2_ACCOUNT_ID="${R2_ACCOUNT_ID:-}"
R2_ENDPOINT="${R2_ENDPOINT:-${R2_ACCOUNT_ID:+https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com}}"
R2_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID:-}"
R2_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY:-}"
RCLONE_REMOTE="${RCLONE_REMOTE:-r2}"

if [ -z "$STORAGE_S3_DEST" ] && [ -n "$R2_BUCKET" ]; then
  STORAGE_S3_DEST="${RCLONE_REMOTE}:${R2_BUCKET}"
fi

configure_storage() {
  case "$STORAGE_BACKEND" in
    local)
      mkdir -p "$STORAGE_LOCAL_DIR"
      ;;
    s3)
      require_cmd rclone
      [ -n "$STORAGE_S3_DEST" ] || die "STORAGE_S3_DEST or R2_BUCKET is required for s3 storage"
      [ -n "$R2_ACCESS_KEY_ID" ] || die "R2_ACCESS_KEY_ID is required for s3 storage"
      [ -n "$R2_SECRET_ACCESS_KEY" ] || die "R2_SECRET_ACCESS_KEY is required for s3 storage"
      [ -n "$R2_ENDPOINT" ] || die "R2_ENDPOINT or R2_ACCOUNT_ID is required for s3 storage"
      case "$STORAGE_S3_DEST" in
        *[[:space:]]*) die "STORAGE_S3_DEST must not contain whitespace" ;;
      esac
      if [ -n "$R2_BUCKET" ]; then
        [[ "$R2_BUCKET" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] \
          || die "R2_BUCKET must be 3-63 lowercase letters, numbers, or hyphens and start/end alphanumeric"
      fi
      case "$R2_ENDPOINT" in
        https://*) ;;
        *) log "WARN: R2_ENDPOINT does not use https" ;;
      esac
      local remote="${STORAGE_S3_DEST%%:*}"
      [ "$remote" != "$STORAGE_S3_DEST" ] || die "STORAGE_S3_DEST must use the form remote:bucket/path"
      local cfg
      cfg="RCLONE_CONFIG_$(printf '%s' "$remote" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_')"
      export "${cfg}_TYPE=s3"
      export "${cfg}_PROVIDER=Cloudflare"
      export "${cfg}_ACCESS_KEY_ID=$R2_ACCESS_KEY_ID"
      export "${cfg}_SECRET_ACCESS_KEY=$R2_SECRET_ACCESS_KEY"
      export "${cfg}_ENDPOINT=$R2_ENDPOINT"
      export "${cfg}_REGION=auto"
      ;;
    *)
      die "unsupported STORAGE_BACKEND: $STORAGE_BACKEND"
      ;;
  esac
}

storage_uri() {
  local rel="${1#/}"
  case "$STORAGE_BACKEND" in
    local)
      printf '%s/%s' "${STORAGE_LOCAL_DIR%/}" "$rel"
      ;;
    s3)
      printf '%s/%s' "${STORAGE_S3_DEST%/}" "$rel"
      ;;
    *)
      die "unsupported STORAGE_BACKEND: $STORAGE_BACKEND"
      ;;
  esac
}

storage_put() {
  local src="$1"
  local rel="${2#/}"
  local dest
  dest="$(storage_uri "$rel")"
  [ -f "$src" ] || die "storage_put missing source: $src"
  if [ "$STORAGE_BACKEND" = "local" ]; then
    mkdir -p "$(dirname "$dest")"
    cp -f "$src" "$dest"
  else
    rclone copyto "$src" "$dest" "${RCLONE_FLAGS[@]}"
  fi
}

storage_get() {
  local rel="${1#/}"
  local dest="$2"
  local src
  src="$(storage_uri "$rel")"
  mkdir -p "$(dirname "$dest")"
  if [ "$STORAGE_BACKEND" = "local" ]; then
    cp -f "$src" "$dest"
  else
    rclone copyto "$src" "$dest" "${RCLONE_FLAGS[@]}"
  fi
}

storage_size() {
  local rel="${1#/}"
  local src
  src="$(storage_uri "$rel")"
  if [ "$STORAGE_BACKEND" = "local" ]; then
    stat -c '%s' "$src"
  else
    rclone lsl "$src" "${RCLONE_FLAGS[@]}" | awk 'NR==1 {print $1}'
  fi
}

storage_check() {
  local uri
  uri="$(storage_uri "")"
  if [ "$STORAGE_BACKEND" = "local" ]; then
    [ -d "$STORAGE_LOCAL_DIR" ] || die "local storage directory does not exist: $STORAGE_LOCAL_DIR"
    [ -w "$STORAGE_LOCAL_DIR" ] || die "local storage directory is not writable: $STORAGE_LOCAL_DIR"
    log "storage check: local ${STORAGE_LOCAL_DIR} writable"
  else
    rclone lsd "$uri" "${RCLONE_FLAGS[@]}" >/dev/null \
      || die "cannot list R2 bucket/path; check bucket, endpoint, and credentials"
    log "storage check: R2 bucket/path reachable"
  fi
}

storage_list() {
  local prefix="${1#/}"
  prefix="${prefix%/}"
  local base
  base="$(storage_uri "$prefix")"
  if [ "$STORAGE_BACKEND" = "local" ]; then
    [ -d "$base" ] || return 0
    (cd "$base" && find . -type f | sed 's#^\./##') | sed "s#^#${prefix}/#" | sort
  else
    rclone lsf "$base" --files-only -R "${RCLONE_FLAGS[@]}" 2>/dev/null | sed "s#^#${prefix}/#" | sort || true
  fi
}

storage_latest() {
  local prefix="${1#/}"
  prefix="${prefix%/}"
  storage_list "$prefix" | grep -E '\.dump\.age$' | tail -n 1 || true
}

storage_retention() {
  local prefix="${1#/}"
  prefix="${prefix%/}"
  local days="$2"
  local base
  base="$(storage_uri "$prefix")"
  if [ "$STORAGE_BACKEND" = "local" ]; then
    [ -d "$base" ] || return 0
    find "$base" -type f -mtime +"$days" -exec rm -f {} \; 2>/dev/null || true
  else
    rclone delete "$base" --min-age "${days}d" "${RCLONE_FLAGS[@]}" >/dev/null 2>&1 \
      || die "R2 retention deletion failed for ${prefix}"
    rclone rmdirs "$base" --leave-root "${RCLONE_FLAGS[@]}" >/dev/null 2>&1 \
      || die "R2 retention cleanup failed for ${prefix}"
  fi
}

sha256_of() {
  sha256sum "$1" | awk '{print $1}'
}

write_checksum_sidecar() {
  local file="$1"
  local dir
  dir="$(dirname "$file")"
  local name
  name="$(basename "$file")"
  (cd "$dir" && sha256sum "$name" > "${name}.sha256")
}

verify_checksum_sidecar() {
  local file="$1"
  local dir
  dir="$(dirname "$file")"
  local name
  name="$(basename "$file")"
  [ -f "$dir/${name}.sha256" ] || die "checksum sidecar not found for $name"
  (cd "$dir" && sha256sum -c "${name}.sha256")
}

verify_sha_equals() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(sha256_of "$file")"
  [ "$actual" = "$expected" ] || die "checksum mismatch for $(basename "$file")"
}

age_recipient_args() {
  local recipients="${AGE_RECIPIENTS:-${AGE_RECIPIENT:-}}"
  [ -n "$recipients" ] || die "AGE_RECIPIENTS (or AGE_RECIPIENT) is required"
  local -a args=()
  local -a _list=()
  local recipient
  IFS=',' read -r -a _list <<< "$recipients"
  for recipient in "${_list[@]}"; do
    recipient="${recipient//[[:space:]]/}"
    [ -n "$recipient" ] || continue
    args+=(-r "$recipient")
  done
  [ "${#args[@]}" -gt 0 ] || die "no valid age recipients configured"
  printf '%s\n' "${args[@]}"
}

encrypt_file() {
  local input="$1"
  local output="$2"
  require_cmd age
  [ -f "$input" ] || die "encrypt input missing: $input"
  local -a rargs=()
  while IFS= read -r line; do
    [ -n "$line" ] && rargs+=("$line")
  done < <(age_recipient_args)
  age "${rargs[@]}" -o "$output" "$input"
}

decrypt_file() {
  local input="$1"
  local output="$2"
  require_cmd age
  local identity="${AGE_IDENTITY_FILE:-}"
  [ -n "$identity" ] || die "AGE_IDENTITY_FILE is required for decryption"
  [ -f "$identity" ] || die "age identity file not found"
  [ -f "$input" ] || die "decrypt input missing: $input"
  age -d -i "$identity" -o "$output" "$input"
}

LOCK_MODE=""
LOCK_ACQUIRED=0
LOCK_FD=9
BACKUP_LOCK_KEY="${BACKUP_LOCK_KEY:-kmj:backup:lock}"
BACKUP_LOCK_TTL_MS="${BACKUP_LOCK_TTL_MS:-7200000}"
REDIS_CLI_ARGS=()

url_decode() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//%/\\x}"
  printf '%b' "$value"
}

redis_prepare() {
  local url="$1"
  local proto="${url%%://*}"
  local rest="${url#*://}"
  local authority="${rest%%/*}"
  local userinfo=""
  if [[ "$authority" == *"@"* ]]; then
    userinfo="${authority%@*}"
    authority="${authority##*@}"
  fi
  local host="${authority%:*}"
  local port="${authority##*:}"
  [ "$port" = "$authority" ] && port="6379"
  local user=""
  local pass=""
  if [ -n "$userinfo" ]; then
    if [[ "$userinfo" == *":"* ]]; then
      user="$(url_decode "${userinfo%%:*}")"
      pass="$(url_decode "${userinfo#*:}")"
    else
      pass="$(url_decode "$userinfo")"
    fi
  fi
  REDIS_CLI_ARGS=(-h "$host" -p "$port")
  [ "$proto" = "rediss" ] && REDIS_CLI_ARGS+=(--tls)
  [ -n "$user" ] && [ "$user" != "default" ] && REDIS_CLI_ARGS+=(--user "$user")
  if [ -n "$pass" ]; then
    export REDISCLI_AUTH="$pass"
  else
    unset REDISCLI_AUTH || true
  fi
}

acquire_lock() {
  if [ -n "${REDIS_URL:-}" ] && command -v redis-cli >/dev/null 2>&1; then
    redis_prepare "$REDIS_URL"
    local ping
    ping="$(redis-cli "${REDIS_CLI_ARGS[@]}" PING 2>/dev/null || true)"
    if [ "$ping" = "PONG" ]; then
      local result
      result="$(redis-cli "${REDIS_CLI_ARGS[@]}" SET "$BACKUP_LOCK_KEY" "$RUN_ID" NX PX "$BACKUP_LOCK_TTL_MS" 2>/dev/null || true)"
      if [ "$result" = "OK" ]; then
        LOCK_MODE="redis"
        LOCK_ACQUIRED=1
        log "lock acquired mode=redis key=${BACKUP_LOCK_KEY} ttl_ms=${BACKUP_LOCK_TTL_MS}"
        return 0
      fi
      log "lock key is already held: ${BACKUP_LOCK_KEY}"
      return 1
    fi
    if [ "$REQUIRE_REDIS_LOCK" = "1" ]; then
      die "REQUIRE_REDIS_LOCK=1 but Redis is unavailable"
    fi
    log "WARN: redis lock backend unavailable; falling back to flock"
  elif [ "$REQUIRE_REDIS_LOCK" = "1" ]; then
    die "REQUIRE_REDIS_LOCK=1 but REDIS_URL is not set or redis-cli is unavailable"
  fi

  exec 9>"$STATE_DIR/backup.lock"
  if flock -n 9; then
    LOCK_MODE="flock"
    LOCK_ACQUIRED=1
    log "lock acquired mode=flock"
    return 0
  fi
  log "flock is already held: ${STATE_DIR}/backup.lock"
  return 1
}

release_lock() {
  [ "$LOCK_ACQUIRED" = "1" ] || return 0
  if [ "$LOCK_MODE" = "redis" ]; then
    redis_prepare "$REDIS_URL"
    redis-cli "${REDIS_CLI_ARGS[@]}" EVAL \
      "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) else return 0 end" \
      1 "$BACKUP_LOCK_KEY" "$RUN_ID" >/dev/null 2>&1 || true
  else
    flock -u 9 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
  fi
  LOCK_ACQUIRED=0
}

hc_ping() {
  local suffix="${1:-}"
  local url="${HEALTHCHECKS_PING_URL:-}"
  [ -n "$url" ] || return 0
  curl -fsS -m 10 -o /dev/null "${url}${suffix}" >/dev/null 2>&1 || true
}

notify_webhook() {
  local message="$1"
  local url="${NOTIFY_WEBHOOK_URL:-}"
  [ -n "$url" ] || return 0
  curl -fsS -m 10 -o /dev/null -X POST "$url" \
    -H "Content-Type: application/json" \
    --data "$(jq -cn --arg text "$message" '{text:$text,content:$text}')" >/dev/null 2>&1 || true
}

write_status() {
  local status="$1"
  local message="${2:-}"
  local update_latest="${3:-1}"
  local file="${BACKUP_OBJECT:-}"
  local daily_file="${BACKUP_DAILY_OBJECT:-}"
  local sha="${BACKUP_SHA256:-}"
  local size="${BACKUP_SIZE:-0}"
  local duration=$(( $(date +%s) - START_EPOCH ))
  local status_file="$STATE_DIR/status-${RUN_ID}.json"

  jq -cn \
    --arg runId "$RUN_ID" \
    --arg status "$status" \
    --arg message "$message" \
    --arg file "$file" \
    --arg dailyFile "$daily_file" \
    --arg sha256 "$sha" \
    --arg timestamp "$(now_utc)" \
    --arg backend "$STORAGE_BACKEND" \
    --arg stage "${BACKUP_STAGE:-unknown}" \
    --arg sourceServerVersion "${SOURCE_SERVER_VERSION:-}" \
    --arg sourceServerVersionNum "${SOURCE_SERVER_VERSION_NUM:-}" \
    --arg pgDumpVersion "${PG_DUMP_VERSION:-}" \
    --argjson sizeBytes "$size" \
    --argjson durationSeconds "$duration" \
    '{runId:$runId,status:$status,message:$message,file:$file,dailyFile:$dailyFile,sha256:$sha256,timestamp:$timestamp,storageBackend:$backend,stage:$stage,sourceServerVersion:$sourceServerVersion,sourceServerVersionNum:$sourceServerVersionNum,pgDumpVersion:$pgDumpVersion,sizeBytes:$sizeBytes,durationSeconds:$durationSeconds}' \
    > "$status_file"

  local rc=0
  if [ "$update_latest" = "1" ]; then
    ( storage_put "$status_file" "status/latest.json" ) 2>/dev/null \
      || { log "WARN: could not upload status/latest.json"; rc=1; }
  fi
  ( storage_put "$status_file" "status/history/${RUN_ID}.json" ) 2>/dev/null \
    || log "WARN: could not upload status history"
  return "$rc"
}

retention_run() {
  storage_retention "hourly" "${HOURLY_RETENTION_DAYS:-7}"
  storage_retention "daily" "${DAILY_RETENTION_DAYS:-30}"
  storage_retention "status/history" "${STATUS_RETENTION_DAYS:-30}"
  log "retention complete (hourly=${HOURLY_RETENTION_DAYS:-7}d daily=${DAILY_RETENTION_DAYS:-30}d)"
}
