#!/bin/bash
# =============================================================================
# Move folders out of one user's home into Team folders (groupfolders app).
#
#   nextcloud-teamfolder-move.sh <config>            dry run: checks + plan only
#   nextcloud-teamfolder-move.sh <config> --apply    does the move
#
# Runs as root on the Nextcloud host (K3s), e.g. copied there and started by
# hand, or with "ansible <host> -b -m script -a '<this> <config> --apply'"
# (the config must then already be on the host).
#
# Config: a bash file, see nextcloud-teamfolder-move.conf.example. Real
# configs name accounts and stay out of this public repository (docs/intern/).
#
# What the trial run on the test host taught (2026-12-18) and how this script
# handles it:
#   1. occ files:move from a home into a team folder is a rename on the same
#      disk: file IDs stay, so sync clients see a moved path, not new files.
#      Old versions stay behind in the owner's account.
#   2. The owner's old shares on the top folders keep pointing to the empty
#      leftover folders and HIDE a team folder with the same name from the
#      recipients. Shares on subfolders die (the owner lost access). Deleting
#      the leftover folder does not delete its shares - only
#      "occ sharing:delete-orphan-shares" does, after the folder is gone.
#   3. If the owner is a member of a team folder's group before the move,
#      Nextcloud renames the owner's own folder of the same name to "<name> (1)" and
#      the move goes nowhere. Members are therefore added AFTER the move, and
#      a leftover folder is only deleted when it holds no file.
#   4. Subfolder shares must be re-created by an account that keeps access to
#      the team folder: the admin group stays on every team folder. Without it
#      the re-created shares answer 503.
# =============================================================================
set -euo pipefail

CONF=${1:?usage: $0 <config> [--apply]}
APPLY=0; [ "${2:-}" = "--apply" ] && APPLY=1
# shellcheck source=/dev/null
. "$CONF"
: "${OWNER:?}" "${ADMIN_USER:?}" "${ADMIN_GROUP:=admin}"
declare -p FOLDERS >/dev/null; declare -p RESHARES >/dev/null 2>&1 || RESHARES=()

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
NS=nextcloud
DATA=/var/www/html/data
STAMP=$(date +%Y%m%d-%H%M%S)
WORK=/root/teamfolder-move-$STAMP
mkdir -p "$WORK"; chmod 700 "$WORK"
LOG=$WORK/log.txt

say()  { printf '%s\n' "$*" | tee -a "$LOG"; }
die()  { say "ABORT: $*"; exit 1; }
occ()  { k3s kubectl exec -n "$NS" deploy/nextcloud -c nextcloud-fpm -- php occ "$@"; }
inpod(){ k3s kubectl exec -n "$NS" deploy/nextcloud -c nextcloud-fpm -- "$@"; }
run()  { if [ "$APPLY" = 1 ]; then say "+ $*"; "$@" 2>&1 | tee -a "$LOG"; else say "(dry) $*"; fi; }
DB=$(mariadb -N -e "show databases" | grep -v -E "^(information_schema|mysql|performance_schema|sys)$" | head -1)
sql()  { mariadb -N "$DB" -e "$1"; }
# Files and bytes below a directory inside the pod (directories not counted).
count(){ inpod sh -c 'find "$1" -type f | wc -l; find "$1" -type f -printf "%s\n" | awk "{s+=\$1} END {print s+0}"' _ "$1" | paste -sd' '; }

say "teamfolder move  owner=$OWNER  apply=$APPLY  work=$WORK"

# --- preflight ---------------------------------------------------------------
occ status --output=json | grep -q '"maintenance":false' || die "maintenance mode is on"
occ app:list --output=json | grep -q '"groupfolders"' || die "groupfolders app not enabled"
occ user:info "$OWNER" >/dev/null || die "owner $OWNER does not exist"
occ user:info "$ADMIN_USER" --output=json | grep -q "\"$ADMIN_GROUP\"" || die "$ADMIN_USER is not in group $ADMIN_GROUP"
existing=$(occ groupfolders:list --output=json)

declare -a SRC TEAM GRP MEMB
for line in "${FOLDERS[@]}"; do
  IFS='|' read -r s t g m <<<"$line"
  SRC+=("$s"); TEAM+=("$t"); GRP+=("$g"); MEMB+=("$m")
  inpod test -d "$DATA/$OWNER/files/$s" || die "source folder missing: $OWNER/files/$s"
  printf '%s' "$existing" | grep -q "\"mount_point\":\"$t\"" && die "team folder '$t' exists already"
  inpod test -e "$DATA/$ADMIN_USER/files/$t" 2>/dev/null && die "$ADMIN_USER has an own item '$t' - it would be renamed"
  IFS=',' read -ra users <<<"$m"
  for u in "${users[@]}"; do occ user:info "$u" >/dev/null || die "member $u does not exist"; done
  occ user:info "$OWNER" --output=json | grep -q "\"$g\"" && die "$OWNER is already in group $g - the owner's own '$s' would be renamed"
  say "plan: '$s' -> team folder '$t', group '$g' ($(echo "$m" | tr ',' ' ')), now: $(count "$DATA/$OWNER/files/$s") (files bytes)"
done
for line in "${RESHARES[@]}"; do
  IFS='|' read -r p u perm <<<"$line"
  occ user:info "$u" >/dev/null || die "reshare user $u does not exist"
  say "plan: re-share '$p' with $u (permissions ${perm:-31})"
done

# Backup of every share the owner has today (for a way back), and the orphans
# that already exist (so the cleanup below is not blamed for them).
sql "SELECT s.id, s.share_type, COALESCE(s.share_with,''), s.permissions, COALESCE(s.token,''), f.path
     FROM oc_share s JOIN oc_filecache f ON f.fileid=s.file_source
     WHERE s.uid_owner='$OWNER' OR s.uid_initiator='$OWNER'" > "$WORK/shares-before.tsv"
say "shares of $OWNER saved: $(wc -l < "$WORK/shares-before.tsv") -> $WORK/shares-before.tsv"
echo n | k3s kubectl exec -i -n "$NS" deploy/nextcloud -c nextcloud-fpm -- php occ sharing:delete-orphan-shares --owner "$OWNER" \
  > "$WORK/orphans-before.txt" 2>&1 || true
say "orphan shares before: $(grep -c 'owned by' "$WORK/orphans-before.txt" || true)"

[ "$APPLY" = 1 ] || { say "dry run done - nothing changed. Re-run with --apply."; exit 0; }

# --- 1. groups (empty for now) and team folders ------------------------------
declare -a GFID
for i in "${!TEAM[@]}"; do
  occ group:info "${GRP[$i]}" >/dev/null 2>&1 || run occ group:add "${GRP[$i]}"
  id=$(occ groupfolders:create "${TEAM[$i]}" | tr -dc '0-9')
  [ -n "$id" ] || die "could not create team folder ${TEAM[$i]}"
  GFID+=("$id"); say "team folder '${TEAM[$i]}' = id $id"
  run occ groupfolders:group "$id" "${GRP[$i]}" read write share delete
  run occ groupfolders:group "$id" "$ADMIN_GROUP" read write share delete
done

# --- 2. move, top folder by top folder, child by child -----------------------
for i in "${!TEAM[@]}"; do
  s=${SRC[$i]}; t=${TEAM[$i]}
  before=$(count "$DATA/$OWNER/files/$s")
  t0=$(date +%s)
  while IFS= read -r -d '' child; do
    run occ files:move "/$OWNER/files/$s/$child" "/$ADMIN_USER/files/$t/$child"
  done < <(inpod sh -c 'cd "$1" && find . -mindepth 1 -maxdepth 1 -printf "%P\0"' _ "$DATA/$OWNER/files/$s")
  after=$(count "$DATA/__groupfolders/${GFID[$i]}")
  left=$(count "$DATA/$OWNER/files/$s")
  say "'$s': before $before | team folder $after | left behind $left | $(( $(date +%s)-t0 )) s"
  [ "$before" = "$after" ] || die "'$t': file count/size differs - stop, nothing deleted"
  [ "${left%% *}" = 0 ] || die "'$s' still holds files - stop, nothing deleted"
done

# --- 3. old shares away: empty leftovers to the trash, then orphan shares ----
for s in "${SRC[@]}"; do run occ files:delete --force "/$OWNER/files/$s"; done
run occ sharing:delete-orphan-shares --owner "$OWNER" --force

# --- 4. members in only now ---------------------------------------------------
for i in "${!TEAM[@]}"; do
  IFS=',' read -ra users <<<"${MEMB[$i]}"
  for u in "${users[@]}"; do run occ group:adduser "${GRP[$i]}" "$u"; done
done

# --- 5. re-create the subfolder shares as the admin account ------------------
if [ "${#RESHARES[@]}" -gt 0 ]; then
  url=$(occ config:system:get overwrite.cli.url)
  occ user:auth-tokens:add "$ADMIN_USER" > "$WORK/.token" 2>&1
  tok=$(grep -oE '[A-Za-z0-9]{20,}' "$WORK/.token" | tail -1); shred -u "$WORK/.token"
  [ -n "$tok" ] || die "no temporary app password for $ADMIN_USER"
  # Password in a 0600 file, not on the curl command line (visible in ps).
  host=${url#*://}; host=${host%%/*}
  (umask 077; printf 'machine %s login %s password %s\n' "$host" "$ADMIN_USER" "$tok" > "$WORK/.netrc")
  tokid=$(occ user:auth-tokens:list "$ADMIN_USER" --output=json | python3 -c 'import sys,json; print(max(t["id"] for t in json.load(sys.stdin)))')
  for line in "${RESHARES[@]}"; do
    IFS='|' read -r p u perm <<<"$line"
    code=$(curl -s -o "$WORK/ocs.json" -w '%{http_code}' --netrc-file "$WORK/.netrc" -H 'OCS-APIRequest: true' \
      --data-urlencode "path=/$p" --data-urlencode "shareWith=$u" -d shareType=0 -d "permissions=${perm:-31}" \
      "$url/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json")
    say "re-share '$p' -> $u: HTTP $code $(grep -o '"statuscode":[0-9]*' "$WORK/ocs.json")"
  done
  shred -u "$WORK/.netrc"; unset tok
  occ user:auth-tokens:delete "$ADMIN_USER" "$tokid" >/dev/null && say "temporary app password removed"
fi

# --- 6. check -----------------------------------------------------------------
occ groupfolders:list | tee -a "$LOG"
for line in "${RESHARES[@]}"; do
  IFS='|' read -r p u perm <<<"$line"
  n=$(sql "SELECT COUNT(*) FROM oc_share WHERE share_with='$u' AND uid_initiator='$ADMIN_USER' AND file_target='/$(basename "$p")'")
  say "check re-share '$p' -> $u: $n"
done
say "done. Log and share backup: $WORK"
