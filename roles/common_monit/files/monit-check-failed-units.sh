#!/bin/bash
# Managed by Ansible (common_monit) - do not edit manually.
# Monit `check program` helper: exits 0 if no systemd unit is in state
# "failed", else 1 and lists them for the alert body (2026-12-07). A oneshot
# job that fails stays "failed" until its next good run - visitor-stats-daily
# did so every night from 2026-12-03 to 2026-12-07 and nothing asked, the
# heartbeat alert only came 30 h later and only once.
mapfile -t units < <(systemctl list-units --state=failed --no-legend --plain | awk '{print $1}')
[ "${#units[@]}" -eq 0 ] && exit 0
echo "failed systemd units: ${units[*]}"
echo "Look: systemctl status <unit>; journalctl -u <unit> -b. After the fix the next good run clears it (or: systemctl reset-failed <unit>)."
exit 1
