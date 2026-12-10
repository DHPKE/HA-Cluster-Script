#!/usr/bin/env bash
# =============================================================================
#  replace-node.sh — replace a dead Proxmox VE cluster node with a fresh one.
#
#  Run as root ON THE NEW MACHINE. It talks to a surviving node over SSH.
#
#    ./replace-node.sh check      --peer IP --old-ip IP   # read-only report
#    ./replace-node.sh prepare    --peer IP --old-ip IP   # changes THIS machine only
#    ./replace-node.sh remove-old --peer IP --old-ip IP   # removes dead node from cluster
#    ./replace-node.sh join       --peer IP --old-ip IP   # joins this machine
#    ./replace-node.sh ceph       --peer IP --old-ip IP [--osd-disk /dev/X]
#
#  Options:
#    --peer IP        a surviving cluster node
#    --old-ip IP      management IP of the dead node
#    --old-name NAME  dead node's name (if it can't be worked out from the IP)
#    --osd-disk DEV   empty disk to turn into a Ceph OSD (step "ceph")
#    --skip-ceph      leave Ceph completely alone (use it with every step)
#
#  The old machine must be powered off and must never come back on this network
#  with its old installation.
# =============================================================================
set -Eeuo pipefail
# never exit silently
trap 'printf "\e[31m✘ Failed at line %s: %s\e[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

STATE=/root/replace-node.state
PEER="" OLD_IP="" OLD_NAME="" OSD_DISK="" CMD="" SKIP_CEPH=0
FAILS=0

ok()      { printf '  \e[32m✔\e[0m %s\n' "$*"; }
warn()    { printf '  \e[33m!\e[0m %s\n' "$*"; }
bad()     { printf '  \e[31m✘\e[0m %s\n' "$*"; FAILS=$((FAILS + 1)); }
die()     { printf '\e[31m✘ %s\e[0m\n' "$*" >&2; exit 1; }
section() { printf '\n\e[1m━━ %s ━━\e[0m\n' "$*"; }

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

# confirm_word WORD PROMPT — the user must type WORD exactly
confirm_word() {
  local reply
  read -r -p "$2 Type '$1' to continue: " reply
  [[ "$reply" == "$1" ]] || die "Aborted, nothing changed by this step."
}

# ---- SSH to the surviving node (password asked once, connection reused) -----
SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new
          -o ControlMaster=auto -o ControlPath=/tmp/replace-node-%C -o ControlPersist=10m)
peer()       { ssh -n "${SSH_OPTS[@]}" "root@$PEER" "$@"; }
peer_stdin() { ssh "${SSH_OPTS[@]}" "root@$PEER" "$@"; }      # for scripts piped in
# capture first, then match: "ssh | grep -q" can fail under pipefail
quorate()          { local o; o="$(peer pvecm status)" || die "pvecm status failed on $PEER"; grep -q 'Quorate: *Yes' <<<"$o"; }
ceph_unavailable() { local o; o="$(peer ceph health detail)" || die "Cannot query Ceph on $PEER"; grep -q PG_AVAILABILITY <<<"$o"; }

# ---- corosync.conf parsing ---------------------------------------------------
# nodes_from_conf < corosync.conf  ->  "name ring0 ring1 ..." per node
nodes_from_conf() {
  awk '
    $1=="node" && $2=="{" { inn=1; name=""; delete r; next }
    inn && $1=="name:"    { name=$2 }
    inn && $1 ~ /^ring[0-9]+_addr:$/ { k=$1; sub(/^ring/,"",k); sub(/_addr:$/,"",k); r[k+0]=$2 }
    inn && $1=="}" { line=name; for (i=0;i<8;i++) if (i in r) line=line " " i "=" r[i]; print line; inn=0 }
  '
}

local_ips()  { ip -o -4 addr show | awk '{split($4,a,"/"); print a[1]}'; }
has_ip()     { local_ips | grep -qxF "$1"; }
major_minor(){ cut -d. -f1,2 <<<"$1"; }

# ---- Gather facts about the cluster -----------------------------------------
NODES="" ONLINE="" CLUSTER_NAME="" PEER_PVE="" CEPH="no" CEPH_RELEASE="" REPO=""
OLD_LINKS="" OLD_IN_CLUSTER="no" OLD_HAD_MON="no" OLD_HAD_MDS="no"

load_state() {
  [[ -f "$STATE" ]] || return 0
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      OLD_NAME)    [[ -n "$OLD_NAME" ]] || OLD_NAME="$v" ;;
      OLD_LINKS)   OLD_LINKS="$v" ;;
      OLD_HAD_MON) OLD_HAD_MON="$v" ;;
      OLD_HAD_MDS) OLD_HAD_MDS="$v" ;;
    esac
  done <"$STATE"
}
save_state() {
  printf 'OLD_NAME=%s\nOLD_LINKS=%s\nOLD_HAD_MON=%s\nOLD_HAD_MDS=%s\n' \
    "$OLD_NAME" "$OLD_LINKS" "$OLD_HAD_MON" "$OLD_HAD_MDS" >"$STATE"
}

gather() {
  [[ -n "$PEER" && -n "$OLD_IP" ]] || { usage; die "--peer and --old-ip are required"; }
  echo "Connecting to $PEER (you may be asked for its root password)…"
  peer true || die "Cannot SSH to root@$PEER"

  local conf
  conf="$(peer cat /etc/pve/corosync.conf)" || die "$PEER is not part of a cluster"
  NODES="$(nodes_from_conf <<<"$conf")"
  CLUSTER_NAME="$(awk '$1=="cluster_name:"{print $2}' <<<"$conf")"
  ONLINE="$(peer pvecm nodes | awk '$1 ~ /^[0-9]+$/ && $NF!="Qdevice" {print ($NF=="(local)" ? $(NF-1) : $NF)}')"
  PEER_PVE="$(peer pveversion | cut -d/ -f2)"
  if (( ! SKIP_CEPH )) && peer 'test -f /etc/pve/ceph.conf'; then
    CEPH=yes
    CEPH_RELEASE="$(peer ceph --version | awk '{print $(NF-1)}')"
    peer 'timeout 20 ceph mon dump >/dev/null 2>&1' \
      || die "Ceph is configured but does not respond on $PEER. If you don't use Ceph, add --skip-ceph"
  fi
  if peer "grep -rhs no-subscription /etc/apt/sources.list /etc/apt/sources.list.d/ | grep -qv '^#'"; then
    REPO=no-subscription
  else
    REPO=enterprise
  fi

  load_state

  # Which node was at OLD_IP? 1) --old-name/saved 2) corosync address
  # 3) pmxcfs member list 4) /etc/hosts on the peer
  if [[ -z "$OLD_NAME" ]]; then
    OLD_NAME="$(awk -v ip="$OLD_IP" '{for(i=2;i<=NF;i++){split($i,a,"="); if(a[2]==ip){print $1; exit}}}' <<<"$NODES")"
  fi
  if [[ -z "$OLD_NAME" ]]; then
    OLD_NAME="$(peer cat /etc/pve/.members | tr '}' '\n' | grep -F "\"ip\": \"$OLD_IP\"" \
                | sed -n 's/.*"\([^"]*\)": *{ *"id".*/\1/p' | head -n1 || true)"
  fi
  if [[ -z "$OLD_NAME" ]]; then
    local h
    for h in $(peer cat /etc/hosts | awk -v ip="$OLD_IP" '$1==ip{$1=""; print}'); do
      if grep -q "^$h " <<<"$NODES"; then OLD_NAME="$h"; break; fi
    done
  fi
  [[ -n "$OLD_NAME" ]] || die "Can't tell which node had $OLD_IP. Nodes: $(awk '{printf "%s ", $1}' <<<"$NODES")— pass --old-name"
  [[ "$OLD_NAME" =~ ^[A-Za-z0-9-]+$ ]] || die "Unexpected node name: $OLD_NAME"

  local line
  line="$(awk -v n="$OLD_NAME" '$1==n' <<<"$NODES")"
  if [[ -n "$line" ]]; then
    OLD_IN_CLUSTER=yes
    OLD_LINKS="${line#* }"
    if [[ "$CEPH" == yes ]]; then
      local dump; dump="$(peer "ceph mon dump 2>/dev/null")"
      if grep -q "mon\.$OLD_NAME\$" <<<"$dump"; then OLD_HAD_MON=yes; fi
      peer "grep -q '^\[mds\.$OLD_NAME\]' /etc/pve/ceph.conf || test -n \"\$(ceph mds metadata $OLD_NAME 2>/dev/null)\" || ceph auth get mds.$OLD_NAME >/dev/null 2>&1" && OLD_HAD_MDS=yes
    fi
  fi
  save_state
}

is_online() { grep -qxF "$1" <<<"$ONLINE"; }
old_guests() { peer "ls /etc/pve/nodes/$OLD_NAME/qemu-server/*.conf /etc/pve/nodes/$OLD_NAME/lxc/*.conf 2>/dev/null" || true; }

# ---- check -------------------------------------------------------------------
check_cluster() {
  section "Cluster '$CLUSTER_NAME' (seen from $PEER)"
  local n rest
  while read -r n rest; do
    if is_online "$n"; then ok "$n online   $rest"; else warn "$n OFFLINE  $rest"; fi
  done <<<"$NODES"

  if quorate; then ok "Cluster is quorate"
  else bad "Cluster is NOT quorate — fix that before replacing anything"; fi

  if [[ "$OLD_IN_CLUSTER" == no ]]; then ok "Old node '$OLD_NAME' is already removed from the cluster"
  elif is_online "$OLD_NAME"; then bad "Node '$OLD_NAME' is still ONLINE — power it off first"
  else warn "Old node '$OLD_NAME' is still listed (step: remove-old)"; fi

  local g; g="$(old_guests)"
  if [[ -n "$g" ]]; then
    bad "Guest configs are still assigned to '$OLD_NAME':"
    local f
    for f in $g; do
      echo "        $f"
      peer "grep -E '^(scsi|virtio|sata|ide|efidisk|mp)[0-9]+:|^rootfs:|^(name|hostname):' $f | grep -v media=cdrom" | sed 's/^/            /' || true
    done
    echo "      Disks on 'local' or 'local-lvm' exist only on the old machine's drive: recover them"
    echo "      from that drive or a backup BEFORE removing the node."
    echo "      If a guest's disks are on shared storage (Ceph/NFS), move its config to a live node, e.g."
    echo "        ssh root@$PEER mv /etc/pve/nodes/$OLD_NAME/qemu-server/<id>.conf /etc/pve/qemu-server/"
    echo "      (containers: .../lxc/<id>.conf /etc/pve/lxc/)."
  else
    ok "No guests left on '$OLD_NAME'"
  fi

  local repl
  repl="$(peer "grep -E '^[[:space:]]*target[[:space:]]+$OLD_NAME\$' -B3 /etc/pve/replication.cfg 2>/dev/null" || true)"
  [[ -z "$repl" ]] || warn "Replication jobs target '$OLD_NAME' — they resume after the join if the same ZFS pool exists"

  local pools
  pools="$(peer "awk '\$1==\"zfspool:\"{s=1;next} /^[a-z]+:/{s=0} s && \$1==\"pool\"{print \$2}' /etc/pve/storage.cfg" || true)"
  local p
  for p in $pools; do
    if zfs list -H "$p" >/dev/null 2>&1; then ok "ZFS dataset '$p' exists here"
    else warn "Cluster storage uses ZFS '$p', which does not exist on this machine — create it before migrating guests here"; fi
  done

  if [[ "$CEPH" == yes ]]; then
    section "Ceph ($CEPH_RELEASE)"
    peer ceph -s | sed 's/^/  /'
    echo
    peer ceph osd tree | sed 's/^/  /'
    if ceph_unavailable; then
      bad "Some data is currently unavailable (PG_AVAILABILITY) — do not remove anything yet"
    else
      ok "All Ceph data is available"
    fi
  fi
}

check_local() {
  section "This machine (the replacement)"
  local ver; ver="$(pveversion | cut -d/ -f2)"
  if [[ "${ver%%.*}" != "${PEER_PVE%%.*}" ]]; then bad "PVE $ver here, cluster runs $PEER_PVE — install the same major version"
  elif [[ "$(major_minor "$ver")" != "$(major_minor "$PEER_PVE")" ]]; then warn "PVE $ver here, cluster runs $PEER_PVE — update both to the same release"
  else ok "PVE $ver matches the cluster ($PEER_PVE)"; fi

  if [[ -f /etc/pve/corosync.conf ]]; then
    bad "This machine is already in a cluster"
  else
    ok "Not in a cluster yet"
    local guests; guests=$(( $(qm list 2>/dev/null | tail -n +2 | wc -l) + $(pct list 2>/dev/null | tail -n +2 | wc -l) ))
    if (( guests == 0 )); then ok "No VMs/containers"; else bad "$guests VM(s)/container(s) here — joining requires an empty node"; fi
  fi

  if [[ "$(hostname)" == "$OLD_NAME" ]]; then ok "Hostname is '$OLD_NAME'"
  else warn "Hostname is '$(hostname)', will be renamed to '$OLD_NAME' (step: prepare)"; fi

  local l addr
  for l in $OLD_LINKS; do
    addr="${l#*=}"
    if has_ip "$addr"; then ok "Cluster link${l%%=*} address $addr is configured"
    else bad "Cluster link${l%%=*} address $addr is missing — add it in the GUI under System → Network"; fi
  done
  has_ip "$OLD_IP" || warn "This machine does not use the old IP $OLD_IP"
  if ! has_ip "$OLD_IP" && ping -c1 -W2 "$OLD_IP" >/dev/null 2>&1; then
    bad "Something still answers at $OLD_IP — is the old node really off?"
  fi

  # Same bridges as the peer, otherwise migrated guests lose their network
  local br
  for br in $(peer "ip -o link show type bridge" | awk -F': ' '{print $2}' | grep '^vmbr' || true); do
    if ip link show "$br" >/dev/null 2>&1; then ok "Bridge $br exists"
    else bad "Bridge $br exists on $PEER but not here"; fi
  done

  # Ceph networks: need an address in each, with the same MTU
  if [[ "$CEPH" == yes ]]; then
    local net
    for net in $(peer "awk -F= '/^[[:space:]]*(public|cluster)_network/{print \$2}' /etc/pve/ceph.conf" | tr ',' ' ' | tr ' ' '\n' | grep / | sort -u); do
      if [[ -n "$(ip -o -4 addr show to "$net")" ]]; then
        local ifc mine theirs
        ifc="$(ip -o -4 addr show to "$net" | awk '{print $2; exit}')"
        mine="$(cat "/sys/class/net/$ifc/mtu")"
        theirs="$(peer "i=\$(ip -o -4 addr show to $net | awk '{print \$2; exit}'); cat /sys/class/net/\$i/mtu")"
        if [[ "$mine" == "$theirs" ]]; then ok "Ceph network $net on $ifc (MTU $mine)"
        else bad "Ceph network $net: MTU $mine here, $theirs on $PEER"; fi
      else
        bad "No address in Ceph network $net — configure it under System → Network"
      fi
    done
  fi

  if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == yes ]]; then ok "Clock is synchronised"
  else warn "Clock is not synchronised (prepare installs chrony)"; fi
}

cmd_check() {
  gather
  check_cluster
  check_local
  section "Result"
  if (( FAILS )); then
    warn "$FAILS problem(s) marked ✘ above. 'prepare' is safe to run; fix the rest before 'join'."
  else
    ok "Ready. Next: prepare → remove-old → join$([[ $CEPH == yes ]] && echo ' → ceph')"
  fi
}

# ---- prepare (this machine only) --------------------------------------------
setup_repos() {
  local codename; codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
  if [[ "$REPO" != no-subscription ]]; then
    warn "Cluster uses the enterprise repository — add your subscription key on this node (pvesubscription set <key>)"
    return
  fi
  local f
  for f in /etc/apt/sources.list.d/pve-enterprise.sources /etc/apt/sources.list.d/ceph.sources; do
    if [[ -f $f ]] && grep -q enterprise "$f" && ! grep -q '^Enabled: no' "$f"; then echo 'Enabled: no' >>"$f"; fi
  done
  for f in /etc/apt/sources.list.d/pve-enterprise.list /etc/apt/sources.list.d/ceph.list; do
    [[ ! -f $f ]] || sed -i '/enterprise\.proxmox\.com/ s/^deb/# deb/' "$f"
  done
  if ! grep -rqs 'pve-no-subscription' /etc/apt/sources.list /etc/apt/sources.list.d/; then
    echo "deb http://download.proxmox.com/debian/pve $codename pve-no-subscription" \
      >/etc/apt/sources.list.d/pve-no-subscription.list
  fi
  ok "Repository: no-subscription ($codename)"
}

cmd_prepare() {
  gather
  [[ ! -f /etc/pve/corosync.conf ]] || die "This machine is already clustered"
  section "Prepare this machine to become '$OLD_NAME'"
  confirm_word yes "Sets repositories, installs updates, hostname, /etc/hosts and time sync on THIS machine."

  setup_repos
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get -y -o Dpkg::Options::=--force-confold dist-upgrade
  apt-get -y install chrony
  systemctl enable --now chrony
  ok "Packages up to date, chrony running"

  if [[ "$CEPH" == yes ]]; then
    # not "yes | ...": under pipefail the SIGPIPE from yes reads as a failure
    pveceph install --repository "$REPO" --version "$CEPH_RELEASE" < <(yes) || die "Ceph installation failed"
    ok "Ceph $CEPH_RELEASE installed"
  fi

  # /etc/hosts: this node's name -> its management IP, plus the live nodes
  local myip
  if has_ip "$OLD_IP"; then myip="$OLD_IP"; else myip="$(ip -o -4 route get "$PEER" | sed -n 's/.* src \([0-9.]*\).*/\1/p')"; fi
  [[ -n "$myip" ]] || die "Can't determine this machine's IP"
  local old_host; old_host="$(hostname)"
  local domain; domain="$(hostname -d 2>/dev/null || true)"; domain="${domain:-localdomain}"
  cp /etc/hosts "/etc/hosts.bak-$(date +%s)"
  awk -v ip="$myip" -v a="$old_host" -v b="$OLD_NAME" '
    $1==ip {next}
    { for (i=2;i<=NF;i++) { split($i,p,"."); if (p[1]==a || p[1]==b) next } print }' /etc/hosts >/etc/hosts.new
  echo "$myip $OLD_NAME.$domain $OLD_NAME" >>/etc/hosts.new
  local n rest
  while read -r n rest; do
    [[ "$n" == "$OLD_NAME" ]] && continue
    grep -qw "$n" /etc/hosts.new && continue
    local nip; nip="$(peer "getent ahostsv4 $n | awk '{print \$1; exit}'" || true)"
    [[ -z "$nip" ]] || echo "$nip $n" >>/etc/hosts.new
  done <<<"$NODES"
  mv /etc/hosts.new /etc/hosts
  ok "/etc/hosts updated"

  if [[ "$old_host" != "$OLD_NAME" ]]; then
    echo "$OLD_NAME" >/etc/hostname
    [[ ! -f /etc/mailname ]] || echo "$OLD_NAME.$domain" >/etc/mailname
    ok "Hostname set to $OLD_NAME"
    warn "REBOOT NOW, then run 'check' again."
  else
    ok "Done. Run 'check' again (reboot first if a new kernel was installed)."
  fi
}

# ---- remove-old (changes the cluster) ---------------------------------------
cmd_remove_old() {
  gather
  [[ "$OLD_IN_CLUSTER" == yes ]] || { ok "'$OLD_NAME' is already removed"; return 0; }
  quorate || die "Cluster is not quorate"
  ! is_online "$OLD_NAME" || die "'$OLD_NAME' is online. Power it off first."
  [[ "$(peer hostname)" != "$OLD_NAME" ]] || die "--peer points at the node being removed"
  [[ -z "$(old_guests)" ]] || die "Guest configs still exist under '$OLD_NAME' — run 'check' for instructions"
  if [[ "$CEPH" == yes ]]; then
    if ceph_unavailable; then die "Ceph has unavailable data — not safe to remove OSDs"; fi
  fi

  section "Remove dead node '$OLD_NAME' from cluster '$CLUSTER_NAME'"
  echo "  This deletes its cluster membership$([[ $CEPH == yes ]] && echo ', Ceph OSDs and monitor')."
  echo "  The old machine must NEVER be powered on in this network again without reinstalling."
  confirm_word "$OLD_NAME" "This cannot be undone."

  peer_stdin bash -s -- "$OLD_NAME" "$CEPH" <<'EOF'
set -euo pipefail
old="$1"; ceph="$2"
bk=/root/before-removing-$old-$(date +%Y%m%d-%H%M%S)
mkdir -p "$bk"
cp -rL /etc/pve/. "$bk/" 2>/dev/null || true
echo "  backup of /etc/pve: $(hostname):$bk"

if [ "$ceph" = yes ]; then
  for id in $(ceph osd ls-tree "$old" 2>/dev/null || true); do
    if ceph osd tree | awk -v n="osd.$id" '{for(i=1;i<=NF;i++) if($i==n && $(i+1)=="up") f=1} END{exit !f}'; then
      echo "osd.$id is still up — refusing" >&2; exit 1
    fi
    ceph osd out "$id"
    ceph osd purge "$id" --yes-i-really-mean-it
  done
  ceph osd crush remove "$old" 2>/dev/null || true

  monip=$(ceph mon dump 2>/dev/null | grep "mon\.$old\$" | grep -o 'v[12]:[0-9.]*' | head -n1 | cut -d: -f2 || true)
  if [ -n "$monip" ]; then ceph mon remove "$old"; fi
  conf=/etc/pve/ceph.conf
  awk -v m="[mon.$old]" -v d="[mds.$old]" -v g="[mgr.$old]" -v ip="$monip" '
    /^\[/ { skip = ($0==m || $0==d || $0==g) }
    skip { next }
    ip!="" && /^[ \t]*mon_host[ \t]*=/ {
      split($0,kv,"="); n=split(kv[2],h,/[ ,]+/); out=""
      for (i=1;i<=n;i++) if (h[i]!="" && h[i]!=ip) out=out " " h[i]
      print "\tmon_host =" out; next }
    { print }' "$conf" > /tmp/ceph.conf.new
  cat /tmp/ceph.conf.new > "$conf"; rm -f /tmp/ceph.conf.new
  for who in mgr mds; do ceph auth del "$who.$old" 2>/dev/null || true; done
fi

pvecm delnode "$old" || true
if grep -qE "^[[:space:]]*name:[[:space:]]*$old\$" /etc/pve/corosync.conf; then
  echo "pvecm delnode did not remove $old" >&2; exit 1
fi
rm -rf "/etc/pve/nodes/$old"
EOF

  # stale SSH host keys would break migration to the replacement
  peer "for f in /etc/pve/priv/known_hosts /etc/pve/priv/authorized_keys; do
          [ -f \$f ] || continue
          awk -v n='$OLD_NAME' -v ip='$OLD_IP' '{ split(\$1,h,\",\"); drop=0; for(i in h) if(h[i]==n || h[i]==ip) drop=1; if(\$NF==\"root@\" n) drop=1; if(!drop) print }' \$f > /tmp/rn.tmp && cat /tmp/rn.tmp > \$f
        done; rm -f /tmp/rn.tmp"
  ok "'$OLD_NAME' removed. Next: join"
}

# ---- join -------------------------------------------------------------------
cmd_join() {
  gather
  [[ "$OLD_IN_CLUSTER" == no ]] || die "'$OLD_NAME' is still in the cluster — run remove-old first"
  check_local
  (( FAILS == 0 )) || die "Fix the ✘ items first"
  [[ "$(hostname)" == "$OLD_NAME" ]] || die "Hostname is '$(hostname)', expected '$OLD_NAME' — run prepare and reboot"

  local args=() l
  for l in $OLD_LINKS; do args+=("--link${l%%=*}" "${l#*=}"); done
  [[ ${#args[@]} -gt 0 ]] || die "No saved cluster link addresses ($STATE missing). Join manually: pvecm add $PEER --link0 <ip>"

  section "Join cluster '$CLUSTER_NAME'"
  echo "  pvecm add $PEER ${args[*]}"
  confirm_word yes "Joining replaces this machine's /etc/pve."
  pvecm add "$PEER" "${args[@]}"
  sleep 10
  pvecm updatecerts
  pvecm status
  ok "Joined.$([[ $CEPH == yes ]] && echo ' Next: ceph')"
}

# ---- ceph -------------------------------------------------------------------
empty_disks() {
  local d
  for d in $(lsblk -dnro NAME,TYPE | awk '$2=="disk" && $1 !~ /^(zd|rbd)/{print $1}'); do
    if [[ "$(lsblk -nro NAME "/dev/$d" | wc -l)" == 1 && -z "$(lsblk -nro FSTYPE "/dev/$d" | tr -d ' \n')" ]]; then
      echo "/dev/$d"
    fi
  done
}

cmd_ceph() {
  gather
  [[ "$CEPH" == yes ]] || die "This cluster does not use Ceph"
  [[ -f /etc/pve/corosync.conf ]] || die "Join the cluster first"
  section "Ceph services on $(hostname)"
  command -v ceph-volume >/dev/null || die "Ceph is not installed — run: pveceph install --version $CEPH_RELEASE"

  if [[ "$OLD_HAD_MON" == yes ]]; then
    if [[ -d "/var/lib/ceph/mon/ceph-$(hostname)" ]]; then ok "Monitor exists"; else pveceph mon create; ok "Monitor created"; fi
    if [[ -d "/var/lib/ceph/mgr/ceph-$(hostname)" ]]; then ok "Manager exists"; else pveceph mgr create; ok "Manager created"; fi
  fi
  if [[ "$OLD_HAD_MDS" == yes ]]; then
    if [[ -d "/var/lib/ceph/mds/ceph-$(hostname)" ]]; then ok "MDS exists"; else pveceph mds create; ok "MDS created"; fi
  fi

  if [[ -z "$OSD_DISK" ]]; then
    warn "No --osd-disk given. Empty disks on this machine:"
    local d; for d in $(empty_disks); do lsblk -dno NAME,SIZE,MODEL "$d" | sed 's/^/      /'; done
    echo "      Re-run: $0 ceph --peer $PEER --old-ip $OLD_IP --osd-disk /dev/<name>"
    return 0
  fi
  local real; real="$(readlink -f "$OSD_DISK")"
  local empty; empty="$(empty_disks)"
  grep -qxF "$real" <<<"$empty" || die "$OSD_DISK is not an empty disk — refusing to touch it"
  lsblk -o NAME,SIZE,MODEL,SERIAL "$real"
  confirm_word "$real" "This disk becomes a Ceph OSD."
  pveceph osd create "$real"
  ok "OSD created. Ceph now rebalances; watch with: ceph -s"
}

# ---- main -------------------------------------------------------------------
main() {
  while (($#)); do
    case "$1" in
      check|prepare|remove-old|join|ceph) CMD="$1"; shift ;;
      --peer)     PEER="${2:?}"; shift 2 ;;
      --old-ip)   OLD_IP="${2:?}"; shift 2 ;;
      --old-name) OLD_NAME="${2:?}"; shift 2 ;;
      --osd-disk) OSD_DISK="${2:?}"; shift 2 ;;
      --skip-ceph) SKIP_CEPH=1; shift ;;
      -h|--help)  usage; exit 0 ;;
      *) usage; die "Unknown argument: $1" ;;
    esac
  done
  [[ -n "$CMD" ]] || { usage; exit 2; }
  [[ "$(id -u)" == 0 ]] || die "Run as root on the new Proxmox machine"
  command -v pveversion >/dev/null || die "This is not a Proxmox VE machine"
  case "$CMD" in
    check)      cmd_check ;;
    prepare)    cmd_prepare ;;
    remove-old) cmd_remove_old ;;
    join)       cmd_join ;;
    ceph)       cmd_ceph ;;
  esac
}

main "$@"
