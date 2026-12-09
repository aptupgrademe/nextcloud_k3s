#!/bin/bash
# =============================================================================
# Nextcloud backup - shared logic. Sourced by <instance>_backup.sh, do not
# call it directly. Pulls over SSH (root) from the instance to this machine:
#
#   /data/backup/nextcloud-data/<NAME>/db/    DB dumps (gzip, the last KEEP_DUMPS)
#   /data/backup/nextcloud-data/<NAME>/www/   web folder (code + config/config.php)
#   /data/backup/nextcloud-data/<NAME>/data/  data folder (incl. previews)
#
# Flow, WITHOUT maintenance mode on purpose (runs from cron, also during the
# day; a lock would hit users):
#   1. rsync www + data   - moves almost everything, may take long
#   2. DB dump            - --single-transaction: consistent, locks nothing
#   3. rsync www + data   - only the changes since step 1 (short)
# Dump and files end up only seconds to a few minutes apart. Whatever changes
# in that small window is reconciled after a restore by
# `occ files:scan --all` (done by scripts/nextcloud-restore.sh).
#
# No password here: mariadb-dump (or mysqldump) runs as root via the instance's /root/.my.cnf.
# Success writes a timestamp to /var/lib/nextcloud-backup/last-success on the
# instance (Monit alerts when it gets too old) and to <NAME>/last-success.
# The local stamp is removed before the copy is touched, so it exists only
# while the copy is complete (nc_rdiff.sh relies on that).
# =============================================================================

set -o pipefail
: "${NAME:?}" "${REMOTE_HOST:?}" "${DB_NAME:?}" "${REMOTE_WWW:?}" "${REMOTE_DATA:?}"
REMOTE_USER=${REMOTE_USER:-root}
REMOTE_PORT=${REMOTE_PORT:-10022}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/id_rsa}
KEEP_DUMPS=${KEEP_DUMPS:-14}
KEEP_LOGS=${KEEP_LOGS:-30}
# REMOTE_STAMP=0: write nothing to the instance (read-only run, e.g. without Monit there).
REMOTE_STAMP=${REMOTE_STAMP:-1}

# DATA_ROOT/LOGDIR can be overridden, e.g. on the NAS: DATA_ROOT=/storage/nextcloud (one ZFS dataset per instance).
DATA_ROOT=${DATA_ROOT:-/data/backup/nextcloud-data}
BASE=$DATA_ROOT/$NAME
LOGDIR=${LOGDIR:-/data/backup/nextcloud/logs}
TS=$(date +%Y-%m-%d_%H%M)
# LogLevel=ERROR: no server login banner in the log, real errors stay visible.
SSH="ssh -i $SSH_KEY -p $REMOTE_PORT -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=15 -o ServerAliveInterval=30"
TARGET="$REMOTE_USER@$REMOTE_HOST"

mkdir -p "$BASE/db" "$BASE/www" "$BASE/data" "$LOGDIR"
LOG="$LOGDIR/${NAME}_$TS.log"
exec >>"$LOG" 2>&1

log()  { echo "$(date '+%F %T') $*"; }
fail() { log "ERROR: $*"; log "=== Backup $NAME ABORTED ==="; exit 1; }

# Only one run per instance at a time (@reboot and the daily run can overlap).
exec 9>"/tmp/nc-backup-$NAME.lock"
flock -n 9 || { log "already running - skipped"; exit 0; }

log "=== Backup $NAME start ($TARGET) ==="

# After a reboot the network may not be up yet: wait up to 15 min for SSH.
for i in $(seq 1 90); do
    $SSH "$TARGET" true 2>/dev/null && break
    [ "$i" -eq 90 ] && fail "$REMOTE_HOST not reachable over SSH"
    sleep 10
done

# -rlpt instead of -a: a normal user cannot set owners (www-data). Set them
# back to www-data (33) on restore. Exit 24 ("some files vanished before they
# could be transferred") is normal on a live system.
# Since 2026-12-01 (security review M7): no device or special files (was -D)
# and no setuid/setgid bit on the backup machine (--chmod=ug-s). Nextcloud
# needs neither; whoever is root on the instance must not be able to jump to
# the backup machine this way. Also mount the backup target with
# nosuid,nodev,noexec (README).
sync_dir() {
    local src=$1 dst=$2
    log "rsync $src -> $dst ..."
    rsync -rlpt --no-D --chmod=ug-s --delete --delete-delay --partial --numeric-ids -h --stats \
        -e "$SSH" "$TARGET:$src/" "$dst/" | grep -E "^(Number of (regular )?files|Total transferred|Total file size|Number of deleted)"
    local rc=${PIPESTATUS[0]}
    [ "$rc" -eq 0 ] || [ "$rc" -eq 24 ] || fail "rsync $src (exit $rc)"
    [ "$rc" -eq 24 ] && log "Note: some files vanished during the run (normal on a live system)"
    return 0
}

# --- 1. Files, main pass ----------------------------------------------------
# A failed or aborted run must not look like a good one: the local stamp goes
# right before the first change to the copy and comes back only at the end.
# nc_rdiff.sh refuses a source without it, so a half-updated copy is never
# versioned. An instance that is not reachable at all leaves the copy (and the
# stamp) untouched (review 2026-12-09).
rm -f "$BASE/last-success"
log "--- Pass 1: files (bulk) ---"
sync_dir "$REMOTE_WWW"  "$BASE/www"
sync_dir "$REMOTE_DATA" "$BASE/data"

# --- 2. Database ------------------------------------------------------------
# Write to .part and verify first: an aborted dump never replaces a good one.
DUMP="$BASE/db/${DB_NAME}_$TS.sql.gz"
log "--- DB dump $DB_NAME ---"
DUMP_START=$SECONDS
# mariadb-dump, falls back to mysqldump: MariaDB 11.8 (EL10) warns that the
# mysqldump name "will be removed in a future release" (2026-11-21).
$SSH "$TARGET" "\$(command -v mariadb-dump || command -v mysqldump) --single-transaction --quick --routines --events --default-character-set=utf8mb4 $DB_NAME | gzip" > "$DUMP.part" \
    || fail "DB dump (mariadb-dump) failed"
gzip -t "$DUMP.part" || fail "dump is not valid gzip"
zcat "$DUMP.part" | tail -n 1 | grep -q "Dump completed" || fail "dump incomplete"
mv "$DUMP.part" "$DUMP"
log "DB dump ok: $(du -h "$DUMP" | cut -f1)"
ls -1t "$BASE/db/${DB_NAME}_"*.sql.gz | tail -n +$((KEEP_DUMPS + 1)) | xargs -r rm -f

# --- 3. Files, late changes -------------------------------------------------
log "--- Pass 2: changes since pass 1 ---"
sync_dir "$REMOTE_WWW"  "$BASE/www"
sync_dir "$REMOTE_DATA" "$BASE/data"
log "Gap dump start -> files final: $((SECONDS - DUMP_START)) s"

# --- 4. Record success ------------------------------------------------------
if [ "$REMOTE_STAMP" = 1 ]; then
    $SSH "$TARGET" "mkdir -p /var/lib/nextcloud-backup && date '+%F %T' > /var/lib/nextcloud-backup/last-success" \
        || log "Note: timestamp on $REMOTE_HOST not written"
fi
date '+%F %T' > "$BASE/last-success"
ls -1t "$LOGDIR/${NAME}_"*.log | tail -n +$((KEEP_LOGS + 1)) | xargs -r rm -f
log "=== Backup $NAME successful (${SECONDS}s) ==="
