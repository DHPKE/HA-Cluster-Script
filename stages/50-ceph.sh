#!/usr/bin/env bash
# Stage 50 — hyper-converged Ceph on the fast NIC: packages, init, MON/MGR,
# one OSD per configured disk (OS disks refused), RBD pool, CephFS, tuning.

stage_ceph() {
  local n disk
  (( NODE_COUNT >= 3 )) || warn "Ceph with < 3 nodes is not HA-safe"
  # --- packages on every node ---
  local repo="no-subscription"; [[ "$PVE_REPO" == enterprise ]] && repo="enterprise"
  for n in $(all_nodes); do
    if query_node "$n" 'ceph --version' 2>/dev/null | grep -qi "$CEPH_VERSION"; then
      ok "$(node_name "$n"): Ceph $CEPH_VERSION installed"; continue
    fi
    on_node "$n" "yes | pveceph install --repository $repo --version $CEPH_VERSION"
  done

  # --- init (once) ---
  if [[ -z "$(query_node 1 'test -f /etc/pve/ceph.conf && echo yes' || true)" ]]; then
    # one Ceph network by default; separate replication network only if configured
    on_node 1 "pveceph init --network $CEPH_PUBLIC_CIDR${CEPH_CLUSTER_CIDR:+ --cluster-network $CEPH_CLUSTER_CIDR}"
  fi

  # --- monitors + managers ---
  for n in $(mon_nodes); do
    on_node "$n" "test -d /var/lib/ceph/mon/ceph-$(node_name "$n") || pveceph mon create --mon-address $(nodevar "$n" CEPH_PUBLIC_IP)"
    on_node "$n" "test -d /var/lib/ceph/mgr/ceph-$(node_name "$n") || pveceph mgr create"
  done

  # --- OSDs: one per whole disk, skip disks already in use ---
  for n in $(all_nodes); do
    for disk in $(nodevar "$n" OSD_DISKS); do
      # Safety: never touch OS disks (ZFS rpool / LVM "pve" / mounted / swap);
      # disks with old partitions are only wiped with OSD_FORCE_ZAP=yes.
      { remote_lib; cat <<EOF
set -euo pipefail
d="\$(readlink -f "$disk")"
[ -b "\$d" ] || { echo "$disk: no such block device" >&2; exit 1; }
case "\$(disk_state "\$d")" in
  ceph) echo "\$d: OSD already exists"; exit 0 ;;
  boot) echo "\$d: holds the operating system — refusing" >&2; exit 1 ;;
  used) [ "${OSD_FORCE_ZAP:-no}" = yes ] || { echo "\$d: has partitions/filesystem — set OSD_FORCE_ZAP=yes" >&2; exit 1; }
        ceph-volume lvm zap "\$d" --destroy >/dev/null ;;
esac
pveceph osd create "\$d"
EOF
      } | on_node_script "$n"
    done
  done

  # --- pool for VM disks (registered as PVE storage) ---
  on_node 1 "ceph osd pool ls | grep -qx '$CEPH_POOL_NAME' || \
    pveceph pool create '$CEPH_POOL_NAME' --size $CEPH_POOL_SIZE --min_size $CEPH_POOL_MIN_SIZE \
      --pg_autoscale_mode on --application rbd --add_storages 1"

  # --- CephFS for ISOs, templates, snippets ---
  if [[ "$CEPH_CEPHFS" == yes ]]; then
    for n in $(mon_nodes); do
      on_node "$n" "test -d /var/lib/ceph/mds/ceph-$(node_name "$n") || pveceph mds create"
    done
    on_node 1 "ceph fs ls | grep -q 'name: cephfs' || pveceph fs create --name cephfs --add-storage 1"
    on_node 1 "pvesm set cephfs --content iso,vztmpl,backup,snippets"
  fi

  # --- tuning ---
  local begin end; read -r begin end <<<"$CEPH_SCRUB_HOURS"
  on_node 1 "
    ceph config set osd osd_scrub_begin_hour $begin
    ceph config set osd osd_scrub_end_hour $end
    ceph config set osd osd_max_backfills 1
    ceph config set osd osd_recovery_max_active 3
    ceph config set global mon_warn_on_pool_no_redundancy true
    ceph config set mon mon_clock_drift_allowed 0.05"
  # osd_memory_target: ~25% of RAM per node / #OSDs, clamped to 2..8 GiB
  for n in $(all_nodes); do
    local osds; osds=$(wc -w <<<"$(nodevar "$n" OSD_DISKS)")
    on_node "$n" "
      mem=\$(awk '/MemTotal/{print int(\$2*1024)}' /proc/meminfo)
      t=\$(( mem / 4 / $osds )); g=\$((1024**3))
      (( t < 2*g )) && t=\$((2*g)); (( t > 8*g )) && t=\$((8*g))
      ceph config set osd/host:$(node_name "$n") osd_memory_target \$t"
  done

  if [[ "$DRY_RUN" != 1 ]]; then
    info "Waiting for HEALTH_OK (max 10 min)"
    local t=0
    until query_node 1 'ceph health' | grep -q HEALTH_OK; do
      (( t += 15 )); (( t >= 600 )) && { warn "Ceph not HEALTH_OK yet:"; query_node 1 'ceph health detail' | head -20; break; }
      sleep 15
    done
  fi
  ok "Ceph ready: pool '$CEPH_POOL_NAME' (size $CEPH_POOL_SIZE/$CEPH_POOL_MIN_SIZE)"
}
