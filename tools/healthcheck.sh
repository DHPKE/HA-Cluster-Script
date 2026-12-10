#!/usr/bin/env bash
# pve-healthcheck — quick cluster health check. Runs on any PVE node.
# Installed by stage 90 as /usr/local/sbin/pve-healthcheck with a systemd timer.
# Exit code: 0 = OK, 1 = warnings, 2 = critical.   --quiet: only print problems.
set -uo pipefail

QUIET=0; [[ "${1:-}" == --quiet ]] && QUIET=1
MAILTO="${MAILTO:-root}"
rc=0; report=""

ok()   { (( QUIET )) || report+="OK    $*"$'\n'; }
warn() { report+="WARN  $*"$'\n'; (( rc < 1 )) && rc=1; }
crit() { report+="CRIT  $*"$'\n'; rc=2; }

# Cluster quorum
if pvecm status 2>/dev/null | grep -q 'Quorate:.*Yes'; then ok "cluster quorate"
else crit "cluster NOT quorate"; fi

# Corosync links
down=$(corosync-cfgtool -s 2>/dev/null | grep -ci 'disconnected' || true)
(( down == 0 )) && ok "corosync links up" || warn "$down corosync link(s) disconnected"

# Ceph
if command -v ceph >/dev/null; then
  h=$(ceph health 2>/dev/null | awk '{print $1}')
  case "$h" in
    HEALTH_OK)   ok "ceph $h" ;;
    HEALTH_WARN) warn "ceph $h: $(ceph health 2>/dev/null | cut -c13-120)" ;;
    *)           crit "ceph ${h:-unreachable}" ;;
  esac
  used=$(ceph df -f json 2>/dev/null | jq -r '((.stats.total_used_raw_ratio // 0) * 100) | floor' 2>/dev/null || echo 0)
  (( used < 70 )) && ok "ceph raw usage ${used}%" || warn "ceph raw usage ${used}% (keep < 70% so a node can fail)"
fi

# HA manager
ha=$(ha-manager status 2>/dev/null)
grep -q 'quorum OK' <<<"$ha" && ok "ha-manager quorum" || crit "ha-manager without quorum"
bad=$(grep -E '^service .*\((.*), (error|fence|recovery)' <<<"$ha" || true)
[[ -z "$bad" ]] && ok "HA services healthy" || crit "HA services in trouble: $bad"

# Time sync (Ceph: < 50 ms)
off=$(chronyc tracking 2>/dev/null | awk '/System time/{print $4}')
if [[ -n "$off" ]] && awk -v o="$off" 'BEGIN{exit !(o < 0.05)}'; then ok "clock offset ${off}s"
else warn "clock offset ${off:-unknown}s"; fi

# Local disk usage
while read -r pct mnt; do
  p=${pct%\%}; (( p < 85 )) && ok "$mnt ${pct}" || warn "$mnt at ${pct}"
done < <(df -P / /var/lib/vz 2>/dev/null | awk 'NR>1{print $5, $6}' | sort -u)

# SMART
for d in $(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}'); do
  s=$(smartctl -H "/dev/$d" 2>/dev/null | grep -Ei 'result|status' | head -1)
  [[ -z "$s" || "$s" =~ PASSED|OK ]] && ok "SMART $d" || crit "SMART $d: $s"
done

printf '%s' "$report"

# Mail only when the problem set changes (no mail storm every 15 minutes)
state=/run/pve-healthcheck.last
sig=$(grep -E '^(WARN|CRIT)' <<<"$report" | md5sum | cut -c1-32)
if [[ ! -t 1 && "$sig" != "$(cat "$state" 2>/dev/null)" ]]; then
  echo "$sig" >"$state"
  if command -v sendmail >/dev/null; then
    status=$(case $rc in 0) echo RECOVERED;; 1) echo WARNING;; *) echo CRITICAL;; esac)
    printf 'Subject: [pve-health] %s on %s\n\n%s' "$status" "$(hostname)" "$report" | sendmail "$MAILTO"
  fi
fi
exit "$rc"
