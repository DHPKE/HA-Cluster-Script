#!/usr/bin/env bash
# lib/wizard.sh — interactive setup. Connects to the freshly installed nodes,
# reads their hardware, then asks only what it can't find out itself.
# Writes config/cluster.conf. Press Enter to accept a [default].
# shellcheck disable=SC2034  # variables are written to the config via ${!v}

# Any answer can be preseeded for unattended runs: WIZ_<VAR>=value
# (e.g. WIZ_MGMT_VLAN=10). Array targets: WIZ_N_LAN_1 for N_LAN[1].
_preset() { local p="WIZ_${1//[^A-Za-z0-9_]/_}"; p="${p%_}"; [[ -n "${!p+x}" ]] && { printf '%s' "${!p}"; return 0; }; return 1; }

ask() {            # ask VAR "Question" "default"
  local __var="$1" q="$2" def="${3:-}" reply
  if reply="$(_preset "$__var")"; then [[ -n "$reply" ]] || reply="-"
  else read -r -p "  $q ${def:+[$def] }" reply; fi
  printf -v "$__var" '%s' "${reply:-$def}"
  [[ "${!__var}" == "-" ]] && printf -v "$__var" '%s' ""   # "-" = explicitly empty
  return 0
}
ask_yn() {         # ask_yn VAR "Question" yes|no
  local __var="$1" q="$2" def="${3:-no}" reply
  reply="$(_preset "$__var")" || read -r -p "  $q [${def}] " reply
  reply="${reply:-$def}"
  if [[ "$reply" =~ ^[Yy] ]]; then printf -v "$__var" yes; else printf -v "$__var" no; fi
}
ip_plus() { local IFS=.; read -r a b c d <<<"$1"; echo "$a.$b.$c.$((d + $2))"; }
net_base() { local ip="${1%/*}"; echo "${ip%.*}"; }

# best known speed of a NIC on node N (max of supported and current), Mb/s
nic_speed() { inv "$1" NIC | awk -v i="$2" '$2==i{s=($6>$5?$6:$5); print (s>0?s:0)}'; }
nic_state() { inv "$1" NIC | awk -v i="$2" '$2==i{print $4}'; }
fmt_speed() { local s="${1:-0}"; if (( s >= 1000 )); then echo "$((s / 1000))G"; elif (( s > 0 )); then echo "${s}M"; else echo "?"; fi; }

# derive_roles N — R_LAN (NIC carrying the install IP), R_FAST (fastest other
# NIC, for Ceph), R_EXTRA (the rest). Uses the node's own inventory.
derive_roles() {
  local n="$1"
  R_LAN="$(inv "$n" MGMTNIC | awk '{print $2}')"
  [[ -n "$R_LAN" ]] || R_LAN="$(inv "$n" NIC | awk '$4=="up"{print $2; exit}')"
  local others
  others="$(inv "$n" NIC | awk -v l="$R_LAN" '$2!=l{s=($6>$5?$6:$5); print s, $2}' | sort -k1,1rn -k2,2 | awk '{print $2}')"
  R_FAST="$(echo "$others" | sed -n 1p)"
  R_EXTRA="$(echo "$others" | sed -n '2,$p' | xargs)"
}

run_wizard() {
  local out="$CONFIG_FILE" n
  section "Proxmox HA-Cluster — setup wizard"
  echo "  Starting point: N freshly installed Proxmox VE nodes, nothing configured."
  echo "  Answers are written to $out.  Enter = accept [default], '-' = leave empty."
  if [[ -f "$out" ]] && ! confirm "  $out exists. Overwrite?"; then die "Aborted."; fi

  # ---- 1. Reach the nodes ------------------------------------------------
  echo; echo "${C_BOLD}1. Your nodes as they are now${C_RESET}"
  ask NODE_COUNT "How many Proxmox nodes?" "3"
  [[ "$NODE_COUNT" =~ ^[0-9]+$ ]] && (( NODE_COUNT >= 2 )) || die "Need at least 2 nodes"
  echo "  Enter the IP each node got during installation (shown on its console)."
  for n in $(seq 1 "$NODE_COUNT"); do
    local b; ask b "Node $n current IP" ""
    is_ipv4 "$b" || die "'$b' is not an IPv4 address"
    printf -v "NODE${n}_BOOTSTRAP_IP" '%s' "$b"
    printf -v "NODE${n}_NAME" 'node%s' "$n"
  done
  ask ADMIN_SSH_PUBKEY_FILE "Your SSH public key" "$HOME/.ssh/id_ed25519.pub"
  ensure_admin_key

  echo; echo "  Connecting (you'll be asked for each node's root password once)…"
  for n in $(all_nodes); do install_key "$n"; discover_node "$n"; done
  echo; echo "${C_BOLD}  Hardware found${C_RESET}"
  for n in $(all_nodes); do show_inventory "$n"; done

  # ---- 2. General ------------------------------------------------------------
  echo; echo "${C_BOLD}2. General${C_RESET}"
  ask CLUSTER_NAME "Cluster name" "pve-ha"
  ask DOMAIN       "DNS domain" "lab.local"
  ask TIMEZONE     "Timezone" "Europe/Berlin"
  ask KEYBOARD     "Keyboard layout" "de"
  ask ADMIN_EMAIL  "Admin e-mail (alerts)" "admin@$DOMAIN"
  ask PVE_REPO     "Repository (no-subscription|enterprise)" "no-subscription"
  QDEVICE_IP=""
  (( NODE_COUNT == 2 )) && ask QDEVICE_IP "2 nodes need a QDevice (external vote) — its IP" ""

  # ---- 3. NIC roles, per node ---------------------------------------------------
  echo; echo "${C_BOLD}3. Network cards${C_RESET}"
  echo "  LAN NIC  → management, cluster heartbeat, guest LANs/VLANs (bridge $GUEST_BRIDGE)"
  echo "  Fast NIC → Ceph storage replication + live migration (25/40/100G)"
  echo "  One NIC only → everything on it, separated by VLANs"
  local -a N_LAN N_FAST N_EXTRA
  local single_any=no dual_any=no extra_any=no
  for n in $(all_nodes); do
    derive_roles "$n"
    N_LAN[n]="$R_LAN"; N_FAST[n]="$R_FAST"; N_EXTRA[n]="$R_EXTRA"
    printf '  node %s: LAN %-10s Ceph %-12s %s\n' "$n" "$R_LAN" \
      "${R_FAST:--}${R_FAST:+ ($(fmt_speed "$(nic_speed "$n" "$R_FAST")"))}" "${R_EXTRA:+extra: $R_EXTRA}"
  done
  local accept; ask_yn accept "Use these roles?" yes
  for n in $(all_nodes); do
    if [[ "$accept" == no ]]; then
      echo "  -- node $n --"
      ask "N_LAN[$n]"  "LAN NIC(s) (several = bond)" "${N_LAN[n]}"
      ask "N_FAST[$n]" "Fast Ceph NIC ('-' = none, single-NIC layout)" "${N_FAST[n]}"
      local used=" ${N_LAN[n]} ${N_FAST[n]} "
      N_EXTRA[n]="$(inv "$n" NIC | awk '{print $2}' | while read -r x; do [[ "$used" == *" $x "* ]] || echo "$x"; done | xargs)"
    fi
    local mg; mg="$(inv "$n" MGMTNIC | awk '{print $2}')"
    [[ " ${N_LAN[n]} " == *" $mg "* ]] || warn "node $n: install IP is on $mg, not in the LAN NIC(s) — the IP move will probably roll back"
    if [[ -n "${N_FAST[n]}" ]]; then
      dual_any=yes
      local sp st; sp="$(nic_speed "$n" "${N_FAST[n]}")"; st="$(nic_state "$n" "${N_FAST[n]}")"
      (( ${sp:-0} > 0 && ${sp:-0} < 25000 )) && warn "node $n: Ceph NIC ${N_FAST[n]} is $(fmt_speed "$sp") — 25G or more recommended"
      [[ "$st" == up ]] || warn "node $n: Ceph NIC ${N_FAST[n]} has no link (cable/switch?)"
    else
      single_any=yes
    fi
    [[ -n "${N_EXTRA[n]}" ]] && extra_any=yes
  done
  if [[ "$single_any" == yes && "$dual_any" == yes ]]; then
    warn "Mixed layouts: single-NIC nodes carry Ceph on their LAN NIC — the slowest node sets the pool's pace."
  fi

  BOND_LAN_MODE="active-backup"; local extra_use=none
  if [[ "$extra_any" == yes ]]; then
    echo "  Extra NICs found. Use them as:"
    echo "    bridge = dedicated guest networks (vmbr1, vmbr2 … one per NIC)"
    echo "    bond   = bonded together with the LAN NIC (redundancy/bandwidth)"
    echo "    none   = leave unused"
    ask extra_use "Extra NICs" "bridge"
    [[ "$extra_use" == bond ]] && ask BOND_LAN_MODE "Bond mode (802.3ad needs LACP on the switch)" "active-backup"
  fi

  # ---- 4. Management network (own subnet, normally its own VLAN) ----------------
  echo; echo "${C_BOLD}4. Management network${C_RESET}  (GUI, SSH, API — its own subnet / VLAN)"
  local cur_if cur_ip cur_vlan=""
  read -r _ cur_if cur_ip < <(inv 1 MGMTIF)
  [[ "$cur_if" == *.* ]] && cur_vlan="${cur_if##*.}"
  echo "  Today node 1 is reached at ${cur_ip:-?} on ${cur_if:-?}$([[ -n "$cur_vlan" ]] && echo " (already tagged VLAN $cur_vlan)")."
  ask MGMT_CIDR "Management subnet" "$(net_base "$NODE1_BOOTSTRAP_IP").0/24"
  ask MGMT_GW   "Management gateway" "$(net_base "$MGMT_CIDR").1"
  local vdef="$cur_vlan"
  if [[ -z "$cur_vlan" ]] && ip_in_cidr "$NODE1_BOOTSTRAP_IP" "$MGMT_CIDR"; then
    echo "  The install IP is already inside $MGMT_CIDR on an untagged port: the switch most likely"
    echo "  delivers the management VLAN UNTAGGED (access port / native VLAN). Then leave the tag"
    echo "  empty — tagging it would cut the node off. Enter the VLAN ID only if the port is a trunk"
    echo "  that carries it tagged. The preflight test checks this before anything changes."
  else
    echo "  Enter the management VLAN ID as tagged on the switch trunk (empty = untagged)."
    echo "  The preflight test checks on every node that it really arrives before anything changes."
  fi
  ask MGMT_VLAN   "Management VLAN ID" "$vdef"
  ask DNS_SERVERS "DNS servers" "$MGMT_GW 1.1.1.1"
  ask NTP_SERVERS "NTP servers" "0.pool.ntp.org 1.pool.ntp.org"

  # ---- 5. Cluster + storage networks ---------------------------------------------
  echo; echo "${C_BOLD}5. Cluster heartbeat and Ceph networks${C_RESET}"
  # Heartbeat rides the LAN trunk: tag it whenever management is tagged.
  # Ceph: untagged on a dedicated fast NIC (access port / storage switch);
  # tagged only when it shares the single NIC.
  CEPH_CLUSTER_VLAN=""
  ask COROSYNC_VLAN "Cluster heartbeat (corosync) VLAN ID on the LAN trunk (empty = untagged)" \
    "$([[ -n "$MGMT_VLAN" || "$single_any" == yes ]] && echo 20)"
  if [[ "$single_any" == yes ]]; then
    ask CEPH_VLAN "Ceph VLAN ID (shares the single NIC — recommended)" "30"
  else
    ask CEPH_VLAN "Ceph VLAN ID on the fast NIC (empty = untagged, dedicated port)" ""
  fi
  local use_vlans=no; [[ -n "$CEPH_VLAN" ]] && use_vlans=yes
  ask COROSYNC_CIDR    "Corosync subnet on the LAN NIC ('-' = use management)" "10.10.20.0/24"
  ask CEPH_PUBLIC_CIDR "Ceph subnet" "10.10.30.0/24"
  local sep; ask_yn sep "Separate Ceph replication subnet? (usually not needed with one fast NIC)" no
  CEPH_CLUSTER_CIDR=""
  if [[ "$sep" == yes ]]; then
    ask CEPH_CLUSTER_CIDR "Ceph replication subnet" "10.10.40.0/24"
    [[ "$use_vlans" == yes ]] && ask CEPH_CLUSTER_VLAN "Ceph replication VLAN ID" "40"
  fi
  echo "  Jumbo frames (MTU 9000) for Ceph. Management stays at 1500 on its VLAN interface;"
  echo "  VMs keep 1500 unless their NIC is set to inherit the bridge MTU."
  ask MTU_CEPH "Ceph MTU" "9000"
  ask MIGRATION_TYPE "Live-migration transport (secure|insecure)" "secure"

  # ---- 6. Per node identity, addresses, Ceph disk ---------------------------------
  echo; echo "${C_BOLD}6. Names, addresses, Ceph disk${C_RESET}"
  local mgmt_start node_block=""
  ask mgmt_start "Management IP for node 1 (others count up)" "$(net_base "$MGMT_CIDR").11"
  for n in $(all_nodes); do
    echo "  -- node $n (now $(node_bootstrap_ip "$n"), hostname '$(inv "$n" HOST | cut -d' ' -f2)') --"
    local name mip cip pip kip osd def_ip last free nfree lan bridges="" k=1 x
    def_ip="$(ip_plus "$mgmt_start" $((n - 1)))"; last="${def_ip##*.}"
    ask name "Hostname" "pve$n"
    ask mip  "Management IP" "$def_ip"
    cip=""; [[ -n "$COROSYNC_CIDR" ]] && ask cip "Corosync IP" "$(net_base "$COROSYNC_CIDR").$last"
    ask pip  "Ceph IP" "$(net_base "$CEPH_PUBLIC_CIDR").$last"
    kip=""; [[ -n "$CEPH_CLUSTER_CIDR" ]] && ask kip "Ceph replication IP" "$(net_base "$CEPH_CLUSTER_CIDR").$last"

    # Ceph disk: internal, empty, not the OS disk
    free="$(inv "$n" DISK | awk '$6=="free" && $7=="int"{print $5}')"
    nfree=$(grep -c . <<<"$free" || true)
    if (( nfree == 1 )); then
      osd="$free"; info "Ceph disk: $osd (the only empty internal disk)"
    elif (( nfree > 1 )); then
      echo "  Empty internal disks:"; sed 's/^/     /' <<<"$free"
      ask osd "Ceph disk(s)" "$(head -n1 <<<"$free")"
    else
      warn "node $n: no empty internal disk found (OS disks and USB disks are excluded)"
      ask osd "Ceph disk path (must be empty)" ""
    fi

    lan="${N_LAN[n]}"
    case "$extra_use" in
      bond)   lan="$lan ${N_EXTRA[n]}" ;;
      bridge) for x in ${N_EXTRA[n]}; do bridges+="vmbr$k:$x "; k=$((k + 1)); done ;;
    esac
    node_block+="NODE${n}_NAME=\"$name\"; NODE${n}_BOOTSTRAP_IP=\"$(node_bootstrap_ip "$n")\"; NODE${n}_MGMT_IP=\"$mip\"
NODE${n}_COROSYNC_IP=\"$cip\"; NODE${n}_CEPH_PUBLIC_IP=\"$pip\"; NODE${n}_CEPH_CLUSTER_IP=\"$kip\"
NODE${n}_NIC_LAN=\"$(xargs <<<"$lan")\"; NODE${n}_NIC_CEPH=\"${N_FAST[n]}\"; NODE${n}_EXTRA_BRIDGES=\"$(xargs <<<"$bridges")\"
NODE${n}_OSD_DISKS=\"$(xargs <<<"$osd")\"
"
  done

  # ---- 7. Storage, SDN, templates, ops ----------------------------------------
  echo; echo "${C_BOLD}7. Ceph, guest networks, templates${C_RESET}"
  ask CEPH_VERSION   "Ceph release (tentacle|squid)" "tentacle"
  ask CEPH_POOL_NAME "RBD pool name" "vm-pool"
  ask_yn CEPH_CEPHFS "Create CephFS for ISOs/templates?" yes
  ask_yn SDN_ENABLE  "Create guest VLAN networks (SDN) on $GUEST_BRIDGE?" yes
  ask SDN_VLAN_ZONES "Guest VNets as name:vlan" "servers:100 iot:110 dmz:120"
  ask_yn SDN_VXLAN_ENABLE "VXLAN overlay between nodes?" no
  ask_yn SDN_WIREGUARD_ENABLE "WireGuard encrypted tunnels (PVE 9.2+)?" no
  SDN_WIREGUARD_CIDR="10.10.250.0/24"
  echo "  Available: ubuntu-2404 ubuntu-2604 debian-13 nodered windows-11 windows-server-2025 windows-10"
  ask TEMPLATES      "Templates to build" "ubuntu-2404 debian-13 nodered"
  WINDOWS_ISO=""
  [[ "$TEMPLATES" == *windows* ]] && ask WINDOWS_ISO "Windows ISO volume, e.g. cephfs:iso/Win11.iso (upload later)" ""
  ask BACKUP_STORAGE "Backup storage ID (PBS etc., empty = skip)" ""

  [[ "$DRY_RUN" == 1 ]] && { info "Dry-run: config not written"; return 0; }
  mkdir -p "$(dirname "$out")"
  {
    echo "# Generated by wizard on $(date -Is)"
    for v in CLUSTER_NAME DOMAIN TIMEZONE KEYBOARD ADMIN_EMAIL ADMIN_SSH_PUBKEY_FILE PVE_REPO \
             NODE_COUNT QDEVICE_IP MGMT_CIDR MGMT_GW MGMT_VLAN DNS_SERVERS NTP_SERVERS \
             COROSYNC_CIDR COROSYNC_VLAN CEPH_PUBLIC_CIDR CEPH_VLAN CEPH_CLUSTER_CIDR CEPH_CLUSTER_VLAN \
             BOND_LAN_MODE MTU_CEPH MIGRATION_TYPE SDN_ENABLE SDN_VLAN_ZONES \
             SDN_VXLAN_ENABLE SDN_WIREGUARD_ENABLE SDN_WIREGUARD_CIDR CEPH_VERSION CEPH_POOL_NAME \
             CEPH_CEPHFS TEMPLATES WINDOWS_ISO BACKUP_STORAGE; do
      printf '%s=%q\n' "$v" "${!v}"
    done
    # Fixed defaults (edit later if needed)
    cat <<'EOF'
PVE_SUBSCRIPTION_KEYS=""
MIGRATION_CIDR="$CEPH_PUBLIC_CIDR"
GUEST_BRIDGE="vmbr0"
GUEST_VLANS="2-4094"
CEPH_POOL_SIZE=3
CEPH_POOL_MIN_SIZE=2
CEPH_SCRUB_HOURS="1 6"
OSD_FORCE_ZAP="no"
HA_SHUTDOWN_POLICY="migrate"
HA_CRS_MODE="static"
HA_DYNAMIC_LB="no"
HA_WATCHDOG="softdog"
TEMPLATE_STORAGE="$CEPH_POOL_NAME"
GUEST_CPU_TYPE="x86-64-v2-AES"
VIRTIO_ISO_URL="https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
BACKUP_SCHEDULE="02:30"
BACKUP_KEEP="keep-daily=7,keep-weekly=4,keep-monthly=6"
HEALTHCHECK_INTERVAL="15min"
EOF
    echo; echo "# ---- Nodes (BOOTSTRAP_IP = address from the Proxmox installer) ----"
    echo "# NIC_LAN → $GUEST_BRIDGE (mgmt, corosync, guests) · NIC_CEPH = fast NIC (empty = single-NIC)"
    printf '%s' "$node_block"
  } >"$out"
  ok "Wrote $out"
  info "Next: ./install.sh --dry-run   then   ./install.sh"
}
