#!/usr/bin/env bash
# Shared helpers for Linux backup jobs

set -euo pipefail

BACKUP_ETC="${BACKUP_ETC:-/etc/backups}"
BACKUP_LOG_DIR="${BACKUP_LOG_DIR:-/var/log/vfp-backup}"
BACKUP_STATE_DIR="${BACKUP_STATE_DIR:-/var/lib/vfp-backup/status}"
BACKUP_RUNNING_DIR="${BACKUP_RUNNING_DIR:-/var/lib/vfp-backup/running}"
BACKUP_STAGING_DIR="${BACKUP_STAGING_DIR:-/var/lib/vfp-backup/staging}"
BACKUP_LOCK_DIR="${BACKUP_LOCK_DIR:-/run/lock/vfp-backup}"

# Load global defaults if present
if [[ -f "$BACKUP_ETC/backup.conf" ]]; then
  # shellcheck disable=SC1091
  source "$BACKUP_ETC/backup.conf"
fi

VERIFY_ARCHIVE="${VERIFY_ARCHIVE:-1}"
LOCK_WAIT_SECS="${LOCK_WAIT_SECS:-300}"
TAR_CHANGE_RETRIES="${TAR_CHANGE_RETRIES:-1}"
TAR_CHANGE_RETRY_DELAY="${TAR_CHANGE_RETRY_DELAY:-5}"
SQL_READY_WAIT_SECS="${SQL_READY_WAIT_SECS:-180}"
CIFS_UID="${CIFS_UID:-1000}"
CIFS_GID="${CIFS_GID:-1000}"

mkdir -p "$BACKUP_LOG_DIR" "$BACKUP_STATE_DIR" "$BACKUP_RUNNING_DIR" "$BACKUP_STAGING_DIR" "$BACKUP_LOCK_DIR"

elapsed() {
  local duration="$1"
  printf '%dm %02ds' $((duration / 60)) $((duration % 60))
}

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG"
}

loud() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG"
}

# Pick pigz (multi-threaded gzip, 100% .tar.gz compatible) if installed
tar_compress_args() {
  if command -v pigz >/dev/null 2>&1; then
    printf '%s\n' "-I" "pigz"
  else
    printf '%s\n' "-z"
  fi
}

# Create a .tar.gz archive for live files (e.g. active VFP DBFs).
# GNU tar exit codes:
#   0   = clean success
#   1   = non-fatal warning ("file changed as we read it", etc.) — retries up to
#         TAR_CHANGE_RETRIES times for a clean snapshot, then accepts with warning
#   >=2 = fatal error (missing/unreadable file, I/O or compressor failure)
# Sets TAR_LAST_RC and TAR_HAD_LIVE_CHANGES (0 or 1).
TAR_LAST_RC=0
TAR_HAD_LIVE_CHANGES=0

tar_create_live_safe() {
  local archive="$1"
  shift

  local -a tar_comp=()
  mapfile -t tar_comp < <(tar_compress_args)

  local attempt=0
  local max_attempts=$((TAR_CHANGE_RETRIES + 1))
  TAR_LAST_RC=0
  TAR_HAD_LIVE_CHANGES=0

  while (( attempt < max_attempts )); do
    ((attempt++)) || true
    rm -f "$archive"

    local rc=0
    tar -cf "$archive" "${tar_comp[@]}" "$@" >> "$LOG" 2>&1 || rc=$?
    TAR_LAST_RC="$rc"

    if [[ "$rc" -eq 0 ]]; then
      TAR_HAD_LIVE_CHANGES=0
      return 0
    elif [[ "$rc" -eq 1 ]]; then
      if (( attempt < max_attempts )); then
        loud "WARN: Source file changed during tar (attempt $attempt/$max_attempts, exit 1) — retrying in ${TAR_CHANGE_RETRY_DELAY}s..."
        sleep "$TAR_CHANGE_RETRY_DELAY"
      else
        TAR_HAD_LIVE_CHANGES=1
        loud "WARN: Source file changed during tar (exit 1 after $max_attempts attempts) — continuing to integrity check"
        return 0
      fi
    else
      rm -f "$archive"
      return "$rc"
    fi
  done
}

# Wait until all given files are non-empty, readable (not EBUSY/locked), and
# no longer changing in size/mtime. Fast-paths immediately if a file is readable,
# non-empty, and unmodified for at least $settle_secs.
# Usage: wait_for_files_stable <timeout_secs> <check_interval_secs> <settle_secs> <file>...
wait_for_files_stable() {
  local timeout_secs="$1"
  local check_interval="$2"
  local settle_secs="$3"
  shift 3

  local -a files=("$@")
  [[ "${#files[@]}" -gt 0 ]] || return 0

  local deadline=$((SECONDS + timeout_secs))
  local waited=0

  while true; do
    local now all_fast_ready=1 any_unreadable=0
    now=$(date +%s)

    unset sig1
    declare -A sig1=()
    local f meta size mtime
    for f in "${files[@]}"; do
      if [[ ! -f "$f" ]]; then
        any_unreadable=1
        all_fast_ready=0
        break
      fi
      meta=$(stat -c '%s:%Y' "$f" 2>/dev/null || true)
      size="${meta%%:*}"
      mtime="${meta##*:}"
      if [[ -z "$size" || "$size" -le 0 ]] || ! dd if="$f" bs=1 count=1 >/dev/null 2>&1; then
        any_unreadable=1
        all_fast_ready=0
        break
      fi
      sig1["$f"]="$meta"
      if (( now - mtime < settle_secs )); then
        all_fast_ready=0
      fi
    done

    if [[ "$all_fast_ready" -eq 1 ]]; then
      return 0
    fi

    if [[ "$any_unreadable" -eq 0 ]]; then
      if [[ "$waited" -eq 0 ]]; then
        loud "Waiting for recently modified file(s) to finish writing..."
        waited=1
      fi
      sleep "$check_interval"

      local all_stable=1
      for f in "${files[@]}"; do
        meta=$(stat -c '%s:%Y' "$f" 2>/dev/null || true)
        if [[ -z "$meta" || "$meta" != "${sig1[$f]}" ]] || ! dd if="$f" bs=1 count=1 >/dev/null 2>&1; then
          all_stable=0
          break
        fi
      done
      if [[ "$all_stable" -eq 1 ]]; then
        loud "Source file(s) are readable and stable."
        return 0
      fi
    else
      if [[ "$waited" -eq 0 ]]; then
        loud "Waiting for busy/locked source file(s) to become readable..."
        waited=1
      fi
      if (( SECONDS >= deadline )); then
        return 1
      fi
      sleep "$check_interval"
    fi

    if (( SECONDS >= deadline )); then
      return 1
    fi
  done
}

# Verify a .tar.gz archive is non-empty and passes gzip integrity check
verify_tgz() {
  local file="$1"
  if [[ ! -s "$file" ]]; then
    loud "CHECK FAIL: Archive is missing or 0 bytes: $file"
    return 1
  fi
  if [[ "$VERIFY_ARCHIVE" == "1" ]]; then
    if command -v pigz >/dev/null 2>&1; then
      pigz -t "$file" >> "$LOG" 2>&1
    else
      gzip -t "$file" >> "$LOG" 2>&1
    fi
  fi
}

# Load target config (/etc/backups/targets/<name>.conf)
load_target() {
  local target="$1"
  local conf="$BACKUP_ETC/targets/${target}.conf"
  if [[ ! -f "$conf" ]]; then
    echo "FATAL: Target config not found: $conf" >&2
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$conf"

  if [[ -z "${DEST_IP:-}" || -z "${CRED_FILE:-}" ]]; then
    echo "FATAL: DEST_IP and CRED_FILE must be set in $conf" >&2
    exit 1
  fi
  if [[ ! -f "$CRED_FILE" ]]; then
    echo "FATAL: Credentials file not found: $CRED_FILE" >&2
    exit 1
  fi
}

# Acquire exclusive lock per job+target (or global job lock)
acquire_lock() {
  local lock_name="$1"
  local lock_file="$BACKUP_LOCK_DIR/${lock_name}.lock"
  exec 200>"$lock_file"
  if ! flock -w "$LOCK_WAIT_SECS" 200; then
    loud "FATAL: Timed out waiting for lock ($lock_file)"
    return 1
  fi
}

# Mount CIFS share safely using credentials file (never exposes password in ps)
mount_cifs_share() {
  local share="$1"
  local mount_point="$2"
  local cred_file="$3"
  local mount_err

  mkdir -p "$mount_point"
  mount_err=$(mount -t cifs "$share" "$mount_point" \
    -o "credentials=${cred_file},uid=${CIFS_UID},gid=${CIFS_GID},file_mode=0777,dir_mode=0777" 2>&1) || true

  if ! mountpoint -q "$mount_point" 2>/dev/null; then
    loud "FATAL: Could not mount $share — $mount_err"
    return 1
  fi
  log "Mounted $share -> $mount_point"
}

unmount_cifs_share() {
  local mount_point="$1"
  if [[ -n "$mount_point" ]] && mountpoint -q "$mount_point" 2>/dev/null; then
    umount "$mount_point" 2>/dev/null || umount -l "$mount_point" 2>/dev/null || true
  fi
  [[ -n "$mount_point" ]] && rmdir "$mount_point" 2>/dev/null || true
}

# Track active/in-progress runs so backup-status and the TUI show live state
BACKUP_RUN_START_EPOCH=""
BACKUP_RUN_TIMESTAMP=""
BACKUP_RUN_LOG=""

record_running() {
  local key="$1"
  local log_path="$2"
  local phase="${3:-Starting...}"

  BACKUP_RUN_START_EPOCH=$(date +%s)
  BACKUP_RUN_TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
  BACKUP_RUN_LOG="$log_path"

  if [[ -n "$log_path" ]]; then
    touch "$log_path" 2>/dev/null || true
    chmod 0644 "$log_path" 2>/dev/null || true
  fi

  local tmp
  tmp=$(mktemp "$BACKUP_RUNNING_DIR/.${key}.XXXXXX")
  cat > "$tmp" <<EOF
PID=$$
START_EPOCH=$BACKUP_RUN_START_EPOCH
TIMESTAMP=$BACKUP_RUN_TIMESTAMP
LOG=$BACKUP_RUN_LOG
PHASE=$phase
EOF
  chmod 0644 "$tmp"
  mv "$tmp" "$BACKUP_RUNNING_DIR/${key}.running"
}

update_phase() {
  local key="$1"
  local phase="$2"
  local start_epoch="${BACKUP_RUN_START_EPOCH:-$(date +%s)}"
  local start_ts="${BACKUP_RUN_TIMESTAMP:-$(date '+%Y-%m-%d %H:%M:%S')}"
  local log_path="${BACKUP_RUN_LOG:-${LOG:-}}"

  local tmp
  tmp=$(mktemp "$BACKUP_RUNNING_DIR/.${key}.XXXXXX")
  cat > "$tmp" <<EOF
PID=$$
START_EPOCH=$start_epoch
TIMESTAMP=$start_ts
LOG=$log_path
PHASE=$phase
EOF
  chmod 0644 "$tmp"
  mv "$tmp" "$BACKUP_RUNNING_DIR/${key}.running"
}

clear_running() {
  local key="$1"
  local run_file="$BACKUP_RUNNING_DIR/${key}.running"
  if [[ -f "$run_file" ]]; then
    local file_pid=""
    file_pid=$(awk -F= '$1=="PID"{print $2; exit}' "$run_file" 2>/dev/null || true)
    if [[ -z "$file_pid" || "$file_pid" == "$$" ]]; then
      rm -f "$run_file" 2>/dev/null || true
    fi
  fi
}

# Record machine-readable status for backup-status.sh and TUI
record_status() {
  local key="$1"        # e.g. roi_fast, leo_system3, ibs
  local status="$2"     # OK or FAIL
  local duration="$3"   # seconds
  local archive="$4"    # archive filename or "-"
  local size="$5"       # human size or "-"
  local message="$6"    # short summary or error
  local log_path="$7"

  local tmp
  tmp=$(mktemp "$BACKUP_STATE_DIR/.${key}.XXXXXX")
  cat > "$tmp" <<EOF
STATUS=$status
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
EPOCH=$(date +%s)
DURATION=$duration
ARCHIVE=$archive
SIZE=$size
MESSAGE=$message
LOG=$log_path
EOF
  chmod 0644 "$tmp"
  mv "$tmp" "$BACKUP_STATE_DIR/${key}.status"
  clear_running "$key"
}

# Trigger failure notification script
report_failure() {
  local job="$1"
  local target="$2"
  local message="$3"
  local log_path="$4"

  if [[ -x "/opt/backups/notify.sh" ]]; then
    /opt/backups/notify.sh "$job" "$target" "$message" "$log_path" || true
  fi
}
