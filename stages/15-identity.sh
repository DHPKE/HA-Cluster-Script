#!/usr/bin/env bash
# Stage 15 — give each node its final hostname. Follows the Proxmox wiki
# "Renaming a PVE node" for an EMPTY, standalone node: /etc/hosts,
# /etc/hostname, mail name, RRD data, reboot; then clean up the old node
# directory in /etc/pve and regenerate the node certificate.
# Must run after "network" (node already at its target IP) and before "cluster".

stage_identity() {
  local n
  for n in $(all_nodes); do
    local new fq ip old
    new="$(node_name "$n")"; fq="$(node_fqdn "$n")"; ip="$(node_ip "$n")"
    old="$(query_node "$n" hostname || true)"
    [[ "$DRY_RUN" == 1 && -z "$old" ]] && old="pve"

    if [[ "$old" == "$new" && "$(query_node "$n" 'hostname -f' || true)" == "$fq" ]]; then
      ok "node $n is already $fq"; continue
    fi
    info "node $n: renaming '$old' → '$fq'"

    on_node_script "$n" <<EOF
set -euo pipefail
old="$old"; new="$new"; fq="$fq"; ip="$ip"
# Safety: renaming is only supported on empty, non-clustered nodes
[ "\$(qm list 2>/dev/null | tail -n +2 | wc -l)" -eq 0 ] || { echo "node has VMs" >&2; exit 1; }
[ "\$(pct list 2>/dev/null | tail -n +2 | wc -l)" -eq 0 ] || { echo "node has CTs" >&2; exit 1; }
[ ! -f /etc/pve/corosync.conf ] || { echo "node is clustered" >&2; exit 1; }

# 1+2. /etc/hosts and /etc/hostname
awk -v o="\$old" -v i="\$ip" '\$1!=i { for (k=2;k<=NF;k++) if (\$k==o || \$k ~ "^"o"\\\\.") next; print }' \
  /etc/hosts > /etc/hosts.new && mv /etc/hosts.new /etc/hosts
echo "\$ip \$fq \$new" >> /etc/hosts
echo "\$new" > /etc/hostname

# 3. mail name (postfix)
[ -f /etc/mailname ] && echo "\$fq" > /etc/mailname
[ -f /etc/postfix/main.cf ] && sed -i "s/^myhostname *=.*/myhostname = \$fq/" /etc/postfix/main.cf

# 4. RRD statistics
systemctl stop rrdcached 2>/dev/null || true
for t in pve2-node pve2-storage; do
  d=/var/lib/rrdcached/db/\$t
  if [ -d "\$d/\$old" ] && [ "\$old" != "\$new" ]; then
    mkdir -p "\$d/\$new"; cp -a "\$d/\$old/." "\$d/\$new/" && rm -rf "\$d/\$old"
  fi
done

# remember old name for post-reboot cleanup, then reboot
echo "\$old" > /root/.pve-ha-oldname
nohup sh -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 &
EOF
    [[ "$DRY_RUN" == 1 ]] || sleep 30
    wait_for_ssh "$n" 600

    # 5. after reboot: verify, drop old node dir, new certificate for new name
    on_node "$n" "
      [ \"\$(hostname)\" = '$new' ] || { echo 'hostname not applied' >&2; exit 1; }
      o=\$(cat /root/.pve-ha-oldname 2>/dev/null || true)
      if [ -n \"\$o\" ] && [ \"\$o\" != '$new' ] && [ -d /etc/pve/nodes/\$o ]; then rm -rf /etc/pve/nodes/\$o; fi
      rm -f /root/.pve-ha-oldname
      pvecm updatecerts --force >/dev/null
      systemctl restart pveproxy"
    ok "node $n is now $fq ($ip)"
  done
}
