#!/usr/bin/env bash
# =============================================================================
#  post-setup.sh — the jobs left after building a cluster. Run as root on any
#  cluster node.
#
#    ./install.sh post-setup status                 # what is still open (read-only)
#    ./install.sh post-setup update                 # update all nodes, one at a time
#    ./install.sh post-setup backup --nfs SERVER:/export     # add NFS target + nightly job
#    ./install.sh post-setup backup --storage ID             # nightly job on existing storage
#    ./install.sh post-setup restore-vms            # recreate VMs from saved configs
#    ./install.sh post-setup ssh-keys               # list keys with root access
#    ./install.sh post-setup ssh-keys --remove COMMENT       # revoke one
#
#  Options:
#    --dry-run          only show what would happen
#    -y, --yes          don't ask for confirmation
#    --schedule TIME    backup time (default 02:30)
#    --keep RULES       retention (default keep-daily=7,keep-weekly=4)
#    --from DIR         saved VM configs (default /root/old-vm-configs)
#    --disks STORAGE    storage for recreated VM disks (default local-lvm)
#
#  restore-vms rebuilds the VM's SETTINGS (CPU, memory, MAC address, disk size)
#  with EMPTY disks. It cannot bring back data: reinstall inside the VM, or
#  restore a backup instead.
# =============================================================================
set -Eeuo pipefail
trap 'printf "\e[31m✘ Failed at line %s: %s\e[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

CMD="" DRY=0 YES=0 NFS="" STORAGE="" REMOVE=""
SCHEDULE="02:30" KEEP="keep-daily=7,keep-weekly=4"
FROM=/root/old-vm-configs DISKS=local-lvm
JOB_ID=nightly-all

ok()      { printf '  \e[32m✔\e[0m %s\n' "$*"; }
warn()    { printf '  \e[33m!\e[0m %s\n' "$*"; }
info()    { printf '  • %s\n' "$*"; }
die()     { printf '\e[31m✘ %s\e[0m\n' "$*" >&2; exit 1; }
section() { printf '\n\e[1m━━ %s ━━\e[0m\n' "$*"; }
usage()   { awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; }
confirm() {
  (( YES )) && return 0
  local reply; read -r -p "$1 [y/N] " reply; [[ "$reply" =~ ^[Yy] ]] || die "Aborted"
}

node_ips()  { awk '$1=="ring0_addr:"{print $2}' /etc/pve/corosync.conf; }
node_ssh()  { local ip="$1"; shift; ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "root@$ip" "$@"; }
backup_jobs() { pvesh get /cluster/backup --output-format json 2>/dev/null || echo '[]'; }
# does a VM/CT with this ID exist anywhere in the cluster?
vmid_used() { compgen -G "/etc/pve/nodes/*/qemu-server/$1.conf" >/dev/null || compgen -G "/etc/pve/nodes/*/lxc/$1.conf" >/dev/null; }
# comments of authorized keys that don't belong to a cluster node
foreign_keys() {
  local names; names="$(ls /etc/pve/nodes)"
  awk 'NF>=2 && $1 !~ /^#/ {print (NF>=3 ? $NF : "(no-comment)")}' /root/.ssh/authorized_keys | sort -u |
    while read -r c; do grep -qxF "${c#root@}" <<<"$names" || echo "$c"; done
}

# ---- status ------------------------------------------------------------------
cmd_status() {
  section "Versions"
  local ip v all=""
  for ip in $(node_ips); do
    v="$(node_ssh "$ip" 'echo "$(hostname) $(pveversion | cut -d/ -f2)"' || echo "$ip unreachable")"
    echo "  $v"; all+="${v##* }"$'\n'
  done
  if [[ "$(grep . <<<"$all" | sort -u | wc -l)" == 1 ]]; then ok "All nodes on the same version"
  else warn "Versions differ → post-setup update"; fi

  section "Backups"
  if grep -q '"id"' <<<"$(backup_jobs)"; then ok "A backup job exists"
  else warn "No backup job → post-setup backup --nfs SERVER:/export"; fi

  section "VMs to recreate"
  local f id open=0
  for f in "$FROM"/*.conf; do
    [[ -e "$f" ]] || continue
    id="$(basename "$f" .conf)"
    vmid_used "$id" || { warn "VM $id $(sed -n 's/^name: /(/p' "$f" | sed 's/$/)/' | head -n1) → post-setup restore-vms"; open=1; }
  done
  (( open )) || ok "None (saved configs in $FROM)"

  section "Root SSH access from outside the cluster"
  local keys; keys="$(foreign_keys)"
  if [[ -n "$keys" ]]; then
    while read -r f; do warn "$f"; done <<<"$keys"
    echo "      Revoke what you don't need: post-setup ssh-keys --remove <comment>"
  else ok "Only cluster nodes"; fi
}

# ---- update ------------------------------------------------------------------
UPDATE='
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
# without a subscription the enterprise repositories make apt fail
if ! pvesubscription get 2>/dev/null | grep -qiE "^status: *active"; then
  for f in /etc/apt/sources.list.d/pve-enterprise.sources /etc/apt/sources.list.d/ceph.sources; do
    if [ -f $f ] && grep -q enterprise.proxmox.com $f && ! grep -q "^Enabled: no" $f; then echo "Enabled: no" >>$f; fi
  done
  if ! grep -rqs pve-no-subscription /etc/apt/sources.list /etc/apt/sources.list.d/; then
    printf "Types: deb\nURIs: http://download.proxmox.com/debian/pve\nSuites: %s\nComponents: pve-no-subscription\nSigned-By: /usr/share/keyrings/proxmox-archive-keyring.gpg\n" "$codename" \
      >/etc/apt/sources.list.d/proxmox.sources
  fi
fi
apt-get update -q </dev/null
apt-get -y -q -o Dpkg::Options::=--force-confold full-upgrade </dev/null
echo "now: $(pveversion | cut -d/ -f2)"
newest=$(ls /boot/vmlinuz-* | sed "s#/boot/vmlinuz-##" | sort -V | tail -n1)
[ "$newest" = "$(uname -r)" ] || echo "REBOOT NEEDED (running $(uname -r), installed $newest)"
'

cmd_update() {
  section "Update all nodes"
  local ip
  for ip in $(node_ips); do info "$ip"; done
  if (( DRY )); then ok "Dry run: would run apt full-upgrade on each node, one at a time"; return 0; fi
  confirm "Update these nodes now?"
  for ip in $(node_ips); do
    section "$ip"
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "root@$ip" 'bash -s' <<<"$UPDATE" \
      || die "Update failed on $ip — remaining nodes were not touched"
    ok "$ip updated"
  done
  warn "Reboot nodes marked REBOOT NEEDED one at a time, waiting for each to come back."
}

# ---- backup ------------------------------------------------------------------
cmd_backup() {
  [[ -n "$NFS" || -n "$STORAGE" ]] || die "Give a target outside the cluster: --nfs SERVER:/export, or --storage ID"
  section "Nightly backup of all VMs and containers"
  if [[ -n "$NFS" ]]; then
    [[ "$NFS" == *:/* ]] || die "--nfs must look like 192.168.1.10:/volume/backup"
    STORAGE="${STORAGE:-backup-nfs}"
  fi
  local cfg; cfg="$(pvesh get "/storage/$STORAGE" --output-format json 2>/dev/null || true)"
  if [[ -z "$cfg" ]]; then
    [[ -n "$NFS" ]] || die "Storage '$STORAGE' does not exist"
    info "Add NFS storage '$STORAGE' → $NFS"
    (( DRY )) || pvesm add nfs "$STORAGE" --server "${NFS%%:*}" --export "${NFS#*:}" --content backup
  else
    grep -qE '"type" *: *"(nfs|cifs|pbs)"' <<<"$cfg" \
      || die "'$STORAGE' is not network storage (nfs/cifs/pbs): a backup on the same disks is lost with them"
    grep -q backup <<<"$cfg" || die "'$STORAGE' does not allow backups (Datacenter → Storage → Content)"
  fi
  if pvesh get "/cluster/backup/$JOB_ID" >/dev/null 2>&1; then ok "Job '$JOB_ID' already exists"; return 0; fi
  info "Create job '$JOB_ID': daily $SCHEDULE → $STORAGE, $KEEP"
  if (( DRY )); then ok "Dry run — nothing changed"; return 0; fi
  confirm "Create it?"
  pvesh create /cluster/backup --id "$JOB_ID" --schedule "$SCHEDULE" --storage "$STORAGE" \
    --all 1 --mode snapshot --compress zstd --prune-backups "$KEEP" --enabled 1
  ok "Backup job created. Test it once: Datacenter → Backup → Run now"
}

# ---- restore-vms -------------------------------------------------------------
cmd_restore_vms() {
  section "Recreate VMs from $FROM (empty disks) on $(hostname)"
  compgen -G "$FROM/*.conf" >/dev/null || die "No saved configs in $FROM"
  pvesm status --storage "$DISKS" >/dev/null 2>&1 || die "Storage '$DISKS' not found"
  local f id
  for f in "$FROM"/*.conf; do
    id="$(basename "$f" .conf)"
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    if vmid_used "$id"; then ok "VM $id already exists — skipped"; continue; fi

    local new="" line key val vol size iso
    local -a vols=()
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" == \[* ]] && break                    # snapshot sections
      key="${line%%:*}"; val="${line#*: }"
      case "$key" in
        lock|parent|onboot) continue ;;
      esac
      if [[ "$key" =~ ^(scsi|virtio|sata|ide|efidisk|tpmstate)[0-9]+$ ]]; then
        if [[ "$val" == *media=cdrom* ]]; then
          iso="${val%%,*}"
          if [[ "$iso" != none ]] && ! [[ -e "$(pvesm path "$iso" 2>/dev/null || echo /nonexistent)" ]]; then
            warn "VM $id: ISO $iso is not here — drive left empty"
            line="$key: none,media=cdrom"
          fi
        else
          vol="${val%%,*}"; vol="${vol#*:}"
          size="$(sed -n 's/.*size=\([0-9]*[KMGT]\).*/\1/p' <<<"$val")"
          [[ -n "$size" ]] || die "VM $id: no size for $key"
          vols+=("$vol $size")
          line="$key: $DISKS:$vol${val#"${val%%,*}"}"
        fi
      fi
      new+="$line"$'\n'
    done <"$f"
    new+="onboot: 0"$'\n'

    info "VM $id:"
    sed 's/^/      /' <<<"${new%$'\n'}"
    if (( DRY )); then continue; fi
    confirm "Create VM $id with empty disks?"
    local v
    for v in "${vols[@]}"; do pvesm alloc "$DISKS" "$id" "${v% *}" "${v#* }" >/dev/null; done
    printf '%s' "$new" >"/etc/pve/qemu-server/$id.conf"
    ok "VM $id created (not started). Attach an install ISO, then start it."
  done
  (( ! DRY )) || ok "Dry run — nothing changed"
}

# ---- ssh-keys ----------------------------------------------------------------
cmd_ssh_keys() {
  local file=/root/.ssh/authorized_keys
  section "Keys with root access (shared by the whole cluster)"
  awk 'NF>=2 && $1 !~ /^#/ {print "  " $1 "  " (NF>=3 ? $NF : "(no-comment)")}' "$file"
  [[ -n "$REMOVE" ]] || return 0
  ! grep -qxF "${REMOVE#root@}" <<<"$(ls /etc/pve/nodes)" || die "'$REMOVE' is a cluster node's key — the cluster needs it"
  local n; n="$(awk -v c="$REMOVE" 'NF>=3 && $NF==c' "$file" | wc -l)"
  (( n > 0 )) || die "No key with comment '$REMOVE'"
  if (( DRY )); then ok "Dry run: would remove $n key(s) '$REMOVE'"; return 0; fi
  confirm "Remove $n key(s) '$REMOVE'? Whoever uses it can no longer log in with it."
  cp -L "$file" "/root/authorized_keys.bak-$(date +%Y%m%d-%H%M%S)"
  local kept; kept="$(awk -v c="$REMOVE" '!(NF>=3 && $NF==c)' "$file")"
  printf '%s\n' "$kept" >"$file"           # keeps the symlink into /etc/pve
  ok "Removed"
}

# ---- main --------------------------------------------------------------------
main() {
  while (($#)); do
    case "$1" in
      status|update|backup|restore-vms|ssh-keys) CMD="$1"; shift ;;
      --dry-run)  DRY=1; shift ;;
      -y|--yes)   YES=1; shift ;;
      --nfs)      NFS="${2:?}"; shift 2 ;;
      --storage)  STORAGE="${2:?}"; shift 2 ;;
      --schedule) SCHEDULE="${2:?}"; shift 2 ;;
      --keep)     KEEP="${2:?}"; shift 2 ;;
      --from)     FROM="${2:?}"; shift 2 ;;
      --disks)    DISKS="${2:?}"; shift 2 ;;
      --remove)   REMOVE="${2:?}"; shift 2 ;;
      -h|--help)  usage; exit 0 ;;
      *) usage; die "Unknown argument: $1" ;;
    esac
  done
  [[ -n "$CMD" ]] || { usage; exit 2; }
  [[ "$(id -u)" == 0 ]] || die "Run as root on a cluster node"
  [[ -f /etc/pve/corosync.conf ]] || die "This node is not in a cluster"
  case "$CMD" in
    status)      cmd_status ;;
    update)      cmd_update ;;
    backup)      cmd_backup ;;
    restore-vms) cmd_restore_vms ;;
    ssh-keys)    cmd_ssh_keys ;;
  esac
}

main "$@"
