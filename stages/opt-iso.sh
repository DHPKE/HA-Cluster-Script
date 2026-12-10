#!/usr/bin/env bash
# OPTIONAL stage "iso" — only for machines WITHOUT Proxmox yet: per-node
# answer.toml + unattended install ISO. Not part of the default run.
# Runs on a Debian/PVE admin machine with proxmox-auto-install-assistant + xorriso.
#
#   1. Download the PVE ISO to iso/ (e.g. proxmox-ve_9.2-1.iso)
#   2. ./install.sh --stage iso
#   3. Boot each node from out/<node>.iso (USB via dd, or IPMI virtual media)
#   4. Continue with ./install.sh

ISO_SRC_DIR="${ROOT_DIR}/iso"
OUT_DIR="${ROOT_DIR}/out"

_answer_toml() {   # _answer_toml N
  local n="$1" disks d list="" pw_line keys=""
  disks="$(nodevar "$n" OS_DISKS)"; disks="${disks:-sda sdb}"
  for d in $disks; do list+="\"$d\", "; done
  list="[${list%, }]"

  if [[ -n "${ROOT_PASSWORD_HASH:-}" ]]; then
    pw_line="root-password-hashed = \"$ROOT_PASSWORD_HASH\""
  else
    local pw pwfile
    pwfile="$OUT_DIR/$(node_name "$n")-root-password.txt"
    pw="$(head -c 32 /dev/urandom | base64 | tr -d '/+=' | head -c 24)"
    ( umask 077; echo "$pw" >"$pwfile" )
    pw_line="root-password = \"$pw\""
  fi
  [[ -s "$ADMIN_SSH_PUBKEY_FILE" ]] && keys="\"$(<"$ADMIN_SSH_PUBKEY_FILE")\""

  local mac filter
  mac="$(nodevar "$n" MGMT_MAC)"
  if [[ -n "$mac" ]]; then
    filter="filter.ID_NET_NAME_MAC = \"*$(echo "$mac" | tr -d ':' | tr 'A-F' 'a-f')\""
  else
    filter="# no MAC given: installer uses the first NIC with link"
  fi

  cat <<EOF
# answer.toml for $(node_fqdn "$n") — generated $(date -Is)
# VERIFY: keys follow the PVE 9.x answer format (kebab-case).
[global]
keyboard = "$KEYBOARD"
country = "${COUNTRY:-de}"
fqdn = "$(node_fqdn "$n")"
mailto = "$ADMIN_EMAIL"
timezone = "$TIMEZONE"
$pw_line
root-ssh-keys = [$keys]
reboot-on-error = false

[network]
source = "from-answer"
cidr = "$(node_ip "$n")/$(cidr_prefix "$MGMT_CIDR")"
dns = "${DNS_SERVERS%% *}"
gateway = "$MGMT_GW"
$filter

[disk-setup]
filesystem = "${OS_FILESYSTEM:-zfs}"
disk-list = $list
$( [[ "${OS_FILESYSTEM:-zfs}" == zfs ]] && printf 'zfs.raid = "%s"\nzfs.compress = "lz4"\n' "${OS_ZFS_RAID:-raid1}" )

[first-boot]
source = "from-iso"
ordering = "fully-up"
EOF
}

stage_iso() {
  mkdir -p "$OUT_DIR"
  local iso n
  iso="$(find "$ISO_SRC_DIR" -maxdepth 1 -name 'proxmox-ve_*.iso' 2>/dev/null | sort -V | tail -n1 || true)"
  if [[ -z "$iso" ]]; then
    warn "No proxmox-ve_*.iso in $ISO_SRC_DIR — download it from https://www.proxmox.com/en/downloads"
    [[ "$DRY_RUN" == 1 ]] || die "ISO missing"
    iso="$ISO_SRC_DIR/proxmox-ve_9.2-1.iso"
  fi
  check_iso_deps

  # First-boot hook: marks the node as installed by this tool, enables SSH key login.
  cat >"$OUT_DIR/first-boot.sh" <<'EOF'
#!/bin/bash
echo "installed-by=pve-ha-installer $(date -Is)" > /etc/pve-ha-installer
systemctl enable --now ssh
EOF

  for n in $(all_nodes); do
    local name toml out_iso
    name="$(node_name "$n")"; toml="$OUT_DIR/$name-answer.toml"; out_iso="$OUT_DIR/$name.iso"
    _answer_toml "$n" >"$toml"
    chmod 600 "$toml"
    info "answer file: $toml"
    run proxmox-auto-install-assistant validate-answer "$toml"
    run proxmox-auto-install-assistant prepare-iso "$iso" \
        --fetch-from iso --answer-file "$toml" \
        --on-first-boot "$OUT_DIR/first-boot.sh" --output "$out_iso"
    ok "ISO for $name: $out_iso"
  done
  info "Boot each node from its ISO. Set NODE<n>_BOOTSTRAP_IP = NODE<n>_MGMT_IP, then run: ./install.sh"
}
