#!/bin/bash
# =============================================================================
# Versions all Nextcloud backups with rdiff-backup.
#   Source: /data/backup/nextcloud-data/<instance>  (only those in INSTANCES)
#   Target: /data/backup/nextcloud-rdiff/  (mirror + reverse diffs)
#
# Runs from cron after the instance backups. Waits until none of them is still
# running (same lock files as nc_backup_lib.sh), otherwise a half-updated
# mirror would be versioned. Versions older than KEEP are removed.
#
# Restoring an older state, e.g. a file from 3 days ago:
#   rdiff-backup list increments /data/backup/nextcloud-rdiff
#   rdiff-backup --api-version 201 restore --at 3D \
#       /data/backup/nextcloud-rdiff/prod-a/data/<path> /tmp/restore-<name>
# =============================================================================

set -o pipefail
# SRC may also be remote: SRC=root@nas::/storage/nextcloud (rdiff-backup over SSH,
# the source machine then needs the same rdiff-backup version).
SRC=${SRC:-/data/backup/nextcloud-data}
SRC_HOST=; SRC_PATH=$SRC
case "$SRC" in *::*) SRC_HOST=${SRC%%::*}; SRC_PATH=${SRC#*::} ;; esac
DST=${DST:-/data/backup/nextcloud-rdiff}
KEEP=${KEEP:-365D}   # 30D until 2026-10-21; backup PC disk 7.3 TB, 4.1 TB free - delete nothing needlessly
# Instance names: environment variable INSTANCES or the (untracked) file
# "instances" next to this script, e.g. "nc1 nc2" - real host names do not
# belong in the public repo.
INSTANCES=${INSTANCES:-$(cat "$(dirname "$0")/instances" 2>/dev/null || true)}
if [ -z "${INSTANCES// /}" ]; then
    echo "nc_rdiff.sh: no instances - set INSTANCES or create $(dirname "$0")/instances" >&2
    exit 1
fi
LOGDIR=${LOGDIR:-/data/backup/nextcloud/logs}
KEEP_LOGS=30
RDIFF="rdiff-backup --api-version 201"

mkdir -p "$DST" "$LOGDIR"
LOG="$LOGDIR/rdiff_$(date +%Y-%m-%d_%H%M).log"
exec >>"$LOG" 2>&1
log()  { echo "$(date '+%F %T') $*"; }
fail() { log "ERROR: $*"; log "=== rdiff ABORTED ==="; exit 1; }

exec 7>/tmp/nc-rdiff.lock
flock -n 7 || { log "rdiff already running - skipped"; exit 0; }

# Wait for running instance backups (max. 3 h), then check that every instance
# was backed up successfully and is not empty: rdiff against an empty source
# would record everything as deleted, and nc_backup_lib.sh removes the stamp
# right before it changes the copy, so a missing stamp means the last pull failed or was cut
# off (half-updated mirror). Local and remote sources get the same check
# (local since 2026-12-09).
if [ -z "$SRC_HOST" ]; then
    fd=10
    for inst in $INSTANCES; do
        eval "exec $fd>/tmp/nc-backup-$inst.lock"
        flock -w 10800 $fd || fail "backup $inst running for over 3 h - rdiff skipped"
        fd=$((fd + 1))
        test -s "$SRC_PATH/$inst/last-success" && test -n "$(ls -A "$SRC_PATH/$inst/data" 2>/dev/null)" \
            || fail "source $SRC_PATH/$inst not ready (last backup failed or empty)"
    done
else
    for inst in $INSTANCES; do
        ssh -o BatchMode=yes -o ConnectTimeout=15 "$SRC_HOST" \
            "flock -w 10800 /tmp/nc-backup-$inst.lock true && test -s '$SRC_PATH/$inst/last-success' && test -n \"\$(ls -A '$SRC_PATH/$inst/data' 2>/dev/null)\"" \
            </dev/null || fail "source $SRC_HOST:$SRC_PATH/$inst not ready (backup running, failed or empty)"
    done
fi
# An old stamp is not an error (the pull may have been off for a day), but it
# belongs in the log: the version made now is only as new as the stamp.
for inst in $INSTANCES; do
    if [ -z "$SRC_HOST" ]; then STAMP=$(cat "$SRC_PATH/$inst/last-success" 2>/dev/null)
    else STAMP=$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$SRC_HOST" "cat '$SRC_PATH/$inst/last-success'" </dev/null 2>/dev/null); fi
    # The stamp was there a moment ago: gone now means a pull has just started
    # (or the source went away) - do not version a copy that is changing.
    [ -n "${STAMP//[[:space:]]/}" ] || fail "stamp of source $inst vanished (pull started or source unreachable)"
    # Unparsable content must not count as "today" (date -d "" is midnight).
    if ! [[ "$STAMP" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] \
        || ! STAMP_S=$(date -d "$STAMP" +%s 2>/dev/null); then
        log "Note: could not read the stamp of source $inst ('$STAMP')"
        continue
    fi
    AGE_H=$(( ( $(date +%s) - STAMP_S ) / 3600 ))
    log "source $inst: last backup $STAMP (${AGE_H} h ago)"
    # 26 h: one missed nightly pull shows up on the next day already.
    [ "$AGE_H" -lt "${MAX_SOURCE_AGE_H:-26}" ] || log "Note: source $inst is ${MAX_SOURCE_AGE_H:-26} h or older - is the nightly pull running?"
done

log "=== rdiff $SRC -> $DST start ==="
# Version only the listed instances, ignore every other folder in $SRC.
INCLUDES=()
for inst in $INSTANCES; do INCLUDES+=(--include "$SRC_PATH/$inst"); done
$RDIFF backup "${INCLUDES[@]}" --exclude "**" "$SRC" "$DST" || fail "rdiff-backup backup"
log "removing versions older than $KEEP ..."
# As long as no version is older than $KEEP (the first $KEEP after the start),
# "remove increments" ends with a warning and exit != 0 - that is not an error.
# --force: without it rdiff-backup removes at most ONE version and aborts otherwise.
# After a few days without a run (backup PC off) all old versions stayed,
# with only a "note" in the log (review 2026-11-23).
if ! OUT=$($RDIFF --force remove increments --older-than "$KEEP" "$DST" 2>&1); then
    if grep -q "No increment is older" <<<"$OUT"; then log "no versions older than $KEEP - nothing to remove"
    else echo "$OUT"; log "Note: remove increments reported an error"; fi
else [ -n "$OUT" ] && echo "$OUT"; fi
$RDIFF list increments "$DST" | tail -n 3
ls -1t "$LOGDIR"/rdiff_*.log | tail -n +$((KEEP_LOGS + 1)) | xargs -r rm -f
# Own success stamp (since 2026-12-09): nothing else shows when the versioning
# ran last. Something that watches it can alert when it gets too old. Kept in
# LOGDIR next to the run logs: DST belongs to rdiff-backup alone.
date '+%F %T' > "$LOGDIR/rdiff-last-success"
log "=== rdiff successful (${SECONDS}s) ==="
