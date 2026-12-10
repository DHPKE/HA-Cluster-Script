#!/usr/bin/env bash
# lib/config.sh — load and validate cluster.conf, per-node accessors.

CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR:-.}/config/cluster.conf}"

load_config() {
  [[ -f "$CONFIG_FILE" ]] || die "No config at $CONFIG_FILE — run: ./install.sh --stage wizard"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  validate_config
}

# nodevar N KEY — NODE<N>_<KEY> if set, else global <KEY>
nodevar() {
  local specific="NODE${1}_${2}"
  if [[ -n "${!specific:-}" ]]; then echo "${!specific}"; else echo "${!2:-}"; fi
}
node_name() { nodevar "$1" NAME; }
node_ip()   { nodevar "$1" MGMT_IP; }                       # target management IP
node_bootstrap_ip() { local b; b="$(nodevar "$1" BOOTSTRAP_IP)"; echo "${b:-$(node_ip "$1")}"; }
node_fqdn() { echo "$(node_name "$1").$DOMAIN"; }
all_nodes() { seq 1 "$NODE_COUNT"; }
other_nodes() { seq 2 "$NODE_COUNT"; }

# ---- Network roles ---------------------------------------------------------
# Single-NIC node: no separate fast NIC — Ceph shares the LAN uplink (VLANs).
node_single_nic() {
  local c; c="$(nodevar "$1" NIC_CEPH)"
  [[ -z "$c" || " $(nodevar "$1" NIC_LAN) " == *" $c "* ]]
}
# Corosync link0: own subnet on the LAN side (or mgmt IP if no corosync subnet)
corosync_link0() { if [[ -n "${COROSYNC_CIDR:-}" ]]; then nodevar "$1" COROSYNC_IP; else node_ip "$1"; fi; }
# Corosync link1: always the Ceph network — shared by all nodes, so link1 is
# consistent even in a mixed cluster (fast NIC on 2-NIC nodes, a VLAN on
# single-NIC nodes, which then have no physical link redundancy).
corosync_link1() { nodevar "$1" CEPH_PUBLIC_IP; }

# ---- Address resolver -------------------------------------------------------
# Until a node's management network has been moved (stage "network"), it is
# reached at the IP the stock installer gave it (BOOTSTRAP_IP). Afterwards at
# its target MGMT_IP. Tracked in memory (works in dry-run) and in state/.
declare -A NODE_MOVED=()
node_moved() { [[ -n "${NODE_MOVED[$1]:-}" || -f "$STATE_DIR/moved.node$1" ]]; }
mark_moved() {
  NODE_MOVED[$1]=1
  [[ "$DRY_RUN" == 1 ]] || date -Is >"$STATE_DIR/moved.node$1"
}
node_addr() { if node_moved "$1"; then node_ip "$1"; else node_bootstrap_ip "$1"; fi; }

# Nodes that run Ceph MON/MGR: first 3, or first 5 from 7 nodes up
mon_nodes() {
  local m=3; (( NODE_COUNT >= 7 )) && m=5; (( NODE_COUNT < m )) && m=$NODE_COUNT
  seq 1 "$m"
}

ip_in_cidr() {   # ip_in_cidr 10.0.0.5 10.0.0.0/24
  local ip="$1" net="${2%/*}" bits="${2#*/}" a b c d i n
  IFS=. read -r a b c d <<<"$ip"; i=$(( (a<<24)|(b<<16)|(c<<8)|d ))
  IFS=. read -r a b c d <<<"$net"; n=$(( (a<<24)|(b<<16)|(c<<8)|d ))
  local mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
  (( (i & mask) == (n & mask) ))
}

vlan_in_vids() {  # vlan_in_vids 30 "2-4094" | "10 20 30-40"
  local v="$1" r
  for r in $2; do
    if [[ "$r" == *-* ]]; then (( v >= ${r%-*} && v <= ${r#*-} )) && return 0
    else (( v == r )) && return 0; fi
  done
  return 1
}

validate_config() {
  local errs=0 n key v
  _err() { warn "config: $*"; errs=$((errs + 1)); }

  [[ "${NODE_COUNT:-0}" =~ ^[0-9]+$ ]] || _err "NODE_COUNT must be a number"
  if (( NODE_COUNT < 2 )); then _err "HA needs at least 2 nodes (3 recommended)"; fi
  if (( NODE_COUNT == 2 )) && [[ -z "${QDEVICE_IP:-}" ]]; then
    _err "2-node cluster requires QDEVICE_IP (external quorum device)"
  fi
  if (( NODE_COUNT < 3 )) && [[ "${CEPH_POOL_SIZE:-3}" -ge 3 ]]; then
    _err "Ceph size=3 needs >= 3 nodes"
  fi
  if [[ "${CEPH_TOPOLOGY:-switched}" == mesh ]]; then
    _err "CEPH_TOPOLOGY=mesh needs 2 Ceph NICs per node — not supported with one Ceph NIC"
  fi

  for n in $(all_nodes); do
    local req="NAME BOOTSTRAP_IP MGMT_IP CEPH_PUBLIC_IP OSD_DISKS NIC_LAN"
    [[ -n "${COROSYNC_CIDR:-}" ]] && req+=" COROSYNC_IP"
    [[ -n "${CEPH_CLUSTER_CIDR:-}" ]] && req+=" CEPH_CLUSTER_IP"
    for key in $req; do
      [[ -n "$(nodevar "$n" "$key")" ]] || _err "NODE${n}_${key} is empty"
    done
    for key in BOOTSTRAP_IP MGMT_IP COROSYNC_IP CEPH_PUBLIC_IP CEPH_CLUSTER_IP; do
      v="$(nodevar "$n" "$key")"
      [[ -z "$v" ]] || is_ipv4 "$v" || _err "NODE${n}_${key}='$v' is not an IPv4 address"
    done
    local pair
    for pair in COROSYNC_IP:COROSYNC_CIDR CEPH_PUBLIC_IP:CEPH_PUBLIC_CIDR CEPH_CLUSTER_IP:CEPH_CLUSTER_CIDR; do
      local cvar="${pair#*:}" c; c="${!cvar:-}"; v="$(nodevar "$n" "${pair%%:*}")"
      if [[ -n "$v" && -n "$c" ]] && is_ipv4 "$v" && ! ip_in_cidr "$v" "$c"; then
        _err "NODE${n}_${pair%%:*} $v not in ${pair#*:} $c"
      fi
    done
    [[ "$(corosync_link0 "$n")" != "$(corosync_link1 "$n")" ]] || \
      _err "node $n: both corosync links would use $(corosync_link0 "$n") — set COROSYNC_CIDR or a Ceph network"
    if node_single_nic "$n" && [[ -z "$CEPH_VLAN" ]]; then
      warn "node $n has one NIC and Ceph is untagged — consider CEPH_VLAN to separate storage traffic"
    fi
    [[ "$(node_name "$n")" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || _err "NODE${n}_NAME '$(node_name "$n")' is not a valid hostname"
    v="$(node_ip "$n")"
    if is_ipv4 "$v" && ! ip_in_cidr "$v" "$MGMT_CIDR"; then _err "NODE${n}_MGMT_IP $v not in MGMT_CIDR $MGMT_CIDR"; fi
  done

  local dup
  dup=$(for n in $(all_nodes); do node_name "$n"; node_ip "$n"; done | sort | uniq -d)
  [[ -z "$dup" ]] || _err "duplicate node names/IPs: $dup"
  dup=$(for n in $(all_nodes); do node_bootstrap_ip "$n"; done | sort | uniq -d)
  [[ -z "$dup" ]] || _err "duplicate bootstrap IPs: $dup"

  # A node must never move onto an address another node still uses
  local m
  for n in $(all_nodes); do for m in $(all_nodes); do
    (( n == m )) && continue
    [[ "$(node_ip "$n")" != "$(node_bootstrap_ip "$m")" ]] || \
      _err "NODE${n}_MGMT_IP $(node_ip "$n") is node $m's current (install) IP — pick another target"
  done; done

  # The admin machine must still reach the nodes after they move.
  v="$(node_bootstrap_ip 1)"
  if is_ipv4 "$v" && ! ip_in_cidr "$v" "$MGMT_CIDR"; then
    warn "Nodes move from their install IPs ($v…) to $MGMT_CIDR. This machine must be able to reach $MGMT_CIDR (route/VLAN), or the move will roll back."
  fi
  if [[ -n "${MGMT_VLAN:-}" ]]; then
    warn "Management becomes tagged VLAN $MGMT_VLAN — the switch port must carry it, or the move will roll back."
  fi
  local singles=""
  for n in $(all_nodes); do node_single_nic "$n" && singles+="$(node_name "$n") "; done
  if [[ -n "$singles" ]]; then
    warn "Single-NIC node(s) ${singles% }: both corosync links share one cable — no physical redundancy."
    (( $(wc -w <<<"$singles") < NODE_COUNT )) && \
      warn "Mixed cluster: Ceph on the single-NIC node(s) runs at their LAN speed (slows the whole pool), and the Ceph network must reach both the fast NICs and those LAN ports."
  fi

  # Infrastructure VLAN tags: valid range, and allowed on the VLAN-aware bridge
  local role any_single=no
  for n in $(all_nodes); do node_single_nic "$n" && any_single=yes; done
  for role in MGMT_VLAN COROSYNC_VLAN CEPH_VLAN CEPH_CLUSTER_VLAN; do
    v="${!role:-}"; [[ -z "$v" ]] && continue
    if ! [[ "$v" =~ ^[0-9]+$ ]] || (( v < 2 || v > 4094 )); then
      _err "$role=$v must be a VLAN ID between 2 and 4094 (empty = untagged)"
    # mgmt/corosync always sit on the bridge; Ceph only on single-NIC nodes
    elif [[ "$role" != CEPH* || "$any_single" == yes ]] && ! vlan_in_vids "$v" "${GUEST_VLANS:-2-4094}"; then
      _err "$role=$v is not in GUEST_VLANS ($GUEST_VLANS) — the bridge would drop it"
    fi
  done
  is_ipv4 "${MGMT_GW:-}" && ip_in_cidr "$MGMT_GW" "$MGMT_CIDR" || _err "MGMT_GW '${MGMT_GW:-}' is not inside MGMT_CIDR $MGMT_CIDR"

  # Guest VLANs must not reuse an infrastructure VLAN
  local pair tag
  for pair in ${SDN_VLAN_ZONES:-}; do
    tag="${pair##*:}"
    for role in MGMT_VLAN COROSYNC_VLAN CEPH_VLAN CEPH_CLUSTER_VLAN; do
      [[ -n "${!role:-}" && "${!role}" == "$tag" ]] && _err "guest VNet '${pair%%:*}' uses VLAN $tag, which is $role"
    done
  done
  if grep -qw windows-10 <<<"${TEMPLATES:-}"; then
    warn "Windows 10 is out of support (EOL Oct 2025, consumer ESU ended Oct 2026). Consider windows-11."
  fi

  (( errs == 0 )) || die "$errs config error(s) — fix $CONFIG_FILE"
  ok "Config valid: $CLUSTER_NAME, $NODE_COUNT nodes"
}
