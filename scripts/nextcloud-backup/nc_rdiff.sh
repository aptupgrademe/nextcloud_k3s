#!/bin/bash
# =============================================================================
# Versionierung aller Nextcloud-Sicherungen mit rdiff-backup.
#   Quelle: /data/backup/nextcloud-data/<instanz>  (nur die in INSTANCES)
#   Ziel:   /data/backup/nextcloud-rdiff/  (Spiegel + rückwärts gespeicherte Diffs)
#
# Läuft per cron nach den Instanz-Backups. Wartet, bis keines davon mehr läuft
# (dieselben Lock-Dateien wie nc_backup_lib.sh), sonst würde ein halb
# aktualisierter Spiegel versioniert. Versionen älter als KEEP werden entfernt.
#
# Wiederherstellen eines alten Stands, z. B. eine Datei von vor 3 Tagen:
#   rdiff-backup list increments /data/backup/nextcloud-rdiff
#   rdiff-backup --api-version 201 restore --at 3D \
#       /data/backup/nextcloud-rdiff/prod-a/data/<pfad> /tmp/restore-<name>
# =============================================================================

set -o pipefail
# SRC darf auch entfernt sein: SRC=root@nas::/storage/nextcloud (rdiff-backup über SSH,
# dafür braucht der Quellrechner dieselbe rdiff-backup-Version).
SRC=${SRC:-/data/backup/nextcloud-data}
SRC_HOST=; SRC_PATH=$SRC
case "$SRC" in *::*) SRC_HOST=${SRC%%::*}; SRC_PATH=${SRC#*::} ;; esac
DST=${DST:-/data/backup/nextcloud-rdiff}
KEEP=${KEEP:-365D}   # 30D bis 2026-10-21; Platte des Backup-PCs 7,3 TB, 4,1 TB frei - nichts unnötig löschen
# Instanznamen: Umgebungsvariable INSTANCES oder die (nicht versionierte) Datei
# "instances" neben diesem Skript, z. B. "nc1 nc2" - echte Hostnamen gehören
# nicht in das öffentliche Repo.
INSTANCES=${INSTANCES:-$(cat "$(dirname "$0")/instances" 2>/dev/null || true)}
if [ -z "${INSTANCES// /}" ]; then
    echo "nc_rdiff.sh: keine Instanzen - INSTANCES setzen oder $(dirname "$0")/instances anlegen" >&2
    exit 1
fi
LOGDIR=${LOGDIR:-/data/backup/nextcloud/logs}
KEEP_LOGS=30
RDIFF="rdiff-backup --api-version 201"

mkdir -p "$DST" "$LOGDIR"
LOG="$LOGDIR/rdiff_$(date +%Y-%m-%d_%H%M).log"
exec >>"$LOG" 2>&1
log()  { echo "$(date '+%F %T') $*"; }
fail() { log "FEHLER: $*"; log "=== rdiff ABGEBROCHEN ==="; exit 1; }

exec 7>/tmp/nc-rdiff.lock
flock -n 7 || { log "rdiff läuft bereits – übersprungen"; exit 0; }

# Auf laufende Instanz-Backups warten (max. 3 h), Locks dann halten.
if [ -z "$SRC_HOST" ]; then
    fd=10
    for inst in $INSTANCES; do
        eval "exec $fd>/tmp/nc-backup-$inst.lock"
        flock -w 10800 $fd || fail "Backup $inst läuft seit über 3 h – rdiff übersprungen"
        fd=$((fd + 1))
    done
else
    # Entfernte Quelle: auf dem Quellrechner auf laufende Backups warten und prüfen, dass
    # jede Instanz erfolgreich gesichert und nicht leer ist (rdiff gegen eine leere Quelle
    # würde alles als gelöscht verbuchen).
    for inst in $INSTANCES; do
        ssh -o BatchMode=yes -o ConnectTimeout=15 "$SRC_HOST" \
            "flock -w 10800 /tmp/nc-backup-$inst.lock true && test -s '$SRC_PATH/$inst/last-success' && test -n \"\$(ls -A '$SRC_PATH/$inst/data' 2>/dev/null)\"" \
            || fail "Quelle $SRC_HOST:$SRC_PATH/$inst nicht bereit (Backup läuft, fehlgeschlagen oder leer)"
    done
fi

log "=== rdiff $SRC -> $DST start ==="
# Nur die gelisteten Instanzen versionieren, alle anderen Ordner in $SRC ignorieren.
INCLUDES=()
for inst in $INSTANCES; do INCLUDES+=(--include "$SRC_PATH/$inst"); done
$RDIFF backup "${INCLUDES[@]}" --exclude "**" "$SRC" "$DST" || fail "rdiff-backup backup"
log "Versionen älter als $KEEP entfernen ..."
# Solange es keine Version älter als $KEEP gibt (die ersten $KEEP nach dem Start), endet
# "remove increments" mit Warnung und Exit != 0 – das ist kein Fehler.
# --force: ohne entfernt rdiff-backup höchstens EINE Version und bricht sonst ab.
# Nach ein paar Tagen ohne Lauf (Backup-PC aus) blieben so alle alten Versionen
# liegen, nur mit einem "Hinweis" im Log (Review 2026-11-23).
if ! OUT=$($RDIFF --force remove increments --older-than "$KEEP" "$DST" 2>&1); then
    if grep -q "No increment is older" <<<"$OUT"; then log "Keine Versionen älter als $KEEP – nichts zu entfernen"
    else echo "$OUT"; log "Hinweis: remove increments meldete einen Fehler"; fi
else [ -n "$OUT" ] && echo "$OUT"; fi
$RDIFF list increments "$DST" | tail -n 3
ls -1t "$LOGDIR"/rdiff_*.log | tail -n +$((KEEP_LOGS + 1)) | xargs -r rm -f
log "=== rdiff erfolgreich (${SECONDS}s) ==="
