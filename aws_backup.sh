#!/usr/bin/env bash
#
# Tier 3 encrypted offsite backup.
#
# Encrypts locally via an rclone `crypt` remote, then syncs ciphertext to S3.
# The storage provider never receives plaintext and never holds a decryption key.
#
# Hardened after the audit in docs/audit-2026-07.md. The three properties that
# matter, in order:
#   1. A failed database dump can never overwrite the last good one.
#   2. Any step failing aborts the run instead of continuing silently.
#   3. Data that must be recoverable quickly does not live in a 12-hour-retrieval
#      storage class.
#
# Deliberately NOT in scope: hypervisor VM snapshots. Those are handled by a
# separate local backup server and do not leave the premises. See the README —
# that is a documented limitation, not an oversight.

set -euo pipefail

# ---- Config -----------------------------------------------------------------
# Overrides are sourced FIRST so derived paths (BACKUP_DB_DIR) are computed from
# the final value of PHOTO_DIR, not a stale default. Every value below can be set
# in /etc/aws_backup.env (chmod 600) or exported — useful for DR drills and
# staging hosts without editing this script.
if [[ -f /etc/aws_backup.env ]]; then
    # shellcheck source=/dev/null
    . /etc/aws_backup.env
fi

BUCKET_REMOTE="${BUCKET_REMOTE:-s3-crypt}"      # rclone crypt remote, NOT the raw s3 remote
PHOTO_DIR="${PHOTO_DIR:-/srv/media/photos/app}"
BACKUP_DB_DIR="${BACKUP_DB_DIR:-${PHOTO_DIR}/db}"
CONFIGS_DIR="${CONFIGS_DIR:-/srv/media/backups}"
LOG_FILE="${LOG_FILE:-/var/log/aws_backup.log}"
LOCK_FILE="${LOCK_FILE:-/var/lock/aws_backup.lock}"
DUMP_KEEP="${DUMP_KEEP:-4}"

# Dump sanity thresholds.
# The floor is deliberately set against the known production size. On a fresh or
# staging instance the database is far smaller and this check will correctly
# refuse — override MIN_DUMP_BYTES in the env file for those environments.
MIN_DUMP_BYTES="${MIN_DUMP_BYTES:-$((50 * 1024 * 1024))}"
DUMP_SHRINK_PCT="${DUMP_SHRINK_PCT:-60}"   # fail if new dump is <60% of the previous

DB_HOST="${DB_HOST:-backup@db-host.example.internal}"
SSH_KEY="${SSH_KEY:-/home/backup/.ssh/id_ed25519}"
DB_CONTAINER="${DB_CONTAINER:-app_postgres}"

# Optional failure alerting via ntfy. Leave NTFY_URL empty to disable.
NTFY_URL="${NTFY_URL:-}"
NTFY_TOPIC="${NTFY_TOPIC:-homelab-alerts}"
NTFY_TOKEN="${NTFY_TOKEN:-}"

# ---- Plumbing ---------------------------------------------------------------
ts()  { date -u +"[%a %b %d %H:%M:%S UTC %Y]"; }

# Logging must never be what kills the run. If $LOG_FILE isn't writable by the
# cron user we still want the backup to proceed and the alert to fire.
log() { echo "$(ts) $*" >> "$LOG_FILE" 2>/dev/null || true; }

notify() {
    [[ -n "$NTFY_URL" ]] || return 0
    local -a auth=()
    [[ -n "$NTFY_TOKEN" ]] && auth=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    curl -fsS -m 10 \
        "${auth[@]}" \
        -H "Title: Offsite backup FAILED" \
        -H "Priority: high" \
        -H "Tags: rotating_light" \
        -d "$1" "${NTFY_URL}/${NTFY_TOPIC}" >/dev/null 2>&1 || true
}

fail() {
    log "ERROR: $*"
    notify "aws_backup.sh: $*"
    exit 1
}
trap 'fail "unexpected failure at line ${LINENO}"' ERR

# Refuse to overlap with a still-running sync.
exec 9>"$LOCK_FILE"
flock -n 9 || { log "another run still in progress — exiting"; exit 0; }

log "=== Starting encrypted offsite backup ==="

# ---- 1. Database dump: stage -> validate -> atomically place -----------------
#
# THE BUG THIS REPLACES: the original wrote the dump straight to its final path.
# Shell redirection truncates the target BEFORE the command runs, so any failure
# (host down, container stopped, network blip) left a 0-byte file that the next
# sync then shipped over the only offsite copy. Silent, and it destroyed the
# thing it was supposed to protect.
log "Dumping database..."
mkdir -p "$BACKUP_DB_DIR"

TMP_DUMP="$(mktemp "${BACKUP_DB_DIR}/.dump.XXXXXXXX")"
cleanup_tmp() { rm -f "$TMP_DUMP"; }
trap cleanup_tmp EXIT

# NOTE: deliberately NO `-t`. A pseudo-TTY translates LF to CRLF in the stream and
# produces a dump that looks healthy, restores badly, and only reveals itself at
# the worst possible moment.
if ! ssh -i "$SSH_KEY" \
         -o BatchMode=yes \
         -o ConnectTimeout=15 \
         -o StrictHostKeyChecking=accept-new \
         "$DB_HOST" \
         "docker exec ${DB_CONTAINER} pg_dumpall -c -U postgres" > "$TMP_DUMP"
then
    fail "pg_dumpall failed — previous dump left intact, nothing overwritten"
fi

[[ -s "$TMP_DUMP" ]] || fail "dump is empty — previous dump left intact"
grep -q "PostgreSQL database cluster dump" "$TMP_DUMP" \
    || fail "dump missing expected header — previous dump left intact"

DUMP_SIZE="$(stat -c%s "$TMP_DUMP")"

(( DUMP_SIZE >= MIN_DUMP_BYTES )) \
    || fail "dump is ${DUMP_SIZE} B, under the ${MIN_DUMP_BYTES} B floor — previous dump left intact"

# Relative check. A fixed floor alone misses the realistic failure: a partial dump
# can clear an absolute threshold while being obviously broken relative to
# yesterday's.
PREV_DUMP="$(find "$BACKUP_DB_DIR" -maxdepth 1 -name 'db_dump_*.sql' -printf '%T@ %p\n' 2>/dev/null \
             | sort -rn | head -1 | cut -d' ' -f2-)"
if [[ -n "$PREV_DUMP" ]]; then
    PREV_SIZE="$(stat -c%s "$PREV_DUMP")"
    if (( DUMP_SIZE * 100 < PREV_SIZE * DUMP_SHRINK_PCT )); then
        fail "dump shrank to ${DUMP_SIZE} B from ${PREV_SIZE} B (<${DUMP_SHRINK_PCT}%) — refusing to replace"
    fi
    log "Dump validated — ${DUMP_SIZE} bytes (previous: ${PREV_SIZE})"
else
    log "Dump validated — ${DUMP_SIZE} bytes (no previous dump to compare)"
fi

DUMP_NAME="db_dump_$(date -u +%Y%m%dT%H%M%SZ).sql"
mv "$TMP_DUMP" "${BACKUP_DB_DIR}/${DUMP_NAME}"
trap - EXIT
log "Dump written: ${DUMP_NAME}"

# Keep the newest DUMP_KEEP locally; older copies age out of S3 via lifecycle.
find "$BACKUP_DB_DIR" -maxdepth 1 -name 'db_dump_*.sql' -printf '%T@ %p\n' \
    | sort -rn | tail -n +$((DUMP_KEEP + 1)) | cut -d' ' -f2- \
    | xargs -r rm -f

# ---- 2. Bulk media -> DEEP_ARCHIVE ------------------------------------------
# Correct home for large, cold, rarely-retrieved data. Retrieval is measured in
# hours, which is fine for a full-loss scenario and wrong for anything else.
log "Syncing media → DEEP_ARCHIVE..."
sudo rclone sync "$PHOTO_DIR" "${BUCKET_REMOTE}:media" \
    --exclude "db/**" \
    --s3-storage-class DEEP_ARCHIVE \
    --delete-during \
    --s3-no-check-bucket \
    --log-file="$LOG_FILE" \
    --log-level INFO

# ---- 3. Database dumps -> STANDARD_IA ---------------------------------------
# Split out deliberately. These were previously swept into the DEEP_ARCHIVE sync,
# which meant a database restore began with a 12+ hour wait for the dump to
# thaw — a recovery objective nobody would accept if it were written down.
log "Syncing database dumps → STANDARD_IA..."
sudo rclone sync "$BACKUP_DB_DIR" "${BUCKET_REMOTE}:database" \
    --s3-storage-class STANDARD_IA \
    --delete-during \
    --s3-no-check-bucket \
    --log-file="$LOG_FILE" \
    --log-level INFO

# ---- 4. Service configs -> STANDARD -----------------------------------------
log "Syncing configs → STANDARD..."
sudo rclone sync "$CONFIGS_DIR" "${BUCKET_REMOTE}:configs" \
    --exclude "hypervisor/**" \
    --s3-storage-class STANDARD \
    --delete-during \
    --s3-no-check-bucket \
    --log-file="$LOG_FILE" \
    --log-level INFO

log "=== Encrypted offsite backup complete ==="
