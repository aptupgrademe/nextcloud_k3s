#!/bin/bash
# Managed by Ansible (common_monit) - do not edit manually.
# Monit `check program` helper: every K3s pod is either finished (Completed)
# or Running with all its containers ready. Everything else is reported -
# also a pod that is only starting, so checks.conf alerts after 5 cycles
# (~10 min), not at once. Until 2026-12-11 this looked for a list of known bad
# states: it missed others (Pending, CreateContainerConfigError, Init:Error,
# Evicted, ...) and took a kubectl that did not answer for "all fine".
command -v k3s >/dev/null 2>&1 || exit 0
if ! pods=$(timeout 60 k3s kubectl --request-timeout=30s get pods -A --no-headers 2>&1); then
    echo "K3s API does not answer: ${pods:0:200}"
    exit 1
fi
bad=$(printf '%s\n' "$pods" | awk '
    NF < 4 || $4 == "Completed" { next }
    { split($3, r, "/") }
    $4 != "Running" || r[1] != r[2] { print $1 "/" $2 " (" $4 ", ready " $3 ")" }' | paste -sd', ' -)
[ -z "$bad" ] && exit 0
echo "K3s pods in a bad state: $bad"
exit 1
