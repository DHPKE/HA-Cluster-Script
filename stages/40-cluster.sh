#!/usr/bin/env bash
# Stage 40 — form the Proxmox cluster with two corosync links and join all
# nodes. link0 = corosync subnet on the LAN NIC, link1 = Ceph address on the
# fast NIC (different cable). Single-NIC nodes: two subnets/VLANs, one cable.

_in_cluster() { [[ -n "$(query_node "$1" 'test -f /etc/pve/corosync.conf && echo yes' || true)" ]]; }

stage_cluster() {
  local n link0 link1
  # --- create on node 1 ---
  if _in_cluster 1; then
    ok "$(node_name 1) already has a cluster"
  else
    link0="$(corosync_link0 1)"; link1="$(corosync_link1 1)"
    info "Creating cluster '$CLUSTER_NAME' on $(node_name 1)"
    on_node 1 "pvecm create '$CLUSTER_NAME' --link0 address=$link0,priority=20 --link1 address=$link1,priority=10"
  fi

  # --- join the others one by one ---
  for n in $(other_nodes); do
    if _in_cluster "$n"; then ok "$(node_name "$n") already joined"; continue; fi
    link0="$(corosync_link0 "$n")"; link1="$(corosync_link1 "$n")"
    info "Joining $(node_name "$n")"
    on_node "$n" "pvecm add $(node_ip 1) --use_ssh 1 --link0 address=$link0 --link1 address=$link1"
    [[ "$DRY_RUN" == 1 ]] || sleep 10
  done

  # --- QDevice for even-sized clusters (mandatory for 2 nodes) ---
  if [[ -n "${QDEVICE_IP:-}" ]]; then
    info "Setting up QDevice at $QDEVICE_IP (needs corosync-qnetd installed there)"
    for n in $(all_nodes); do on_node "$n" "apt-get -y -q install corosync-qdevice"; done
    on_node 1 "pvecm status | grep -q 'Qdevice' || pvecm qdevice setup $QDEVICE_IP --force"
  elif (( NODE_COUNT % 2 == 0 )); then
    warn "Even node count ($NODE_COUNT) without QDevice: a 50/50 split loses quorum. Consider QDEVICE_IP."
  fi

  # --- verify ---
  if [[ "$DRY_RUN" != 1 ]]; then
    query_node 1 'pvecm status' | grep -q 'Quorate:.*Yes' || die "Cluster is not quorate"
    local members; members="$(query_node 1 'pvecm nodes | grep -c "^ *[0-9]"' || echo 0)"
    (( members == NODE_COUNT )) || die "Expected $NODE_COUNT members, got $members"
  fi
  ok "Cluster '$CLUSTER_NAME' quorate with $NODE_COUNT nodes, 2 corosync links"
}
