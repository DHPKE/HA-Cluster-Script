#!/usr/bin/env bash
# Stage 60 — High Availability: fencing, datacenter options, CRS scheduler,
# migration network. Guests are added to HA by later stages via ha_add().

# ha_add vm:100|ct:200 — put a guest under HA management (idempotent)
ha_add() {
  local sid="$1"
  on_node 1 "ha-manager status | grep -q 'service $sid ' || \
    ha-manager add $sid --state started --max_restart 2 --max_relocate 2"
}

stage_ha() {
  local n
  # --- fencing: watchdog module must be active on every node ---
  for n in $(all_nodes); do
    on_node "$n" "
      grep -q '^WATCHDOG_MODULE=$HA_WATCHDOG' /etc/default/pve-ha-manager 2>/dev/null || \
        echo 'WATCHDOG_MODULE=$HA_WATCHDOG' >> /etc/default/pve-ha-manager
      systemctl restart watchdog-mux pve-ha-lrm pve-ha-crm"
  done

  # --- datacenter-wide options ---
  local opts=(
    --ha "shutdown_policy=$HA_SHUTDOWN_POLICY"
    --migration "type=$MIGRATION_TYPE,network=$MIGRATION_CIDR"
    --crs "ha=$HA_CRS_MODE,ha-rebalance-on-start=1"
    --email_from "pve@$DOMAIN"
    --keyboard "$KEYBOARD"
  )
  on_node 1 "pvesh set /cluster/options $(printf '%q ' "${opts[@]}")"

  if [[ "$HA_DYNAMIC_LB" == yes ]]; then
    # VERIFY: PVE 9.2 Dynamic Load Balancer option name/values on a lab cluster.
    warn "Dynamic Load Balancer: enable under Datacenter → Options → Cluster Resource Scheduling (CLI flag to be verified)"
  fi

  # --- sanity ---
  if [[ "$DRY_RUN" != 1 ]]; then
    query_node 1 'ha-manager status' | grep -q 'quorum OK' || die "HA manager reports no quorum"
  fi
  ok "HA configured: policy=$HA_SHUTDOWN_POLICY, CRS=$HA_CRS_MODE, watchdog=$HA_WATCHDOG"
  info "Tip (PVE 9.2): use HA 'disarm' during planned maintenance instead of stopping services."
}
