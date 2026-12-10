#!/usr/bin/env bash
# Stage 70 — Software Defined Networking: VLAN zone + VNets for guests,
# optional VXLAN overlay and WireGuard fabric (tunnelled connections).

_sdn_exists() { query_node 1 "pvesh get /cluster/sdn/$1 --output-format json" 2>/dev/null | grep -q "\"$2\""; }

stage_sdn() {
  [[ "$SDN_ENABLE" == yes ]] || { info "SDN disabled in config"; return 0; }

  # --- VLAN zone on the VLAN-aware guest bridge ---
  _sdn_exists zones vlanz || on_node 1 "pvesh create /cluster/sdn/zones --type vlan --zone vlanz --bridge $GUEST_BRIDGE --ipam pve"
  local pair name tag
  for pair in $SDN_VLAN_ZONES; do
    name="${pair%%:*}"; tag="${pair##*:}"
    _sdn_exists vnets "$name" || on_node 1 "pvesh create /cluster/sdn/vnets --vnet $name --zone vlanz --tag $tag --alias '$name (VLAN $tag)'"
  done

  # --- VXLAN overlay across nodes (no switch VLAN config needed) ---
  if [[ "$SDN_VXLAN_ENABLE" == yes ]]; then
    local peers; peers="$(for n in $(all_nodes); do printf '%s,' "$(node_ip "$n")"; done)"
    _sdn_exists zones vxz || on_node 1 "pvesh create /cluster/sdn/zones --type vxlan --zone vxz --peers ${peers%,} --mtu 1450"
    _sdn_exists vnets vxnet1 || on_node 1 "pvesh create /cluster/sdn/vnets --vnet vxnet1 --zone vxz --tag 10000 --alias 'overlay'"
  fi

  # --- WireGuard fabric (PVE 9.2+): encrypted node-to-node / site tunnels ---
  if [[ "$SDN_WIREGUARD_ENABLE" == yes ]]; then
    # VERIFY: fabric API path & parameters for protocol=wireguard on PVE 9.2.
    warn "WireGuard fabric: API parameters still to be verified in the lab — skipped for now."
    warn "Configure manually under Datacenter → SDN → Fabrics → Add WireGuard (subnet $SDN_WIREGUARD_CIDR)."
  fi

  on_node 1 "pvesh set /cluster/sdn"
  ok "SDN applied: VNets [$SDN_VLAN_ZONES]"
}
