#!/bin/bash
# Managed by Ansible (common_monit) - do not edit manually.
# Monit `check program` helper: Nextcloud itself answers (since 2026-12-14,
# review N1). The pod probes only open a TCP port and mysql_up only sees the
# database, so a maintenance mode left on, a broken config.php or a PHP error
# kept every other check green. This asks /status.php the way a client does:
# through the ingress on 127.0.0.1 (TLS, sidecar nginx, PHP-FPM, database).
# /status.php is no bait path and 127.0.0.1 is in fail2ban's ignoreip.
# checks.conf alerts after 5 cycles (~10 min), so the short maintenance
# window of an update or a pod restart does not mail.
host="$1"
[ -z "$host" ] && exit 0
command -v curl >/dev/null 2>&1 || exit 0

if ! body=$(curl -sS --max-time 15 --resolve "$host:443:127.0.0.1" \
        "https://$host/status.php" 2>&1); then
    echo "status.php does not answer: ${body:0:200}"
    exit 1
fi
case "$body" in
    *'"installed":true'*) ;;
    *) echo "status.php: not installed or no JSON: ${body:0:200}"; exit 1 ;;
esac
case "$body" in
    *'"maintenance":false'*) ;;
    *) echo "Nextcloud is in maintenance mode: ${body:0:200}"; exit 1 ;;
esac
case "$body" in
    *'"needsDbUpgrade":false'*) ;;
    *) echo "Nextcloud needs a database upgrade (occ upgrade): ${body:0:200}"; exit 1 ;;
esac
exit 0
