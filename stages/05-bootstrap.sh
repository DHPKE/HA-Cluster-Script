#!/usr/bin/env bash
# Stage 05 — bootstrap: reach the freshly installed nodes at their install-time
# IPs, install the admin SSH key (asks each root password once), check they
# are untouched, and take a hardware inventory (NICs, disks, boot disks).

DISCOVERY_DIR="${ROOT_DIR}/out/discovery"

ensure_admin_key() {
  local pub="${ADMIN_SSH_PUBKEY_FILE:-$HOME/.ssh/id_ed25519.pub}"
  if [[ ! -s "$pub" ]]; then
    warn "No SSH key at $pub"
    confirm "Create a new ed25519 key there?" || die "An SSH key is required"
    run ssh-keygen -q -t ed25519 -N '' -f "${pub%.pub}"
  fi
  ADMIN_SSH_PUBKEY_FILE="$pub"
}

# install_key N — passwordless root SSH to the node (prompts for the password once)
install_key() {
  local n="$1" ip; ip="$(node_addr "$n")"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '%s  [dry:node%s@%s] ssh-copy-id (asks root password once)%s\n' "$C_DIM" "$n" "$ip" "$C_RESET"; return 0
  fi
  if ssh "${SSH_OPTS[@]}" "root@$ip" true 2>/dev/null; then ok "node $n ($ip): key login works"; return 0; fi
  info "node $n ($ip): enter the root password you set during the Proxmox install"
  ssh-copy-id -i "$ADMIN_SSH_PUBKEY_FILE" -o StrictHostKeyChecking=accept-new "root@$ip" >/dev/null \
    || die "Could not install SSH key on $ip"
  ssh "${SSH_OPTS[@]}" "root@$ip" true || die "Key login to $ip still fails"
  ok "node $n ($ip): key installed"
}

# discover_node N — writes out/discovery/nodeN.txt
discover_node() {
  local n="$1" f="$DISCOVERY_DIR/node$1.txt"
  mkdir -p "$DISCOVERY_DIR"
  { remote_lib; echo discover; } | query_node_script "$n" >"$f" || true
  if [[ ! -s "$f" ]]; then
    [[ "$DRY_RUN" == 1 ]] || die "Discovery on node $n ($(node_addr "$n")) returned nothing"
    _fake_inventory "$n" >"$f"     # dry-run offline: plausible sample data
  fi
}

# Sample inventory for --dry-run --offline. FAKE_NICS=1|2|3 (default 2 =
# the baseline: 1G LAN NIC + 25G Ceph NIC; one OS disk, one empty disk).
# FAKE_SINGLE_NODE=n makes node n single-NIC (mixed-cluster test).
_fake_inventory() {
  local n="$1" nics="${FAKE_NICS:-2}"
  [[ "${FAKE_SINGLE_NODE:-}" == "$n" ]] && nics=1
  echo "HOST pve 9.2.0 0000000000000000000000000000000$n"
  echo "GUESTS 0 0"
  echo "CLUSTER no"
  echo "MGMTNIC eno1"
  echo "MGMTIF ${FAKE_MGMTIF:-vmbr0} 192.168.1.10$n/24"
  echo "NIC eno1 aa:bb:cc:00:0$n:01 up 1000 1000"
  (( nics >= 2 )) && echo "NIC enp65s0f0 aa:bb:cc:00:0$n:02 up 25000 25000"
  (( nics >= 3 )) && echo "NIC eno2 aa:bb:cc:00:0$n:03 up 1000 1000"
  echo "DISK sda 480103981056 0 /dev/disk/by-id/ata-SAMSUNG_MZ7L3480_S0${n}A boot int SAMSUNG_MZ7L3480"
  echo "DISK nvme0n1 3840755982336 0 /dev/disk/by-id/nvme-SAMSUNG_PM9A3_S0${n}C free int SAMSUNG_PM9A3"
  echo "DISK sdb 32015679488 0 /dev/disk/by-id/usb-SanDisk_Ultra_S0${n}U free ext SanDisk_Ultra"
}

inv() { awk -v k="$2" '$1==k' "$DISCOVERY_DIR/node$1.txt"; }   # inv N KEY

show_inventory() {
  local n="$1"
  echo "  ${C_BOLD}node $n${C_RESET} — current hostname $(inv "$n" HOST | cut -d' ' -f2), PVE $(inv "$n" HOST | cut -d' ' -f3), at $(node_addr "$n")"
  inv "$n" NIC | awk '{printf "     NIC  %-12s %s  link %-5s now %6s Mb/s  max %6s Mb/s\n", $2, $3, $4, ($5<0?"-":$5), ($6>0?$6:"?")}'
  inv "$n" DISK | awk '{printf "     DISK %-10s %7.0f GB  %-4s %-5s %-8s %s\n", $2, $3/1e9, ($4=="1"?"HDD":"SSD"), ($6=="free"?"empty":$6), ($7=="ext"?"external":"internal"), $8}'
}

stage_bootstrap() {
  ensure_admin_key
  local n
  for n in $(all_nodes); do
    if node_moved "$n"; then ok "$(node_name "$n") already moved to $(node_ip "$n")"; continue; fi
    install_key "$n"
    discover_node "$n"
    local guests cl
    guests="$(inv "$n" GUESTS | awk '{print $2+$3}')"
    cl="$(inv "$n" CLUSTER | awk '{print $2}')"
    (( ${guests:-0} == 0 )) || die "node $n has $guests guests — this installer only takes empty, fresh nodes"
    [[ "$cl" != yes ]] || die "node $n is already in a cluster — not a fresh node"
    show_inventory "$n"

    # every configured OSD disk must exist and be free
    local d state
    for d in $(nodevar "$n" OSD_DISKS); do
      state="$(awk -v p="$d" '$1=="DISK" && ($5==p || "/dev/"$2==p){print ($7=="ext" ? "ext" : $6)}' "$DISCOVERY_DIR/node$n.txt")"
      case "$state" in
        free|ceph) ;;
        boot) die "node $n: OSD disk $d holds the operating system!" ;;
        ext)  die "node $n: OSD disk $d is external/USB — use an internal disk" ;;
        used) warn "node $n: OSD disk $d has partitions/filesystem — set OSD_FORCE_ZAP=yes to wipe it" ;;
        *)    die "node $n: OSD disk $d not found" ;;
      esac
    done
  done
}
