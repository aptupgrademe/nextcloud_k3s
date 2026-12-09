# Nextcloud backup (pull, rsync + rdiff-backup)

Runs on a **backup machine** (not on the Nextcloud host). It pulls each
instance over SSH as root and needs no password: the DB dump uses
`/root/.my.cnf` on the instance.

```
/data/backup/nextcloud/            scripts (a copy of this folder) + logs/
/data/backup/nextcloud-data/<name>/
    db/     <db>_<date>_<time>.sql.gz   (last 14, verified before kept)
    www/    code + config/config.php     (K3s: /srv/nextcloud-www)
    data/   data directory incl. previews
    last-success
/data/backup/nextcloud-rdiff/      rdiff-backup history of nextcloud-data (365 days)
```

| File | Tracked | Purpose |
|---|---|---|
| `nc_backup_lib.sh` | yes | Backup logic: wait for SSH, rsync, dump + verify, rsync delta, stamp |
| `nc_rdiff.sh` | yes | Versions the instances in `INSTANCES`; waits for running backups |
| `example_backup.sh.example` | yes | Template for one instance |
| `<name>_backup.sh` | **no** (gitignored) | Filled-in copy with the real hostname |
| `instances` | **no** (gitignored) | Instance names for `nc_rdiff.sh`, one line, e.g. `prod-a prod-b` |

**How a run works, without maintenance mode on purpose:** the backup runs when
the backup machine boots and daily, often during the day, and a maintenance mode
would lock users out. Instead:

1. **rsync www + data**: moves almost everything and may take long.
2. **DB dump** (`--single-transaction`): consistent on its own, locks nothing,
   written to `.part` and kept only after `gzip -t` plus the
   "Dump completed" marker check.
3. **rsync www + data again**: only what changed since step 1, which is short.

So the dump and the files end up only seconds to a few minutes apart. The log
reports the gap ("Gap dump start -> files final"). Anything that changed
inside it is reconciled after a restore by `occ files:scan --all` (plus
`occ files:scan-app-data` per appdata folder), which `scripts/nextcloud-restore.sh` runs. At worst, metadata created in those
minutes (e.g. a new share) is missing. File data is never broken.

## Setup

```bash
cp -a scripts/nextcloud-backup/. /data/backup/nextcloud/
cp example_backup.sh.example prod-a_backup.sh   # fill in, chmod 750
echo "prod-a prod-b" > instances               # names as in nextcloud-data/ (nc_rdiff.sh)
crontab -e
  @reboot     /data/backup/nextcloud/prod-a_backup.sh
  30 12 * * * /data/backup/nextcloud/prod-a_backup.sh
  @reboot     sleep 900; /data/backup/nextcloud/nc_rdiff.sh
  15 13 * * * /data/backup/nextcloud/nc_rdiff.sh
```

The backup machine's `~/.ssh/known_hosts` must already hold each instance's
host key, because the scripts use `BatchMode`. After every success the instance
gets `/var/lib/nextcloud-backup/last-success`. Monit (`common_monit`, check
`nc_backup`) alerts when it is older than `monit_backup_max_days` (3).


### Split setup: pull host and versioning host

The pull and the versioning can live on different machines, e.g. an always-on NAS that pulls
nightly into its own storage, and a backup PC that only versions what the NAS has:

```sh
# on the NAS (as root), per instance script before sourcing the library:
DATA_ROOT=/storage/nextcloud          # -> /storage/nextcloud/<name>/{data,db,www}
LOGDIR=/var/log/backup/nextcloud
SSH_KEY=/root/.ssh/id_rsa

# on the backup PC: rdiff-backup over SSH (same rdiff-backup version on both sides)
15 13 * * * SRC=root@nas::/storage/nextcloud /data/backup/nextcloud/nc_rdiff.sh
```

`nc_rdiff.sh` first waits for a running backup of each instance (on the NAS with a remote `SRC`)
and refuses to run if an instance has no `last-success` or an empty `data/` (versioning an empty
source would record everything as deleted). `nc_backup_lib.sh` removes `last-success` right before
it starts changing the copy and writes it again only at the end, so a failed or aborted pull is
never versioned (since 2026-12-09; before that only the remote case was checked, and only that the
stamp existed). An instance that was not reachable at all keeps its old copy and stamp. The check
covers all instances together: one failed pull stops the versioning of every instance until the
next good pull, and only the log says so.
The age of each source stamp is logged, with a note from `MAX_SOURCE_AGE_H` (26) hours on, so a
missed nightly pull shows the next day. After a successful run `nc_rdiff.sh` writes
`$LOGDIR/rdiff-last-success`, next to the run logs (the `DST` tree belongs to rdiff-backup alone).
Nothing watches it yet.

## Restore (K3s instance)

```bash
B=/data/backup/nextcloud-data/prod-a          # or an older state from rdiff:
# rdiff-backup --api-version 201 restore --at 3D /data/backup/nextcloud-rdiff/prod-a /data/restore/prod-a-3d
#   (not /tmp: an older state is easily several hundred GB)
ssh root@HOST 'k3s kubectl scale deploy/nextcloud -n nextcloud --replicas=0'
rsync -a --no-D --chmod=ug-s --delete $B/www/  root@HOST:/srv/nextcloud-www/
rsync -a --no-D --chmod=ug-s --delete $B/data/ root@HOST:/data/
ssh root@HOST 'chown -R 33:33 /srv/nextcloud-www /data'
zcat $B/db/<db>_<latest>.sql.gz | ssh root@HOST 'mysql <db>'
ssh root@HOST 'k3s kubectl scale deploy/nextcloud -n nextcloud --replicas=1'
# then, as www-data in the nextcloud-fpm container:
#   occ maintenance:data-fingerprint && occ files:scan --all
#   occ files:scan-app-data <dir>  for every folder in data/appdata_<instanceid> except preview
#                                  (files:scan skips appdata; unscanned folders stay at size -1 and are
#                                  rescanned on every request - found 2026-12-04)
#   occ integrity:check-core      (empty = the restored code is the release)
#   occ integrity:check-app <app> for every enabled app (nextcloud-restore.sh does both)
```

The backup copies are owned by the backup user (owners can't be kept without
root), hence the `chown` to www-data (33). On a native install use
`/var/www/html/nextcloud` for www and restart PHP-FPM instead of scaling.

## Security (since 2026-12-01, security review M1/M7)

- **No device files, no setuid bits.** `nc_backup_lib.sh` copies with
  `-rlpt --no-D --chmod=ug-s`: whoever is root on an instance cannot plant a
  setuid binary or a device node on the backup machine. Mount the backup
  target with `nosuid,nodev,noexec` as well (fstab of the backup machine).
  The live copies on the backup machines must be updated by hand.
- **The restore brings the code back.** A web shell in `www/` returns with it,
  so `scripts/nextcloud-restore.sh` runs `occ integrity:check-core` and, since
  2026-12-09, `occ integrity:check-app` for every enabled app at the end, and
  prints a warning if the code differs from the signed releases.
- **Backup key gate (prepared, not active).** The backup machines log in as
  root with an unrestricted key. `common_ssh` can install
  `/usr/local/sbin/backup-gate` (`ssh_backup_gate_enabled: true`), a forced
  command that allows only what `nc_backup_lib.sh` sends: read-only rsync of
  the www and data paths, the dump of the listed database, the success stamp
  and `true`. The key line in `ssh_root_authorized_keys` then reads
  `restrict,from="<backup address>",command="/usr/local/sbin/backup-gate" ssh-ed25519 AAAA... backup`.
  Refused requests are logged: `journalctl -t backup-gate`. Test with one
  backup run (and one `nc_rdiff.sh` run if it uses the same key) before
  switching it on for production. `nextcloud-restore.sh` cannot run through
  the gate: it needs an admin key, not the backup key.
- **Off-site copies unencrypted.** The dumps and `config.php` hold every
  secret of the instance. Copies that leave the house belong in an encrypted
  repository (restic or borg, key not on the NAS).

