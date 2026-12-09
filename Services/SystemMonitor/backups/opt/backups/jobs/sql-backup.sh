#!/usr/bin/env bash
# SQL Data Backup — latest *_backup_*.bak per DB prefix

set -euo pipefail

TARGET="${1:-}"
if [[ -z "$TARGET" ]]; then
  echo "Usage: $0 <target>" >&2
  exit 1
fi

# shellcheck disable=SC1091
source /opt/backups/lib/common.sh
load_target "$TARGET"

JOB="sql"
STATUS_KEY="${TARGET}_${JOB}"
SRC="${SQL_SRC:-/mnt/sql_database}"

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
MOUNT_POINT="/tmp/sqlbak_dest_${TARGET}_${TIMESTAMP}_$$"
LOG="$BACKUP_LOG_DIR/sql_${TARGET}_${TIMESTAMP}.log"
ARCHIVE_NAME="SQL_Backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="$BACKUP_STAGING_DIR/${ARCHIVE_NAME}.${TARGET}.$$"
LOCAL_ARCHIVE_VERIFIED=0
SCRIPT_START=$SECONDS

cleanup() {
  if [[ "$LOCAL_ARCHIVE_VERIFIED" -eq 0 && -n "$LOCAL_ARCHIVE" ]]; then
    rm -f "$LOCAL_ARCHIVE" 2>/dev/null || true
  fi
  unmount_cifs_share "$MOUNT_POINT"
  clear_running "$STATUS_KEY"
}
trap cleanup EXIT

fail() {
  local msg="$1"
  local total=$((SECONDS - SCRIPT_START))
  loud "FATAL: $msg"
  record_status "$STATUS_KEY" "FAIL" "$total" "-" "-" "$msg" "$LOG"
  report_failure "$JOB" "$TARGET" "$msg" "$LOG"
  exit 1
}

record_running "$STATUS_KEY" "$LOG" "Waiting for lock..."
acquire_lock "sql_backup" || fail "Timed out waiting for another SQL backup to finish"
update_phase "$STATUS_KEY" "Selecting latest .bak files..."

loud "========================================"
loud "SQL BACKUP STARTED (target: $TARGET)"
log "Host      : $(uname -n)"
log "Source    : $SRC"
log "Staging   : $BACKUP_STAGING_DIR"
log "Dest      : //$DEST_IP/sql_database_backup"
log "Timestamp : $TIMESTAMP"

mountpoint -q "$SRC" 2>/dev/null || fail "Source is not mounted: $SRC"
[[ -w "$BACKUP_STAGING_DIR" ]] || fail "Staging directory is not writable: $BACKUP_STAGING_DIR"
log "Staging free space: $(df -h "$BACKUP_STAGING_DIR" | awk 'NR==2 {print $4}')"

declare -A latest_by_prefix=()
while IFS= read -r fname; do
  prefix="${fname%%_backup_*}"
  if [[ -z "${latest_by_prefix[$prefix]:-}" || "$fname" > "${latest_by_prefix[$prefix]}" ]]; then
    latest_by_prefix["$prefix"]="$fname"
  fi
done < <(find "$SRC" -maxdepth 1 -type f -name '*_backup_*.bak' -printf '%f\n')

[[ "${#latest_by_prefix[@]}" -gt 0 ]] || fail "No .bak files found in $SRC"

files=("${latest_by_prefix[@]}")
file_paths=()
for f in "${files[@]}"; do
  file_paths+=("$SRC/$f")
done

log "Selected ${#files[@]} latest backup file(s):"
for f in "${files[@]}"; do
  log "  $f"
done

update_phase "$STATUS_KEY" "Waiting for .bak files to be ready..."
wait_for_files_stable "$SQL_READY_WAIT_SECS" 5 30 "${file_paths[@]}" \
  || fail "Timed out waiting for SQL .bak file(s) to finish writing after ${SQL_READY_WAIT_SECS}s"

COMPRESS_START=$SECONDS
update_phase "$STATUS_KEY" "Compressing ${#files[@]} .bak file(s) locally..."
loud "Compressing ${#files[@]} .bak file(s) locally..."
rm -f "$LOCAL_ARCHIVE"

mapfile -t TAR_COMP < <(tar_compress_args)
tar_rc=0
for attempt in 1 2; do
  rm -f "$LOCAL_ARCHIVE"
  tar_rc=0
  tar -cf "$LOCAL_ARCHIVE" "${TAR_COMP[@]}" -C "$SRC" "${files[@]}" >> "$LOG" 2>&1 || tar_rc=$?
  if [[ "$tar_rc" -eq 0 ]]; then
    break
  fi
  if [[ "$attempt" -eq 1 ]]; then
    loud "WARN: tar failed (exit $tar_rc) — waiting for .bak files to settle before retrying..."
    update_phase "$STATUS_KEY" "Waiting for .bak files before retry..."
    wait_for_files_stable "$SQL_READY_WAIT_SECS" 5 30 "${file_paths[@]}" \
      || fail "Timed out waiting for SQL .bak file(s) before retry"
    update_phase "$STATUS_KEY" "Retrying local compression..."
  fi
done

if [[ "$tar_rc" -ne 0 ]]; then
  rm -f "$LOCAL_ARCHIVE"
  fail "tar compression failed (exit $tar_rc)"
fi

update_phase "$STATUS_KEY" "Verifying local archive..."
verify_tgz "$LOCAL_ARCHIVE" || {
  rm -f "$LOCAL_ARCHIVE"
  fail "Local archive failed integrity check"
}
LOCAL_ARCHIVE_VERIFIED=1

COMPRESS_TIME=$((SECONDS - COMPRESS_START))
ARCHIVE_SIZE=$(du -sh "$LOCAL_ARCHIVE" 2>/dev/null | cut -f1)
loud "Compression + check completed in $(elapsed "$COMPRESS_TIME") [$ARCHIVE_SIZE]"

MOUNT_START=$SECONDS
update_phase "$STATUS_KEY" "Mounting //$DEST_IP/sql_database_backup..."
mount_cifs_share "//$DEST_IP/sql_database_backup" "$MOUNT_POINT" "$CRED_FILE" \
  || fail "Could not mount //$DEST_IP/sql_database_backup (local archive retained: $LOCAL_ARCHIVE)"
MOUNT_TIME=$((SECONDS - MOUNT_START))

REMOTE_TEMP="$MOUNT_POINT/${ARCHIVE_NAME}.part"
REMOTE_ARCHIVE="$MOUNT_POINT/$ARCHIVE_NAME"

TRANSFER_START=$SECONDS
update_phase "$STATUS_KEY" "Transferring [$ARCHIVE_SIZE] to $DEST_IP..."
loud "Transferring archive to destination..."
rm -f "$REMOTE_TEMP"
if ! cp "$LOCAL_ARCHIVE" "$REMOTE_TEMP" >> "$LOG" 2>&1; then
  rm -f "$REMOTE_TEMP"
  fail "Transfer failed (local archive retained: $LOCAL_ARCHIVE)"
fi

update_phase "$STATUS_KEY" "Verifying remote archive..."
verify_tgz "$REMOTE_TEMP" || {
  rm -f "$REMOTE_TEMP"
  fail "Remote archive failed integrity check (local archive retained: $LOCAL_ARCHIVE)"
}

mv "$REMOTE_TEMP" "$REMOTE_ARCHIVE" >> "$LOG" 2>&1 \
  || fail "Could not finalize remote archive (local archive retained: $LOCAL_ARCHIVE)"

TRANSFER_TIME=$((SECONDS - TRANSFER_START))
rm -f "$LOCAL_ARCHIVE"

TOTAL_TIME=$((SECONDS - SCRIPT_START))
loud "DONE: $ARCHIVE_NAME [$ARCHIVE_SIZE] (${#files[@]} files) in $(elapsed "$TOTAL_TIME") [comp+check: $(elapsed "$COMPRESS_TIME"), mount: $(elapsed "$MOUNT_TIME"), xfer: $(elapsed "$TRANSFER_TIME")]"
record_status "$STATUS_KEY" "OK" "$TOTAL_TIME" "$ARCHIVE_NAME" "$ARCHIVE_SIZE" "Files: ${#files[@]}" "$LOG"
