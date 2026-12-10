#!/usr/bin/env bash
# Stage 08 — preflight: prove, per node and WITHOUT changing its config, that
# the management VLAN/subnet works before anything is moved:
#
#   1. nothing else answers on the node's future management IP
#   2. on the node: temporary VLAN device (or extra address) with the new IP and
#      a source route via MGMT_GW — exactly how traffic will flow after the move
#   3. the gateway is seen at layer 2 (ARP) on that VLAN  → VLAN reaches the port
#   4. this admin machine reaches the new IP and finds the same machine-id
#   5. everything is removed again (plus a self-destruct timer as a safety net)
#
# Runs for real even with --dry-run (only --offline skips it), so you can check
# the switch setup first:   ./install.sh --stage preflight --dry-run

PF_DEV="pvehapf0"      # temporary interface name
PF_TABLE=250           # temporary routing table / rule priority

_occupied() {          # _occupied IP — does anything answer there already?
  ping -c1 -W1 "$1" >/dev/null 2>&1 && return 0
  timeout 2 bash -c ">/dev/tcp/$1/22" 2>/dev/null && return 0
  return 1
}

_pf_cleanup_cmds() {   # shell to undo everything the test added
  local base="$1" new="$2" pfx="$3"
  cat <<EOF
ip rule del priority $PF_TABLE 2>/dev/null || true
ip route flush table $PF_TABLE 2>/dev/null || true
ip link del $PF_DEV 2>/dev/null || true
ip addr del $new/$pfx dev $base 2>/dev/null || true
${MGMT_VLAN:+ip addr del $new/$pfx dev $base.$MGMT_VLAN 2>/dev/null || true}
EOF
}

# _pf_node N — prints result lines: GW_L2 yes|no, GW_PING yes|no
_pf_node() {
  local n="$1" new pfx net
  new="$(node_ip "$n")"; pfx="$(cidr_prefix "$MGMT_CIDR")"; net="${MGMT_CIDR%/*}"
  local base cleanup
  base="$(nodevar "$n" GUEST_BRIDGE)"; base="${base:-vmbr0}"
  cleanup="$(_pf_cleanup_cmds "$base" "$new" "$pfx")"
  query_node_script "$n" <<EOF
set -u
base=$base
ok=1
t() { o=\$("\$@" 2>&1) || { ok=0; echo "PF_ERR \$*: \$o"; }; }   # run, record failures
# safety net: undo after 5 minutes even if this run is aborted
systemctl stop pve-ha-preflight.timer 2>/dev/null || true
systemctl reset-failed 'pve-ha-preflight.*' 2>/dev/null || true
systemd-run --quiet --unit=pve-ha-preflight --timer-property=RemainAfterElapse=no --on-active=300 \\
  /bin/sh -c '$(tr '\n' ';' <<<"$cleanup")' >/dev/null 2>&1 || true
$cleanup
if [ -n "$MGMT_VLAN" ]; then
  # a VLAN-filtering bridge must allow the tag on itself first (stock PVE: filtering off)
  if [ "\$(cat /sys/class/net/\$base/bridge/vlan_filtering 2>/dev/null)" = 1 ]; then
    bridge vlan add vid $MGMT_VLAN dev \$base self 2>/dev/null || true
  fi
  if ip link show \$base.$MGMT_VLAN >/dev/null 2>&1; then
    dev=\$base.$MGMT_VLAN                       # already tagged today: reuse it
  else
    t ip link add link \$base name $PF_DEV type vlan id $MGMT_VLAN
    t ip link set $PF_DEV up
    echo 2 > /proc/sys/net/ipv4/conf/$PF_DEV/rp_filter 2>/dev/null || true   # loose rp_filter for the test
    dev=$PF_DEV
  fi
else
  dev=\$base
fi
t ip addr add $new/$pfx dev \$dev noprefixroute
t ip route add $net/$pfx dev \$dev src $new table $PF_TABLE
t ip route add default via $MGMT_GW dev \$dev table $PF_TABLE
t ip rule add from $new table $PF_TABLE priority $PF_TABLE
[ "\$ok" = 1 ] && echo "PF_SETUP ok" || { echo "PF_SETUP failed"; exit 0; }
sleep 2
ping -c3 -W1 -I $new $MGMT_GW >/dev/null 2>&1 && echo "GW_PING yes" || echo "GW_PING no"
ip neigh show $MGMT_GW dev \$dev | grep -q lladdr && echo "GW_L2 yes" || echo "GW_L2 no"
EOF
}

_pf_teardown() {
  local n="$1" base="${GUEST_BRIDGE:-vmbr0}"
  { _pf_cleanup_cmds "$base" "$(node_ip "$n")" "$(cidr_prefix "$MGMT_CIDR")"
    echo "systemctl stop pve-ha-preflight.timer 2>/dev/null || true"; } | query_node_script "$n" >/dev/null || true
}

stage_preflight() {
  if [[ "${OFFLINE:-0}" == 1 ]]; then
    info "Preflight skipped (--offline). It runs for real with --dry-run alone."; return 0
  fi
  local n fails=0 tested=0
  info "Testing management network $MGMT_CIDR${MGMT_VLAN:+ on VLAN $MGMT_VLAN} (gateway $MGMT_GW) on every node"
  for n in $(all_nodes); do
    local new; new="$(node_ip "$n")"
    if node_moved "$n"; then ok "node $n already at $new"; continue; fi
    tested=$((tested + 1))
    if [[ "$new" == "$(node_bootstrap_ip "$n")" ]]; then
      ok "node $n keeps its IP $new${MGMT_VLAN:+ (VLAN change still tested by the rollback-protected move)}"; continue
    fi
    if _occupied "$new"; then
      warn "node $n: something already answers on $new — pick another management IP"; fails=$((fails + 1)); continue
    fi

    local res gw_l2 gw_ping got want
    res="$(_pf_node "$n" || true)"
    gw_l2="$(awk '$1=="GW_L2"{print $2}' <<<"$res")"; gw_ping="$(awk '$1=="GW_PING"{print $2}' <<<"$res")"
    want="$(awk '$1=="HOST"{print $4}' "$DISCOVERY_DIR/node$n.txt" 2>/dev/null)"
    got=""
    [[ "$gw_l2" == yes ]] && got="$(ssh "${SSH_OPTS[@]}" -o ConnectTimeout=5 "root@$new" cat /etc/machine-id 2>/dev/null || true)"
    _pf_teardown "$n"

    if [[ -z "$res" ]]; then
      warn "node $n: couldn't log in at $(node_bootstrap_ip "$n") — run the wizard or --stage bootstrap first (SSH key)"
      fails=$((fails + 1))
    elif ! grep -q '^PF_SETUP ok' <<<"$res"; then
      warn "node $n: couldn't create the test interface: $(grep '^PF_ERR' <<<"$res" | cut -c8- | head -n2 | xargs)"
      fails=$((fails + 1))
    elif [[ "$gw_l2" != yes ]]; then
      warn "node $n: gateway $MGMT_GW not seen${MGMT_VLAN:+ on VLAN $MGMT_VLAN} — the VLAN is probably not delivered (tagged) to this node's LAN port"
      fails=$((fails + 1))
    elif [[ -z "$got" ]]; then
      warn "node $n: VLAN works on the node (gateway answers), but THIS machine can't reach $new — check routing/firewall to $MGMT_CIDR"
      fails=$((fails + 1))
    elif [[ -n "$want" && "$got" != "$want" ]]; then
      warn "node $n: a different machine answered on $new"; fails=$((fails + 1))
    else
      ok "node $n: $new${MGMT_VLAN:+ on VLAN $MGMT_VLAN} works — gateway $([[ $gw_ping == yes ]] && echo "answers" || echo "seen (ICMP blocked)"), reachable from here"
    fi
  done
  (( fails == 0 )) || die "Preflight failed on $fails node(s). Nothing was changed. Fix the switch/routing and re-run --stage preflight."
  (( tested == 0 )) || ok "Management network verified on all nodes — safe to move"
}
