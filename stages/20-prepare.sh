#!/usr/bin/env bash
# Stage 20 — prepare every node: reachability, repos, updates, base packages,
# time sync, /etc/hosts, node-to-node SSH trust, kernel/sysctl tuning.

_prepare_script() {   # emits a script for node N (variables expanded locally)
  local n="$1" hosts="" m
  for m in $(all_nodes); do
    hosts+="$(node_ip "$m") $(node_fqdn "$m") $(node_name "$m")"$'\n'
  done
  local key=""
  if [[ "$PVE_REPO" == enterprise && -n "${PVE_SUBSCRIPTION_KEYS:-}" ]]; then
    key="$(echo "$PVE_SUBSCRIPTION_KEYS" | cut -d' ' -f"$n")"
  fi

  cat <<EOF
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# --- Repositories (deb822 format, PVE 9 / Debian 13) ---
if [[ "$PVE_REPO" == enterprise && -n "$key" ]]; then
  pvesubscription set "$key" && pvesubscription update -force || true
else
  for f in /etc/apt/sources.list.d/pve-enterprise.sources /etc/apt/sources.list.d/ceph.sources; do
    if [[ -f \$f ]] && ! grep -q '^Enabled: no' \$f; then echo 'Enabled: no' >> \$f; fi
  done
  cat > /etc/apt/sources.list.d/proxmox.sources <<'SRC'
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
SRC
fi

# --- Updates & base packages ---
apt-get update -q
apt-get -y -q -o Dpkg::Options::=--force-confold full-upgrade
apt-get -y -q install chrony jq curl ethtool ifupdown2 smartmontools nvme-cli \
  lm-sensors htop iotop sysstat ipmitool libguestfs-tools gdisk

# --- Time sync (Ceph needs < 0.05 s skew) ---
cat > /etc/chrony/sources.d/cluster.sources <<'NTP'
$(for s in $NTP_SERVERS; do echo "server $s iburst"; done)
NTP
systemctl restart chrony

# --- /etc/hosts: every node resolvable without DNS ---
sed -i '/# pve-ha-installer begin/,/# pve-ha-installer end/d' /etc/hosts
{ echo '# pve-ha-installer begin'; printf '%s' "$hosts"; echo '# pve-ha-installer end'; } >> /etc/hosts

# --- Kernel / sysctl tuning ---
cat > /etc/sysctl.d/90-pve-ha.conf <<'SYS'
vm.swappiness = 10
vm.dirty_ratio = 10
vm.dirty_background_ratio = 5
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.core.netdev_max_backlog = 250000
net.ipv4.tcp_mtu_probing = 1
fs.inotify.max_user_watches = 1048576
fs.inotify.max_user_instances = 1024
SYS
sysctl --system >/dev/null

# --- HA watchdog module ---
sed -i "s/^#\\?WATCHDOG_MODULE=.*/WATCHDOG_MODULE=$HA_WATCHDOG/" /etc/default/pve-ha-manager 2>/dev/null || true

# --- SSH key for node-to-node trust ---
[[ -f /root/.ssh/id_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
EOF
}

stage_prepare() {
  local n
  for n in $(all_nodes); do
    info "Checking $(node_name "$n") ($(node_ip "$n"))"
    wait_for_ssh "$n" 30
    local ver; ver="$(query_node "$n" 'pveversion' || true)"
    [[ -z "$ver" ]] || info "  $ver"
    _prepare_script "$n" | on_node_script "$n"
    ok "$(node_name "$n") prepared"
  done

  # Exchange root SSH keys so nodes trust each other (needed by pvecm add --use_ssh)
  info "Exchanging node SSH keys"
  local keys="" m
  for n in $(all_nodes); do
    keys+="$(query_node "$n" 'cat /root/.ssh/id_ed25519.pub' || true)"$'\n'
  done
  for n in $(all_nodes); do
    on_node "$n" "printf '%s' '$keys' | while read -r k; do [[ -z \"\$k\" ]] || grep -qxF \"\$k\" /root/.ssh/authorized_keys || echo \"\$k\" >> /root/.ssh/authorized_keys; done"
    for m in $(all_nodes); do
      on_node "$n" "ssh-keyscan -H $(node_ip "$m") $(node_name "$m") >> /root/.ssh/known_hosts 2>/dev/null"
    done
  done
}
