# CLAUDE.md – working notes for AI assistants (and humans) in this repo

This file is read at the start of every Claude Code session. It holds **how we
work here and why things are the way they are**, so that the same lessons do
not have to be learned twice. It is public: no hostnames, addresses, provider
names, personal data or secrets – those stay in the gitignored inventory and
`docs/intern/`.

The long explanations live where the setting lives: in the comments of the
roles (look for "found 2026-…"), in `docs/` (operations guides in DE/EN/FR)
and in the README. This file only points the way and lists the traps.

## Layout

- Playbooks: `nextcloud-k3s.yml` (Nextcloud hosts), `nextcloud-update.yml`
  (updates, one host at a time).
- Roles: `common_*` (base), `next_*` (Nextcloud).
- Variables: `inventory/group_vars/all/main.yml`, pinned versions in
  `inventory/group_vars/all/versions.yml`. Real `host_vars` are gitignored;
  `*.example` files show the structure.
- Backup scripts: `scripts/nextcloud-backup/` (live copies run on the backup
  machines; keep both in sync).
- History: split from `www_k3s` (archived, tag `final-before-split`). The blog has
  its own repository; hardening fixes are not shared automatically, so check
  whether a security fix here also applies there.

## How we work

- **Lint the whole repo** before committing: `ansible-lint` (the CI runs it on
  everything, not per role). Pre-commit runs gitleaks, yamllint, ansible-lint.
- **Check mode first** (`--check --diff`), then the real run, **one host at a
  time** and with `-l <host>` (parallel runs on one host collided on the rpm
  lock). Afterwards a drift check (`scripts/check-drift.sh` or the same tags in
  `--check`) must show `changed=0`.
- **After any `--tags` run, also run `--tags common_rkhunter,common_aide_refresh`**,
  otherwise AIDE and rkhunter mail about the changed files at night.
- **Secret check before every commit and push**: read the full diff, grep for
  passwords/keys/IPs. Never print vault contents; mask passwords in command
  output (`MYSQL_PWD`, `REDISCLI_AUTH`, `sed` the `password`/`secret` lines).
  Instance and host names stay out of commit messages too: the repository and its history are
  public, and the blog links to the commits (older commits still name the two instances; left as is).
- **No push without an explicit OK** from the repository owner.
- **Fix stale comments and docs immediately** when found; docs exist in three
  languages (`docs/*-operations|-betrieb|-exploitation.html`). Each HTML doc also exists as
  `docs/*.pdf`, rendered from it (headless Chromium, A4): the HTML is the source,
  re-render the PDFs after every change so they never go stale.
- **Delete only what is certainly dead** – data of disabled apps stays; back up
  first, count live rows.

## Traps we already fell into (and the rule that came out of it)

### Updates
- **dnf-automatic with `upgrade_type = security` never touches vendor repositories** (Grafana, Rancher
  k3s-selinux, MariaDB, nginx.org on the blog): they publish no updateinfo, so nothing in them counts as a
  security fix (found 2026-11-20). `update-vendor-repos` (common_dnf_automatic, list in
  `dnf_automatic_vendor_repos`) takes every update from the listed repos at 02:15, MariaDB included (only
  patch releases of the series pinned in the repo; mariadbd is restarted at 03:45 - check `ps -eZ | grep mariadbd`
  shows mysqld_t after the first automatic update).

### SELinux
- **NoNewPrivileges blocks domain transitions.** Under NNP the policy only
  allows a transition into a domain that grants `nnp_transition`. MariaDB
  started via `/bin/sh` stayed in `initrc_t` for five weeks while everything
  said "enforcing" (fix: exec `mariadbd` directly). Redis needed the local module
  `homelab_redis_nnp` (`init_nnp_daemon_domain`). Many sandbox options
  (`SystemCallFilter`, `MemoryDenyWriteExecute`, `RestrictNamespaces`, …)
  **imply** NNP – leaving `NoNewPrivileges` out does not help.
- **A program can have a different domain from a service than from your shell.** msmtp from an SSH
  session stays unconfined; from a systemd unit or cron job it changes to `sendmail_t`, which may not
  write `var_log_t` - the mail went out, only the log line was denied (found 2026-12-08). Test such
  paths from the real context (`systemd-run --wait`, `runcon ... system_cronjob_t`), not by hand.
- **After every unit/sandbox change: `ps -eZ | grep <daemon>`**, not only
  `systemctl status`. A daemon can be "active (running)" in the wrong domain.
- **K3s only confines pods with `selinux: true` and `k3s-selinux`**, and the
  binary must be relabelled (`restorecon`) after every download.
- **Files Ansible creates inherit the parent directory's type** (e.g. unit
  drop-in directories get `systemd_unit_file_t` instead of `mysqld_unit_file_t`)
  – `restorecon` after creating them.
- **Own domains (`homelab_*`) go through a permissive learning phase first.**
  Export the AVCs, review them, write the rules by hand with refpolicy macros.
  Never apply `audit2allow -M` blindly. Restart the service once in permissive
  mode to catch start-only accesses (bind, config reads) – `audit.log` rotates
  fast while a permissive domain floods it.
- `.fc` paths must use `/var/run/…`, not `/run/…` (`file_contexts.subs_dist`) – on EL9; reversed on EL10, see below.
- **`dontaudit` rules hide denials** – also in the permissive learning phase,
  which then allows them silently. node_exporter could not read
  `/proc/1/mountinfo` after the switch to enforcing (no AVC, just
  `permission denied` in its own log) and the disk metrics were gone for two
  days. After enforcing: check the service's own log and
  `node_scrape_collector_success`; `semodule -DB` shows hidden denials
  (`semodule -B` restores the rules).

### systemd and SSH
- **SSH sessions are sandboxed** (no writes to kernel tunables, no namespaces):
  `sysctl -w`, `nsenter`, `tcpdump` fail there. Use
  `systemd-run --wait --pipe --collect …`.
- **SSH sessions live in sshd's own mount namespace.** A mount made there
  (`ansible.posix.mount state: mounted`) never reaches the host, and a later
  host mount stacks on top of it – the module then misreads the source and
  remounts on every run, doubling the stack (found 2026-11-21: 129 layers of
  `/var/tmp`, host `/tmp` not hardened at all). Mount via `systemd-run`, write
  fstab with `state: present`; read mounts from `/proc/1/mountinfo`.
- **`/tmp` is on disk and `noexec`** on the hosts; it is not emptied by a
  reboot. Clean up downloads/extractions yourself; run scripts from stdin.
- **No `%` in a crontab command** (`ansible.builtin.cron` `job:`): cron turns it into a newline and
  feeds the rest to stdin. The inline AIDE check with `printf '%s\n'` was cut off there and no AIDE
  check ran on any host from 2026-12-02 until 2026-12-04 - put such logic in a script.
- **`PrivateTmp=yes` and `TemporaryFileSystem=/tmp` must not be combined** –
  the private disk directory wins and the tmpfs is silently ignored.
- **`systemd-run -p User=<uid>` needs a passwd entry** for that uid, or the unit dies with
  `217/USER` before the program starts (ClamAV as uid 33, found 2026-12-02 on test: the new sandboxed
  nightly scan never ran once; production still had the old root scan). In such sandboxed units
  `--pipe` and file descriptors delivered no output; log to the journal of a uniquely named unit and read it with `journalctl _SYSTEMD_UNIT=`.
- **`InaccessiblePaths=` cannot cover `/etc/shadow` or `/etc/gshadow`**: SELinux denies systemd the
  mount over `shadow_t`, and the unit dies at step NAMESPACE before the program starts. Known since the
  Alloy sandbox in nextcloud_k3s, but only as a comment there, so the blog's visitor-stats unit got the
  same list on 2026-12-01 and did not run from 2026-12-03 to 2026-12-07. Its `ExecStartPost=` heartbeat
  also ran as the unit's non-root `User=` and could not write the textfile directory - such posts
  need the `+` prefix. Rule: **after every sandbox or `User=` change, start the unit once for real**
  (`systemctl start`, then check the result and the heartbeat) - `--check` and `daemon-reload` prove nothing.
- **Check mode cannot see what a real run creates first** (a key file, a download directory, a
  system user): the first `--check` of a change can fail there although the real run is fine.
  Compare with the test host's real run before treating it as a bug.

### nftables and fail2ban
- **External tests never use bait paths.** `/.env`, `/.git/…` and `/wp-login.php` are
  traps for the `bad-paths`/scanner jails: two such requests from a test on
  2026-12-07 banned the home IP on both Nextcloud hosts for an hour (web and
  SSH). Test from outside only with `/status.php`, `/`, `/robots.txt`; check
  bait-path rules from the host itself (127.0.0.1 is in `ignoreip`) or look at
  the ingress log.
- **Any test from outside can ban the home IP - plan for it.** Not only bait paths:
  a whole-site crawl (~3650 requests, 6 parallel connections and ~20 deliberate 404s,
  2026-12-22) banned the home address for 27 minutes, SSH 10022 included, so a pending
  blog deploy sat still. Port and connect tests on filtered ports do the same. Rule:
  crawl the local `public/` tree, not the live site; from outside fetch only valid paths,
  sequentially and with a pause; and say beforehand that a test may ban, so the ban is a
  decision and not a surprise. This applies to subagents too - brief them with it.
- **Replace only our own table** (`table inet filter` / `delete table inet
  filter` / rebuild, one transaction). `flush ruleset` also deletes K3s's tables
  (kube-proxy, flannel, network policies) and breaks pod → service traffic for
  30–90 s.
- **A reload empties our sets** – the handler restarts fail2ban, which re-applies
  its active bans.
- **One set pair per fail2ban jail** (`fail2ban_nft_jails`). With one shared set,
  the unban of a short jail removed addresses that a longer jail still banned.
  Monit's `f2b_sets` check compares fail2ban with the sets.
- **NodePorts are reachable on every local address**; the drop chain runs at
  priority −150 (after conntrack) and drops only `ct state new` – at `raw`
  priority it also dropped replies to outgoing pod connections.
- **kube-proxy in nftables mode has no NodePorts on 127.0.0.1** (by design upstream).
  An existing keep-alive connection kept working through conntrack, so Prometheus showed the
  target "up" while every new connection was refused (found 2026-11-23, experiment
  `k3s_kube_proxy_nftables` on test). Scrape via `k3s_nodeport_scrape_ip`. Flannel and the policy
  controller still load nft_compat/ip_set, so the EL10 "unmaintained" warnings stay either way.
- **Pod network namespaces copy the host's `all`/`default` sysctls** (e.g.
  `log_martians`) – set per interface where only the host is meant.
- MLD packets sit behind a hop-by-hop header, so `nexthdr ipv6-icmp` never
  matches them.

### Kubernetes / K3s
- **`subPath` mounts never update in a running pod.** The pod template carries a
  checksum annotation over every mounted ConfigMap **and Secret**; otherwise a
  changed config or rotated password only arrives at the next accidental restart.
- **NetworkPolicies are enforced by K3s's own controller** (kube-router). Calico
  never matched a pod here (Flannel creates `veth*`, Felix only handles `cali*`).
- **HTTP/3 and reloads:** a worker kept alive by a long-lived connection stays in
  "shutting down" and still holds the shared UDP 443 sockets; about 1 of 8 QUIC
  connections then hung on an 8-worker host (`ps -eo args | grep 'shutting down'`).
  HTTP/2 is not affected. Upstream fixes it only with `quic_bpf`, so HTTP/3 stays off
  on all hosts (the switch `ingress_http3_enabled` remains). Test with several
  client stacks and many runs: 8 clean downloads proved nothing, and my first suspect (the client) was wrong.
- **A K3s patch release can bring new bundled charts.** v1.37.3 added `gateway-api-crd`, whose
  helm-install job failed in an endless loop (exit 0, a new pod every ~15 s, k3s server ~100 % CPU,
  load 5 instead of 1.2) - unnoticed by all checks until a manual health check two hours later
  (2026-12-05). Now in the `disable` list. After every K3s upgrade:
  `ls /var/lib/rancher/k3s/server/manifests/` and `kubectl get pods -n kube-system | grep helm-install`.
- In PromQL, `sum` over a container name adds old and new pods during a rollout
  – aggregate `by (pod)`.
- **A changed ServiceAccount recreates the ingress DaemonSet pod** (hostNetwork, one per host):
  about 40 s without HTTPS on the larger instance (2026-12-02). Plan it in a quiet hour and restart
  fail2ban afterwards.

### Nextcloud
- **A MariaDB series change is never "just the repo"** (EL9, 10.11 -> 11.8 on 2026-11-23): the 11.x
  server package refuses to install over 10.x, but dnf still lifts client/common/shared and leaves a 10.11
  server with 11.8 libraries (happened on test). Raise `nextcloud_mariadb_repo_version` and run
  `--tags next_packages,next_mariadb` in one go - `series_upgrade.yml` dumps, swaps the server package and
  runs `mariadb-upgrade`. An 11.x client requires TLS: dumping a 10.x server needs `--skip-ssl`.
- **OPcache runs with `validate_timestamps=0`** – after `occ upgrade` or
  `occ app:update` the pod must be restarted, or old bytecode keeps running.
- Config files load as `config.php`, then `*.config.php` alphabetically (later
  wins). notify_push reads only `config.php`.
- **Previews are tracked in the database** (`oc_previews`) since NC 32 – remove
  them with `occ preview:cleanup`, never with `rm`.
- The preview JPEG quality is an app config value (`preview jpeg_quality`),
  not a `config.php` key.

### Monitoring and alerts
- **Grafana alert rules need `condition`**; with `execErrState: OK` a broken rule
  looks green forever. Check the rule state, not the absence of mail.
- Monit watches the services Prometheus/Grafana cannot alert about themselves
  (if Prometheus stops, every rule stays quietly green).
- **Never compare hosts on one measurement window.** A "5x slower" instance on
  2026-12-18 was one outlier hour; over 33 hourly e2e runs it was the faster one.
  Compare medians over many runs before calling something a host problem.
- **The sum of `request_time` over parallel requests is not waiting time**: one
  second of congestion with 180 files in flight adds 180 s to the sum. Use the
  wall clock of the page load (e2e steps) for user impact.
- **kubelet "Housekeeping took longer than expected" (1-4 s instead of 1 s) is cosmetic** here: it
  appears on both instances (more on the larger one, peak during the nightly jobs), was not changed by
  offsetting cron.php, and the e2e page loads show no user impact. Decided 2026-12-18 not to chase it further.
- **Check the current settings before proposing a tuning.** Password policy
  (min length 12, HIBP), preview size (2048) and preview pre-generation were
  already in place when they were suggested again on 2026-12-18 - grep the
  roles and read the live `occ config:list` first.

### AlmaLinux 10 (tested 2026-11-21, production stays on 9)
- **Every 9/10 difference goes through `inventory/group_vars/all/os.yml`** (derived from the facts), never a
  copied role. EL9 must render byte-identical: diff a new template's EL9 output against the old file; explain in
  `.te.j2` with a Jinja comment `{# #}` so the built module on EL9 stays the same and is not rebuilt.
- **SELinux `/run` alias is reversed**: `file_contexts.subs_dist` has `/run /var/run` on EL9 but `/var/run /run`
  on EL10 – `.fc` entries take `os_selinux_run_dir`. The rule above (".fc must use /var/run") is EL9 only.
- **K3s netfilter modules** (`br_netfilter`, `nft_compat`, `xt_*`) are in `kernel-modules-extra` on EL10;
  without them pods cannot reach the API ClusterIP (CoreDNS never ready, Helm timeouts). Check modules
  through `systemd-run`: `ProtectKernelModules` hides `/usr/lib/modules` in SSH sessions.
- No DNF modules, no Redis (Valkey, same `redis_t` types), no `/etc/systemd/journald.conf`, audit rules in
  the `audit-rules` package, k3s-selinux only in Rancher's testing channel (`rpm-testing.rancher.io`).
- **EL10 runs MariaDB 11.8** (`mariadb11.8-server`, Nextcloud 35's recommendation; 10.11 is its minimum).
  11.8 calls `chown` – `~@privileged` killed it with SIGSYS (`status=31/SYS`, audit `SECCOMP syscall=92`).
  **For `SystemCallFilter` the later line wins**: an allow (`@chown`) must sit in a drop-in that sorts
  after the one with `~@privileged` (`99-zz-el10.conf`). A package swap left `mariadb.service` disabled.
- **`restorecon -F` resets the SELinux user too**: files written from an SSH session are `unconfined_u`, so
  `-F` "fixed" them on every run and restarted services for nothing. Use `-R` without `-F`.
- **AIDE 0.19.2 can hang with several workers** (2.5 h in `pcre2_match` once, test host 2026-11-21): every
  AIDE run has a time limit (`aide_timeout_prefix`, `aide_runtime_max_opt` in `os.yml`; EL9 too since
  2026-12-01, AlmaLinux 9.9 ships the same AIDE).
- **`ssh` in a script swallows stdin** – a later `read` gets EOF and `set -e` ends the script silently.
  Give such ssh calls `</dev/null`.

### CI
- **No apostrophe in a comment inside a `shell:` block** – ansible-lint fails
  with `parser-error: failed at splitting arguments` (unbalanced quote).
- A Lint failure after ~30 s is usually `ansible-galaxy` (cache/download), not
  the code – re-run before changing anything.
