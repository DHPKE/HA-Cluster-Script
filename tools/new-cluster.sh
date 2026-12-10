#!/usr/bin/env bash
# =============================================================================
#  new-cluster.sh — build a new Proxmox VE cluster WITHOUT Ceph and WITHOUT HA
#  from existing nodes, including nodes still in an old or broken cluster.
#
#  Run as root ON THE FIRST NODE. It reaches the others over SSH.
#
#    ./install.sh new-cluster --name NAME FIRST_IP OTHER_IP [OTHER_IP...]
#
#  Example:
#    ./install.sh new-cluster --name mycluster 192.168.1.101 192.168.1.102 192.168.1.103
#
#  Options:
#    --name NAME   cluster name (required)
#    --fresh       rebuild even if the first node already has a cluster NAME
#    --dry-run     only show what would happen
#    --no-update   don't update the nodes afterwards
#    -y, --yes     don't ask for confirmation
#
#  For each node it: backs up the configuration, detaches it from its old
#  cluster, removes unused Ceph configuration, then creates the cluster on the
#  first node, joins the others, and finally updates all nodes to the latest
#  packages. Safe to re-run: finished nodes are skipped.
#
#  It refuses to touch a node that has VMs/containers, Ceph OSDs, or storage
#  that depends on Ceph. VM entries left over from dead nodes ARE deleted
#  (they are listed first, and kept in the backup).
# =============================================================================
set -Eeuo pipefail
trap 'printf "\e[31m✘ Failed at line %s: %s\e[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

NAME="" FRESH=0 DRY=0 YES=0 UPDATE=1
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IPS=()

ok()      { printf '  \e[32m✔\e[0m %s\n' "$*"; }
warn()    { printf '  \e[33m!\e[0m %s\n' "$*"; }
info()    { printf '  • %s\n' "$*"; }
die()     { printf '\e[31m✘ %s\e[0m\n' "$*" >&2; exit 1; }
section() { printf '\n\e[1m━━ %s ━━\e[0m\n' "$*"; }
usage()   { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)

# on IP 'script' [args] — run a bash script on a node (locally for the first one)
on() {
  local ip="$1" script="$2"; shift 2
  if [[ "$ip" == "${IPS[0]}" ]]; then
    bash -s -- "$@" <<<"$script"
  else
    ssh -o BatchMode=yes "${SSH_OPTS[@]}" "root@$ip" "bash -s -- $(printf '%q ' "$@")" <<<"$script"
  fi
}

# ---- Scripts that run on the nodes ------------------------------------------

# facts: key=value lines describing a node
FACTS='
echo "host=$(hostname)"
echo "pve=$(pveversion | cut -d/ -f2)"
echo "guests=$(( $( (qm list 2>/dev/null || true) | tail -n +2 | wc -l) + $( (pct list 2>/dev/null || true) | tail -n +2 | wc -l) ))"
echo "osds=$(ls /var/lib/ceph/osd 2>/dev/null | wc -l)"
echo "cephstore=$(grep -cE "^(rbd|cephfs):" /etc/pve/storage.cfg 2>/dev/null || true)"
if [ -f /etc/pve/corosync.conf ]; then
  echo "cluster=$(awk "\$1==\"cluster_name:\"{print \$2}" /etc/pve/corosync.conf)"
  echo "members=$(awk "\$1==\"ring0_addr:\"{printf \"%s \", \$2}" /etc/pve/corosync.conf)"
  echo "key=$(sha256sum /etc/corosync/authkey 2>/dev/null | cut -d" " -f1)"
else
  echo "cluster="; echo "members="; echo "key="
fi
for f in /etc/pve/nodes/*/qemu-server/*.conf /etc/pve/nodes/*/lxc/*.conf; do
  [ -e "$f" ] || continue
  case "$f" in /etc/pve/nodes/$(hostname)/*) ;; *) echo "orphan=$f" ;; esac
done
'

BACKUP='
set -euo pipefail
ts=$(date +%Y%m%d-%H%M%S); d=$(mktemp -d)
cp -rL /etc/pve "$d/etc-pve" 2>/dev/null || true
cp -a /etc/hosts /etc/network/interfaces "$d/"
[ ! -d /etc/corosync ] || cp -a /etc/corosync "$d/etc-corosync"
[ ! -f /var/lib/pve-cluster/config.db ] || cp -a /var/lib/pve-cluster/config.db "$d/"
out=/root/pre-newcluster-$(hostname)-$ts.tar.gz
tar czf "$out" -C "$d" . && chmod 600 "$out" && rm -rf "$d"
echo "    backup: $out"
'

# detach: https://pve.proxmox.com/wiki/Cluster_Manager "Separate a Node Without Reinstalling"
DETACH='
set -euo pipefail
me=$(hostname)
[ "$( (qm list 2>/dev/null || true; pct list 2>/dev/null || true) | wc -l)" -eq 0 ] || { echo "node has guests" >&2; exit 1; }
systemctl stop pve-ha-lrm pve-ha-crm
systemctl stop pve-cluster corosync
pmxcfs -l >/dev/null 2>&1
sleep 3
rm -f /etc/pve/corosync.conf
rm -rf /etc/corosync/* /var/lib/corosync/*
rm -rf /etc/pve/ceph.conf /etc/pve/ceph /etc/pve/priv/ceph* /etc/ceph/ceph.conf
rm -f /etc/pve/ha/resources.cfg /etc/pve/ha/groups.cfg /etc/pve/ha/rules.cfg /etc/pve/ha/manager_status /etc/pve/replication.cfg
for d in /etc/pve/nodes/*; do [ "${d##*/}" = "$me" ] || rm -rf "$d"; done
killall pmxcfs
sleep 3
systemctl start pve-cluster
systemctl start pve-ha-crm pve-ha-lrm
systemctl restart pvedaemon pveproxy pvestatd
[ ! -f /etc/pve/corosync.conf ] || { echo "corosync.conf is still there" >&2; exit 1; }
'

# hosts: args are "ip name" pairs
HOSTS='
set -euo pipefail
sed -i "/# new-cluster begin/,/# new-cluster end/d" /etc/hosts
block="# new-cluster begin"
for pair in "$@"; do
  ip=${pair%% *}; name=${pair##* }
  grep -qE "^$ip[[:space:]].*\b$name\b" /etc/hosts || block="$block
$pair"
done
printf "%s\n# new-cluster end\n" "$block" >>/etc/hosts
'

PUBKEY='
[ -f /root/.ssh/id_rsa.pub ] || [ -f /root/.ssh/id_ed25519.pub ] || ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519
cat /root/.ssh/id_rsa.pub 2>/dev/null || cat /root/.ssh/id_ed25519.pub
'
ADDKEY='grep -qxF "$1" /root/.ssh/authorized_keys 2>/dev/null || echo "$1" >>/root/.ssh/authorized_keys'

# ---- Main --------------------------------------------------------------------
declare -A HOST PVE CLUSTER MEMBERS KEY ACTION

fact() { sed -n "s/^$2=//p" <<<"$1"; }

# update_nodes [-y] — apt full-upgrade on every node, one at a time
update_nodes() {
  (( UPDATE )) || return 0
  bash "$TOOLS_DIR/post-setup.sh" update "$@"
}

wait_quorate() {   # wait_quorate EXPECTED_NODES
  local i status
  for i in $(seq 1 30); do
    status="$(pvecm status 2>/dev/null || true)"
    if grep -q 'Quorate: *Yes' <<<"$status" && grep -qE "^Nodes: +$1\$" <<<"$status"; then return 0; fi
    sleep 4
  done
  die "Cluster did not reach $1 quorate node(s) — check 'pvecm status'"
}

main() {
  while (($#)); do
    case "$1" in
      --name)    NAME="${2:?}"; shift 2 ;;
      --fresh)   FRESH=1; shift ;;
      --dry-run) DRY=1; shift ;;
      --no-update) UPDATE=0; shift ;;
      -y|--yes)  YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      -*)        usage; die "Unknown option: $1" ;;
      *)         IPS+=("$1"); shift ;;
    esac
  done
  [[ -n "$NAME" && ${#IPS[@]} -ge 2 ]] || { usage; die "Need --name and at least two node IPs"; }
  [[ "$NAME" =~ ^[A-Za-z][A-Za-z0-9-]{0,14}$ ]] || die "Cluster name: letters, digits, '-', max 15 characters"
  local ip
  for ip in "${IPS[@]}"; do [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Not an IPv4 address: $ip"; done
  [[ "$(id -u)" == 0 ]] || die "Run as root on the first node"
  command -v pvecm >/dev/null || die "This is not a Proxmox VE machine"
  local first="${IPS[0]}" local_addrs
  local_addrs="$(ip -o -4 addr show)"
  grep -qF " $first/" <<<"$local_addrs" || die "The first IP ($first) must belong to this machine"

  # ---- SSH access (asks each root password once) ----------------------------
  section "SSH access"
  local mykey; mykey="$(on "$first" "$PUBKEY")"
  on "$first" "$ADDKEY" "$mykey"
  for ip in "${IPS[@]:1}"; do
    if ! ssh -o BatchMode=yes "${SSH_OPTS[@]}" "root@$ip" true 2>/dev/null; then
      info "$ip: enter its root password once"
      ssh-copy-id "${SSH_OPTS[@]}" "root@$ip" >/dev/null || die "Could not set up SSH to $ip"
    fi
    ok "$ip reachable"
  done

  # ---- Inspect ----------------------------------------------------------------
  section "Nodes"
  local f n problems=0 orphans="" names=" "
  for ip in "${IPS[@]}"; do
    f="$(on "$ip" "$FACTS")"
    HOST[$ip]="$(fact "$f" host)"; PVE[$ip]="$(fact "$f" pve)"
    CLUSTER[$ip]="$(fact "$f" cluster)"; MEMBERS[$ip]="$(fact "$f" members)"; KEY[$ip]="$(fact "$f" key)"
    echo "  $ip  ${HOST[$ip]}  PVE ${PVE[$ip]}  cluster: ${CLUSTER[$ip]:-none}"
    [[ "$names" != *" ${HOST[$ip]} "* ]] || die "Two nodes are called '${HOST[$ip]}' — hostnames must be unique"
    names+="${HOST[$ip]} "
    n="$(fact "$f" guests)";    [[ "$n" == 0 ]] || { warn "$ip has $n VM(s)/container(s)"; ACTION[$ip]=guests; }
    n="$(fact "$f" osds)";      [[ "$n" == 0 ]] || { warn "$ip has $n Ceph OSD(s)"; problems=$((problems + 1)); }
    n="$(fact "$f" cephstore)"; [[ "${n:-0}" == 0 ]] || { warn "$ip has storage that depends on Ceph"; problems=$((problems + 1)); }
    orphans+="$(fact "$f" orphan)"$'\n'
  done

  # ---- Plan -------------------------------------------------------------------
  # keep the first node's cluster only if it already has the requested name
  local keep=0
  [[ "$FRESH" == 0 && "${CLUSTER[$first]}" == "$NAME" ]] && keep=1
  local had_guests
  for ip in "${IPS[@]}"; do
    had_guests="${ACTION[$ip]:-}"
    if (( keep )) && [[ "$ip" == "$first" ]]; then ACTION[$ip]=keep
    elif (( keep )) && [[ "${KEY[$ip]}" == "${KEY[$first]}" && " ${MEMBERS[$first]} " == *" $ip "* ]]; then ACTION[$ip]=keep
    elif [[ -n "${CLUSTER[$ip]}" ]]; then ACTION[$ip]=detach
    elif [[ "$ip" == "$first" ]]; then ACTION[$ip]=create
    else ACTION[$ip]=join
    fi
    # a node with guests can only stay where it is, or found the new cluster
    if [[ "$had_guests" == guests && "${ACTION[$ip]}" != keep ]] && ! [[ "$ip" == "$first" && "${ACTION[$ip]}" == create ]]; then
      warn "$ip would have to be reset or joined, which is not possible with guests on it"
      problems=$((problems + 1))
    fi
  done
  (( problems == 0 )) || die "$problems blocker(s) above — nothing was changed"

  section "Plan: cluster '$NAME' — Ceph: skipped, HA: not configured"
  local todo=0
  for ip in "${IPS[@]}"; do
    case "${ACTION[$ip]}" in
      keep)   echo "  ${HOST[$ip]}: already a member, no change" ;;
      detach) echo "  ${HOST[$ip]}: LEAVE cluster '${CLUSTER[$ip]}', then $([[ $ip == "$first" ]] && echo 'create the new one' || echo 'join')"; todo=1 ;;
      create) echo "  ${HOST[$ip]}: create the cluster"; todo=1 ;;
      join)   echo "  ${HOST[$ip]}: join"; todo=1 ;;
    esac
  done
  orphans="$(grep . <<<"$orphans" | sort -u || true)"
  local resets=0
  for ip in "${IPS[@]}"; do [[ "${ACTION[$ip]}" != detach ]] || resets=1; done
  if (( resets )) && [[ -n "$orphans" ]]; then
    warn "These VM/container entries of other nodes will be deleted from reset nodes:"
    sed 's/^/      /' <<<"$orphans"
  fi
  (( ! UPDATE )) || echo "  afterwards: update all nodes, one at a time"
  if (( ! todo )); then
    ok "Cluster is already set up"
    if (( DRY )); then return 0; fi
    if (( YES )); then update_nodes -y; else update_nodes; fi
    return 0
  fi
  if (( DRY )); then ok "Dry run — nothing changed"; return 0; fi
  if (( ! YES )); then
    local reply
    read -r -p "Type the cluster name ($NAME) to continue: " reply
    [[ "$reply" == "$NAME" ]] || die "Aborted, nothing changed"
  fi

  # ---- Execute ------------------------------------------------------------------
  section "Backup"
  for ip in "${IPS[@]}"; do
    [[ "${ACTION[$ip]}" == keep ]] || { info "${HOST[$ip]}"; on "$ip" "$BACKUP"; }
  done

  section "Leave old clusters"
  # the first node goes last, so its SSH trust to the others stays intact
  for ip in "${IPS[@]:1}" "$first"; do
    [[ "${ACTION[$ip]}" == detach ]] || continue
    info "${HOST[$ip]}"
    on "$ip" "$DETACH"
    ok "${HOST[$ip]} is standalone"
    if [[ "$ip" == "$first" ]]; then ACTION[$ip]=create; else ACTION[$ip]=join; fi
  done

  section "Name resolution"
  local pairs=()
  for ip in "${IPS[@]}"; do pairs+=("$ip ${HOST[$ip]}"); done
  for ip in "${IPS[@]}"; do on "$ip" "$HOSTS" "${pairs[@]}"; ok "${HOST[$ip]}: /etc/hosts"; done

  section "Cluster"
  if [[ "${ACTION[$first]}" == create ]]; then
    pvecm create "$NAME" --link0 "address=$first"
    wait_quorate 1
    ok "Cluster '$NAME' created on ${HOST[$first]}"
  fi
  local count; count="$(grep -c 'ring0_addr:' /etc/pve/corosync.conf)"
  for ip in "${IPS[@]:1}"; do
    [[ "${ACTION[$ip]}" == join ]] || continue
    info "Joining ${HOST[$ip]}"
    # joining over SSH needs the new node to be able to log in here
    on "$first" "$ADDKEY" "$(on "$ip" "$PUBKEY")"
    on "$ip" 'ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "root@$1" true' "$first"
    on "$ip" 'pvecm add "$1" --use_ssh 1 --link0 "address=$2"' "$first" "$ip"
    count=$((count + 1))
    wait_quorate "$count"
    ok "${HOST[$ip]} joined"
  done

  section "Result"
  pvecm updatecerts >/dev/null 2>&1 || warn "pvecm updatecerts failed"
  pvecm status
  ok "Cluster '$NAME' is ready: https://$first:8006"
  ok "Ceph skipped, no HA resources: VMs live on each node's local storage and do not fail over"
  # already confirmed with the plan above
  update_nodes -y
  warn "Next: ./install.sh post-setup status   (backups, VMs, SSH access)"
}

main "$@"
