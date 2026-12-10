#!/usr/bin/env bash
# lib/remote.sh — shell functions shipped to nodes (prepended to remote scripts).
# They only use tools present on a stock Proxmox VE install (no jq/python).

remote_lib() {
  cat <<'EOF'
# boot_disks: whole disks that hold the running OS (ZFS rpool, LVM VG "pve",
# or anything mounted). These must NEVER be touched.
boot_disks() {
  {
    zpool list -vHP 2>/dev/null | awk '$1 ~ /^\/dev\//{print $1}'
    pvs --noheadings -o pv_name,vg_name 2>/dev/null | awk '$2=="pve"{print $1}'
    findmnt -rno SOURCE 2>/dev/null | grep '^/dev/'
    swapon --noheadings --show=NAME 2>/dev/null
  } | while read -r p; do
    p=$(readlink -f "$p" 2>/dev/null) || continue
    lsblk -nsro NAME,TYPE "$p" 2>/dev/null | awk '$2=="disk"{print $1}'
  done | sort -u
}

# disk_state DISK -> boot | ceph | used | free
disk_state() {
  local d; d=$(basename "$(readlink -f "$1")")
  if boot_disks | grep -qx "$d"; then echo boot; return; fi
  if lsblk -nro NAME "/dev/$d" | grep -q 'ceph--'; then echo ceph; return; fi
  if [ "$(lsblk -nro NAME "/dev/$d" | wc -l)" -gt 1 ] || \
     [ -n "$(lsblk -nro FSTYPE "/dev/$d" | tr -d ' \n')" ]; then echo used; return; fi
  echo free
}

# discover: machine-readable inventory, one record per line
#   NIC  name mac state speed maxspeed          (Mb/s; speed -1 = no link)
#   DISK name bytes rota path state int|ext model
#   MGMTIF iface ip/prefix                      (where the install IP lives)
discover() {
  echo "HOST $(hostname) $(pveversion 2>/dev/null | cut -d/ -f2) $(cat /etc/machine-id)"
  echo "GUESTS $(qm list 2>/dev/null | tail -n +2 | wc -l) $(pct list 2>/dev/null | tail -n +2 | wc -l)"
  echo "CLUSTER $([ -f /etc/pve/corosync.conf ] && echo yes || echo no)"
  echo "MGMTNIC $(awk '/bridge-ports/{print $2; exit}' /etc/network/interfaces)"
  # interface + address carrying the default route today (e.g. "vmbr0 192.168.1.101/24",
  # or "vmbr0.10 …" if management is already tagged)
  local mi; mi=$(ip -o -4 route show default | awk '{print $5; exit}')
  echo "MGMTIF ${mi:--} $(ip -o -4 addr show dev "${mi:-lo}" 2>/dev/null | awk '{print $4; exit}')"
  local n i
  for n in /sys/class/net/*; do
    i=${n##*/}; [ -e "$n/device" ] || continue          # physical NICs only
    # max supported speed (works with the link down); 0 = unknown
    local max=0
    if command -v ethtool >/dev/null; then
      max=$(ethtool "$i" 2>/dev/null | sed -n '/Supported link modes/,/Supported pause/p' \
            | grep -o '[0-9]\+base' | tr -d 'base' | sort -n | tail -n1)
    fi
    echo "NIC $i $(cat "$n/address") $(cat "$n/operstate") $(cat "$n/speed" 2>/dev/null || echo -1) ${max:-0}"
  done
  local d byid
  for d in $(lsblk -dnro NAME,TYPE | awk '$2=="disk" && $1 !~ /^(zd|rbd|dm-)/{print $1}'); do
    byid=$(find /dev/disk/by-id -lname "*/$d" ! -name 'wwn-*' ! -name 'nvme-eui*' 2>/dev/null | sort | head -n1)
    # internal vs. external (USB / removable) — external disks are never offered for Ceph
    local loc=int
    if [ "$(lsblk -dno RM "/dev/$d" | tr -d ' ')" = 1 ] || [ "$(lsblk -dno TRAN "/dev/$d" | tr -d ' ')" = usb ]; then loc=ext; fi
    echo "DISK $d $(lsblk -dnbo SIZE "/dev/$d") $(lsblk -dno ROTA "/dev/$d" | tr -d ' ') ${byid:-/dev/$d} $(disk_state "/dev/$d") $loc $(lsblk -dno MODEL "/dev/$d" | tr ' ' _)"
  done
}
# --- end remote_lib ---
EOF
}
