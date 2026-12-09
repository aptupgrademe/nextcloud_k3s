#!/usr/bin/env bash
# Nextcloud K3s restore script.
#
# Usage:
#   ./nextcloud-restore.sh <environment>
#   BACKUP_DIR=/data/restore/prod-a-3d ./nextcloud-restore.sh prod-a   # an older state from rdiff
#   (not /tmp: an older state is easily several hundred GB, /tmp is often small or tmpfs)
#
# Environments:  any host name of the Ansible inventory (e.g. test)
#
# Reads the layout written by scripts/nextcloud-backup/ (nc_backup_lib.sh):
#   /data/backup/nextcloud-data/<env>/{www,data,db/<db>_<date>_<time>.sql.gz}
# and restores the NEWEST dump in db/. For an older state, first restore it
# from rdiff (see scripts/nextcloud-backup/README.md) and point BACKUP_DIR there.
#
# Typical workflow after wiping and rebuilding a server:
#   1. ansible-playbook nextcloud-k3s.yml --limit <env>
#   2. ./nextcloud-restore.sh <env>
#   3. ansible-playbook nextcloud-k3s.yml --limit <env>
#      (re-applies occ settings: trusted_domains, WOPI, app config)
#
# Backup and restore copy no device/special files and no setuid/setgid bits
# (--no-D --chmod=ug-s, security review M7). After the restore, occ
# integrity:check-core and integrity:check-app (every enabled app, since
# 2026-12-09) show whether the restored code matches the signed releases.
#
# What is NOT restored:
#   - Redis cache (ephemeral, rebuilt automatically)
#   - Let's Encrypt certificates (reissued automatically by cert-manager)
#
# K3s hosts only. A native install (e.g. prod-b before its migration) is
# refused - restore it by hand, see scripts/nextcloud-backup/README.md.

set -euo pipefail

ENV="${1:-}"
if [[ -z "$ENV" ]]; then
  echo "Usage: $0 <environment>   (a host name from the Ansible inventory, e.g. test)"
  exit 1
fi
if [[ ! "$ENV" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
  echo "Invalid environment name: $ENV"
  exit 1
fi
# The database is named <host>_nextcloud on every host (nextcloud_db in
# host_vars); DB_NAME=... overrides it for a host that differs.
DB_NAME="${DB_NAME:-${ENV}_nextcloud}"
REMOTE_USER="root"
BACKUP_DIR="${BACKUP_DIR:-/data/backup/nextcloud-data/$ENV}"

# Address and SSH port come from the (gitignored) Ansible inventory, so no real
# address is ever hardcoded in this tracked file - see lib/inventory-lookup.sh.
source "$(dirname "${BASH_SOURCE[0]}")/lib/inventory-lookup.sh"
inventory_lookup "$ENV"

DUMP="$(ls -1t "$BACKUP_DIR/db/${DB_NAME}_"*.sql.gz 2>/dev/null | head -n 1 || true)"
if [[ -z "$DUMP" || ! -d "$BACKUP_DIR/www" || ! -d "$BACKUP_DIR/data" ]]; then
  echo "Error: no complete backup under $BACKUP_DIR (need www/, data/, db/${DB_NAME}_*.sql.gz)"
  exit 1
fi
gzip -t "$DUMP" || { echo "Error: $DUMP is not a valid gzip file"; exit 1; }

# ---------------------------------------------------------------------------
# Fixed values (same for all servers)
# ---------------------------------------------------------------------------
SSH_KEY="$HOME/.ssh/id_rsa"
REMOTE_WWW_DIR="/srv/nextcloud-www"
REMOTE_DATA_DIR="/data"
NAMESPACE="nextcloud"
DEPLOYMENT="nextcloud"

SSH_CMD="ssh -i $SSH_KEY -p $REMOTE_SSH_PORT -o LogLevel=ERROR $REMOTE_USER@$REMOTE_HOST"
# Note: RSYNC_E must be a quoted string passed via eval-safe expansion.
# Do NOT use a bare variable like RSYNC_SSH="-e ssh -i KEY -p PORT ..." –
# unquoted expansion splits the SSH args into rsync source paths and uploads
# local files (including the SSH key itself) to the remote. Always inline -e.
RSYNC_E="ssh -i $SSH_KEY -p $REMOTE_SSH_PORT -o LogLevel=ERROR"
# Pause file of the host cron runner (nextcloud_cron_pause_file, next_k3s_deploy)
CRON_PAUSE_FILE="/run/nextcloud-cron.pause"
OCC="k3s kubectl exec deployment/$DEPLOYMENT -n $NAMESPACE -c nextcloud-fpm -- runuser -u www-data -- php /var/www/html/occ"

# </dev/null: ssh would otherwise swallow stdin, and the confirmation below
# would read EOF and end the script without a word (found 2026-11-21 with
# "echo test | ./nextcloud-restore.sh test").
$SSH_CMD "command -v k3s >/dev/null" </dev/null || {
  echo "Error: $REMOTE_HOST has no K3s - native install, restore by hand (see README)."
  exit 1
}

# ---------------------------------------------------------------------------

echo "=== Nextcloud Restore: $ENV ($REMOTE_HOST) ==="
echo "    Source: $BACKUP_DIR"
echo "    Dump:   $(basename "$DUMP")   Data as of: $(cat "$BACKUP_DIR/last-success" 2>/dev/null || echo unknown)"
# Since 2026-12-09 the pull removes last-success before it changes the copy:
# without it the last pull failed or was aborted, and dump and files may not match.
[[ -s "$BACKUP_DIR/last-success" ]] || echo "    WARNING: no last-success - the last backup run did not finish; check its log first."
echo "    This OVERWRITES code, data and database on $REMOTE_HOST."
read -r -p "    Type the environment name ($ENV) to continue: " answer || { echo "Aborted (no confirmation on stdin)."; exit 1; }
[[ "$answer" == "$ENV" ]] || { echo "Aborted."; exit 1; }

echo "[1/8] Enabling maintenance mode ..."
$SSH_CMD "$OCC maintenance:mode --on" || true

echo "[2/8] Scaling down Nextcloud, notify_push and the cron job ..."
# config.php from the backup (step 3) has maintenance mode OFF, so cron.php
# would run against half-restored files and an old database as soon as the
# pod is back in step 7 (review finding 2026-11-23). Since 2026-12-04 cron.php
# runs from the host crontab (/usr/local/sbin/nextcloud-cron, next_k3s_deploy):
# the pause file makes it skip every run until step 8 removes it. It lives in
# /run, so a reboot clears it; if this script stops halfway, remove it by hand
# (the Grafana alert "Hintergrundjobs laufen nicht" fires after 30 minutes).
# Wait for a run that is still going (it holds the lock), stop notify_push too.
$SSH_CMD "touch $CRON_PAUSE_FILE && flock -w 600 /run/nextcloud-cron.lock true" || true
$SSH_CMD "k3s kubectl scale deployment/notify-push -n $NAMESPACE --replicas=0" || true
$SSH_CMD "k3s kubectl scale deployment/$DEPLOYMENT -n $NAMESPACE --replicas=0"
$SSH_CMD "k3s kubectl wait pod \
  --selector app=$DEPLOYMENT -n $NAMESPACE \
  --for=delete --timeout=60s" 2>/dev/null || true

echo "[3/8] Transferring app files to $REMOTE_WWW_DIR ..."
rsync -a --no-D --chmod=ug-s --delete --exclude "data/" \
  -e "$RSYNC_E" \
  "$BACKUP_DIR/www/" "$REMOTE_USER@$REMOTE_HOST:$REMOTE_WWW_DIR/"

echo "[4/8] Transferring user data to $REMOTE_DATA_DIR ..."
rsync -a --no-D --chmod=ug-s --delete \
  -e "$RSYNC_E" \
  "$BACKUP_DIR/data/" "$REMOTE_USER@$REMOTE_HOST:$REMOTE_DATA_DIR/"

echo "[5/8] Restoring database dump $(basename "$DUMP") ..."
# mariadb, falls back to mysql: the mysql name is deprecated in MariaDB 11.8.
zcat "$DUMP" | $SSH_CMD "\$(command -v mariadb || command -v mysql) $DB_NAME"

echo "[6/8] Fixing ownership (www-data = uid 33) ..."
$SSH_CMD "chown -R 33:33 $REMOTE_WWW_DIR $REMOTE_DATA_DIR"
$SSH_CMD "chmod 0755 $REMOTE_WWW_DIR && chmod 0770 $REMOTE_DATA_DIR"

echo "[7/8] Scaling Nextcloud back up ..."
$SSH_CMD "k3s kubectl scale deployment/$DEPLOYMENT -n $NAMESPACE --replicas=1"
$SSH_CMD "k3s kubectl wait pod \
  --selector app=$DEPLOYMENT -n $NAMESPACE \
  --for=condition=ready --timeout=300s"

echo "[8/8] Rebuilding file index and disabling maintenance mode ..."
$SSH_CMD "$OCC maintenance:mode --off"
$SSH_CMD "$OCC maintenance:data-fingerprint"
$SSH_CMD "$OCC files:scan --all"
# files:scan reads the user files only, not appdata_<instanceid>. A cache
# rebuilt without this left 433-621 appdata folders at size -1 on prod-a:
# Nextcloud rescans such a folder on every access (~100 queries and up to
# 1.4 s per favicon/avatar request, found 2026-12-04). One run per app folder;
# preview is skipped (hundreds of thousands of files, no -1 entries there).
IID="$($SSH_CMD "$OCC config:system:get instanceid" | tr -d '[:space:]')"
# Names go into a root shell on the host: only plain ids and folder names pass
# (the instance id comes from the restored config.php).
if [[ ! "$IID" =~ ^[a-z0-9]+$ ]]; then
  echo "  WARNING: odd instance id - appdata folders not scanned"
  IID=""
fi
for APPDIR in ${IID:+$($SSH_CMD "ls $REMOTE_DATA_DIR/appdata_$IID" | grep -vx preview)}; do
  [[ "$APPDIR" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || { echo "  WARNING: skipped odd appdata folder name"; continue; }
  $SSH_CMD "$OCC files:scan-app-data $APPDIR" >/dev/null || echo "  WARNING: files:scan-app-data $APPDIR failed"
done
$SSH_CMD "k3s kubectl scale deployment/notify-push -n $NAMESPACE --replicas=1" || true
$SSH_CMD "rm -f $CRON_PAUSE_FILE"

# Security review M7 (2026-12-01): the code comes back from the backup, so a
# web shell in it would come back too. Nextcloud's own signature check shows
# every file that differs from the release (same check as the nightly
# nextcloud-integrity-check on the host). Not fatal - read the output.
echo ""
echo "Integrity check of the restored code (empty = clean):"
INTEGRITY="$($SSH_CMD "$OCC integrity:check-core" 2>&1 || true)"
if [[ -n "$INTEGRITY" ]]; then
  echo "$INTEGRITY"
  echo ""
  echo "WARNING: the restored code differs from the Nextcloud release (see above)."
  echo "Check the listed files before using the instance; changed .php files that no"
  echo "update explains can be a web shell from before the backup."
else
  echo "  core: clean"
fi
# The apps come back from the backup too (apps/ and custom_apps/ in www/).
# Since 2026-12-09 every enabled app is checked against its own signature
# (a few seconds per app, about 4 minutes for 46 apps). Apps without a
# signature of their own report here every time; the nightly check skips them
# via nextcloud_integrity_skip_apps.
APPS="$($SSH_CMD "$OCC app:list --enabled --output=json" </dev/null 2>/dev/null \
  | python3 -I -c 'import json,sys; print(" ".join(sorted(json.load(sys.stdin)["enabled"])))' 2>/dev/null || true)"
APP_INTEGRITY=""
if [[ -z "$APPS" ]]; then
  APP_INTEGRITY="occ app:list failed - apps not checked"
fi
for APP in $APPS; do
  # App ids go into a root shell on the host: only plain ids pass.
  [[ "$APP" =~ ^[a-z0-9_]+$ ]] || { APP_INTEGRITY+="### odd app id skipped"$'\n'; continue; }
  OUT="$($SSH_CMD "$OCC integrity:check-app $APP" </dev/null 2>&1 || true)"
  [[ -n "$OUT" ]] && APP_INTEGRITY+="### $APP"$'\n'"$OUT"$'\n'
done
if [[ -n "$APP_INTEGRITY" ]]; then
  echo "$APP_INTEGRITY"
  echo "WARNING: apps differ from their signed release (see above). Apps listed in"
  echo "nextcloud_integrity_skip_apps have no signature and always show up here."
else
  echo "  apps: clean"
fi

echo ""
echo "Restore complete."
echo ""
echo "Next step – re-apply Ansible config (trusted_domains, WOPI, occ settings):"
echo "  ansible-playbook nextcloud-k3s.yml --limit $ENV --ask-vault-pass"
