#!/usr/bin/env bash
# Stage 80 — guest templates on shared Ceph storage, so clones run (and fail
# over) on any node. Linux = cloud-init templates; Windows = prepared VM shells
# (install once, sysprep, convert to template); Node-RED = HA-managed LXC.
#
# VMID plan:  9000-9099 Linux templates · 9100-9199 Windows · 200+ services

declare -A TPL_ID=(
  [ubuntu-2404]=9000 [ubuntu-2604]=9001 [debian-13]=9002
  [windows-11]=9100 [windows-server-2025]=9101 [windows-10]=9102
  [nodered]=200
)
declare -A TPL_URL=(
  [ubuntu-2404]="https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img"
  [ubuntu-2604]="https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
  [debian-13]="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
)

_snip_store() { [[ "$CEPH_CEPHFS" == yes ]] && echo cephfs || echo local; }
_vm_exists() { [[ -n "$(query_node 1 "qm status $1 >/dev/null 2>&1 && echo y; pct status $1 >/dev/null 2>&1 && echo y" || true)" ]]; }

_vendor_snippet() {
  local store; store="$(_snip_store)"
  local dir; dir="$( [[ $store == cephfs ]] && echo /mnt/pve/cephfs || echo /var/lib/vz )/snippets"
  on_node 1 "mkdir -p $dir && cat > $dir/vendor-base.yaml <<'EOF'
#cloud-config
package_update: true
package_upgrade: true
packages: [qemu-guest-agent, chrony]
runcmd:
  - systemctl enable --now qemu-guest-agent
timezone: $TIMEZONE
EOF"
}

_linux_template() {   # _linux_template key
  local key="$1" id="${TPL_ID[$1]}" url="${TPL_URL[$1]}" img="/var/tmp/${1}.img"
  _vm_exists "$id" && { ok "tpl-$key ($id) exists"; return 0; }
  info "Building cloud-init template tpl-$key ($id)"
  on_node 1 "
    curl -fsSL -o $img '$url'
    qm create $id --name tpl-$key --ostype l26 --machine q35 --cpu $GUEST_CPU_TYPE \
      --cores 2 --memory 2048 --balloon 1024 --scsihw virtio-scsi-single \
      --net0 virtio,bridge=$GUEST_BRIDGE --agent enabled=1,fstrim_cloned_disks=1 \
      --serial0 socket --vga serial0 --rng0 source=/dev/urandom
    qm set $id --scsi0 $TEMPLATE_STORAGE:0,import-from=$img,discard=on,iothread=1,ssd=1
    qm disk resize $id scsi0 16G
    qm set $id --ide2 $TEMPLATE_STORAGE:cloudinit --boot order=scsi0 \
      --ipconfig0 ip=dhcp --ciuser admin --sshkeys /root/pve-ha-admin.pub \
      --cicustom vendor=$(_snip_store):snippets/vendor-base.yaml
    qm template $id
    rm -f $img"
}

_windows_shell() {    # _windows_shell key ostype
  local key="$1" ostype="$2" id="${TPL_ID[$1]}"
  _vm_exists "$id" && { ok "tpl-$key ($id) exists"; return 0; }
  [[ -n "$WINDOWS_ISO" ]] || { warn "WINDOWS_ISO not set — skipping $key"; return 0; }
  local tpm="--tpmstate0 $TEMPLATE_STORAGE:1,version=v2.0"
  info "Creating Windows VM shell tpl-$key ($id)"
  on_node 1 "
    qm create $id --name tpl-$key --ostype $ostype --machine q35 --bios ovmf --cpu $GUEST_CPU_TYPE \
      --cores 4 --memory 8192 --scsihw virtio-scsi-single \
      --efidisk0 $TEMPLATE_STORAGE:1,efitype=4m,pre-enrolled-keys=1 $tpm \
      --scsi0 $TEMPLATE_STORAGE:80,discard=on,iothread=1,ssd=1 \
      --net0 virtio,bridge=$GUEST_BRIDGE --agent enabled=1 \
      --ide2 $WINDOWS_ISO,media=cdrom --ide0 cephfs:iso/virtio-win.iso,media=cdrom \
      --boot 'order=scsi0;ide2'"
  info "  → Install Windows in the console (load VirtIO SCSI driver from the 2nd CD),"
  info "    install virtio-win-guest-tools, sysprep /generalize /oobe /shutdown, then: qm template $id"
}

_nodered_ct() {
  local id="${TPL_ID[nodered]}"
  _vm_exists "$id" && { ok "nodered CT ($id) exists"; return 0; }
  local store; store="$(_snip_store)"
  info "Creating Node-RED container ($id)"
  on_node 1 "
    pveam update >/dev/null
    t=\$(pveam available --section system | awk '/debian-13-standard/{print \$2}' | sort -V | tail -n1)
    [ -n \"\$t\" ] || { echo 'no debian-13 LXC template found' >&2; exit 1; }
    pveam list $store | grep -q \"\$t\" || pveam download $store \"\$t\"
    pct create $id $store:vztmpl/\$t --hostname nodered --cores 2 --memory 1024 --swap 512 \
      --rootfs $TEMPLATE_STORAGE:8 --net0 name=eth0,bridge=$GUEST_BRIDGE,ip=dhcp \
      --unprivileged 1 --features nesting=1 --onboot 1 --timezone host \
      --ssh-public-keys /root/pve-ha-admin.pub
    pct start $id; sleep 10
    pct exec $id -- bash -euc '
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -q && apt-get install -y -q nodejs npm
      npm install -g --unsafe-perm node-red
      useradd -r -m -d /var/lib/node-red -s /usr/sbin/nologin nodered || true
      cat > /etc/systemd/system/node-red.service <<EOF
[Unit]
Description=Node-RED
After=network-online.target
[Service]
User=nodered
WorkingDirectory=/var/lib/node-red
ExecStart=/usr/local/bin/node-red --userDir /var/lib/node-red
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
      systemctl daemon-reload && systemctl enable --now node-red'"
  ha_add "ct:$id"
  ok "Node-RED running in CT $id (port 1880), HA-managed"
}

stage_templates() {
  # admin key available on node1 for cloud-init / LXC
  [[ -f "$ADMIN_SSH_PUBKEY_FILE" ]] && copy_to_node 1 "$ADMIN_SSH_PUBKEY_FILE" /root/pve-ha-admin.pub
  _vendor_snippet

  if [[ "$TEMPLATES" == *windows* && "$CEPH_CEPHFS" == yes ]]; then
    on_node 1 "test -f /mnt/pve/cephfs/template/iso/virtio-win.iso || \
      pvesh create /nodes/$(node_name 1)/storage/cephfs/download-url --content iso \
        --filename virtio-win.iso --url '$VIRTIO_ISO_URL'"
  fi

  local t
  for t in $TEMPLATES; do
    case "$t" in
      ubuntu-2404|ubuntu-2604|debian-13) _linux_template "$t" ;;
      windows-11)          _windows_shell "$t" win11 ;;
      windows-server-2025) _windows_shell "$t" win11 ;;
      windows-10)          _windows_shell "$t" win10 ;;
      nodered)             _nodered_ct ;;
      *) warn "Unknown template '$t' — skipped" ;;
    esac
  done
  ok "Templates done. Clone: qm clone 9000 101 --name web01 --full 0 && ha-manager add vm:101"
}
