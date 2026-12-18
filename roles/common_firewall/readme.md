# common_firewall

Deploys a hardened nftables firewall ruleset on AlmaLinux 9.

## What this role does

- Renders `/etc/sysconfig/nftables.conf` from the template `templates/fw.nft.j2`
- Enables and starts the `nftables` systemd service
- Uses `table inet` – a single ruleset covering both IPv4 and IPv6
- Default policy: **DROP** on INPUT, OUTPUT, and FORWARD
- Creates one native nftables set pair per fail2ban jail (`f2b_<jail>4/6`, list `fail2ban_nft_jails` in group_vars, since 2026-10-21) plus `banned4`/`banned6` for manual bans, all with timeout-based expiry; each jail writes and unbans only in its own sets
- Optional: country filter for SSH and the Spamhaus DROP blocklist (see below)
- Drops malformed packets (XMAS, NULL), rate-limits RST floods, and rate-limits ICMP/ICMPv6

## Ports open by default

| Direction | Port / Protocol | Purpose |
|---|---|---|
| INPUT | 80, 443 TCP | HTTP/HTTPS (nginx-ingress) |
| INPUT | 10022 TCP | SSH (hardened port) |
| INPUT | from `k3s_pod_cidr` → 6443, 10250 TCP | Pods → K3s API server and kubelet (metrics-server) |
| OUTPUT | to `k3s_pod_cidr` new connections | Kubelet liveness/readiness probes (run in OUTPUT, not FORWARD) |
| INPUT | DHCPv4 (68←67), DHCPv6 (546←547) | Network configuration |
| INPUT/OUTPUT | established/related | Stateful connection tracking |
| INPUT | ICMPv4 (echo-request, time-exceeded, port-unreachable) | Rate-limited to 10/s |
| INPUT/OUTPUT | ICMPv6 (neighbour discovery, echo, etc.) | Required for IPv6 |

## K3s-specific exceptions (mandatory)

Without these three rules all pod controllers (cert-manager, coredns, metrics-server) crash:

1. **INPUT** `ip saddr {{ k3s_pod_cidr }} tcp dport { 6443, 10250 } accept`
   Pods need access to the K3s API server (port 6443, DNAT from ClusterIP 10.43.0.1:443)
   and to kubelet (port 10250, used by metrics-server).

2. **OUTPUT** `ip daddr {{ k3s_pod_cidr }} ct state new accept`
   Kubelet liveness and readiness probes originate from the host process and traverse
   the OUTPUT chain (not FORWARD). Without this rule probes fail and pods enter
   CrashLoopBackOff.

## Variables

| Variable | Example | Description |
|---|---|---|
| `k3s_pod_cidr` | `10.42.0.0/16` | K3s pod network (Flannel default) |
| `server_ipv4` | `1.2.3.4` | Public IPv4 address of the server |
| `server_ipv6` | `2a01::1` | Public IPv6 address (optional) |
| `fw_ssh_geo_countries` | `[DE]` | Optional: SSH (10022) only from these countries' IP blocks (RIPE region). Default `[]` = off |
| `fw_ssh_geo_extra` | `["198.51.100.7/32"]` | Optional: extra CIDRs always allowed for SSH when the country filter is on |
| `fw_spamhaus_drop_enabled` | `true` | Optional: drop all traffic from/to the Spamhaus DROP list. Default `false` |
| `fw_spamhaus_drop_protect` | `["203.0.113.0/24"]` | Optional: networks the list must never contain (own IPs and `fw_ssh_geo_extra` are always protected) |

## SSH country filter (optional)

With `fw_ssh_geo_countries` set, port 10022 only accepts new connections from
the IP blocks RIPE has delegated to those countries. Web (80/443) is not
affected. `/usr/local/sbin/ssh-geo-update` downloads RIPE's delegation file,
merges the blocks (DE: ~8,700 IPv4 + ~3,100 IPv6, ~1.5 MB kernel memory) and
writes `/etc/nftables/ssh-geo.nft`, which the ruleset includes - so every
reload and boot refills the sets in the same transaction. A weekly timer
(Sun 02:30-03:00) refreshes the list live; on any error (download, stale
data, a list shrinking by more than 20 %) the old list stays. The first
list is built before the ruleset is templated, so a failed download stops
the play before anything could lock SSH out.

    systemctl list-timers ssh-geo-update.timer
    journalctl -u ssh-geo-update.service
    nft get element inet filter ssh_geo4 { 1.2.3.4 }   # is this address allowed?

Locked out (abroad, foreign VPN): use the provider's web console, or add the
address to `fw_ssh_geo_extra` and run the playbook from an allowed network.

## Spamhaus DROP list (optional, since 2026-12-18)

With `fw_spamhaus_drop_enabled: true` every packet from or to a network on
the Spamhaus DROP list (hijacked or criminal netblocks, ~1,700 IPv4 + ~90
IPv6 entries, ~1,600 after merging) is dropped: input before the fail2ban
and port-scan rules, forward in both directions (pods), output before
`established`. `/usr/local/sbin/spamhaus-drop-update` downloads
`drop_v4.json`/`drop_v6.json`, checks them (record count from the metadata
line, at most 7 days old, no prefix shorter than /10 or /19, no private or
reserved ranges, no overlap with the server's own addresses,
`fw_ssh_geo_extra` or `fw_spamhaus_drop_protect`, not shrinking below half)
and writes `/etc/nftables/spamhaus-drop.nft`, which the ruleset includes.
A new file is tested with `nft -c` before it replaces the old one; on any
error the old list stays. A daily timer (02:40 local time + up to 20 min)
refreshes the list live; Spamhaus asks for at most one download per hour.
The job writes a heartbeat (`task="spamhaus_drop"`, alert after 36 h).

    systemctl list-timers spamhaus-drop-update.timer
    journalctl -u spamhaus-drop-update.service
    nft get element inet filter spamhaus_drop4 { 192.0.2.1 }   # listed?
    nft list chain inet filter input | grep spamhaus           # counters

Measuring what it catches (since 2026-12-18): the input rules come before the
fail2ban sets and use named counters, which `spamhaus-drop-metrics` (every
5 minutes) exports for node_exporter as
`spamhaus_drop_packets_total{direction="in_open|in_closed|forward|out"}` and
`spamhaus_drop_prefixes{family=...}`. `in_open` counts packets to 80/443/10022
(those would have reached nginx or sshd), `in_closed` packets the policy drop
would have stopped anyway. The counters restart at 0 after every reload and
boot - query with `increase()`. A rate-limited log line (10 a minute, level
info) names the sources: in Loki `{transport="kernel"} |= "spamhaus-drop: "`.

    sum by (direction) (increase(spamhaus_drop_packets_total[7d]))

Emergency off: `fw_spamhaus_drop_enabled: false` and run the role (removes
the sets, rules and timer); a single wrongly listed network goes into
`fw_spamhaus_drop_protect`, after which the update refuses a list containing it.

## AlmaLinux 9 note

On AlmaLinux 9 the nftables configuration file is `/etc/sysconfig/nftables.conf`,
**not** `/etc/nftables.conf` (which is the path used on Debian/Ubuntu).
The systemd unit reads from `/etc/sysconfig/nftables.conf` via the
`/etc/nftables/` include mechanism. The role writes to the correct path.

## Interaction with K3s / iptables

K3s writes its own rules next to ours (kube-proxy, Flannel and the network
policy controller; through iptables-nft, or native nftables with
`k3s_kube_proxy_nftables`). The role only ever replaces its own
`table inet filter` – never `flush ruleset`, which would delete the K3s
tables too (see CLAUDE.md).
