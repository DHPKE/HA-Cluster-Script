#!/usr/bin/env bash
# Stage 90 — day-2 operations: backups, health monitoring, final report.

stage_ops() {
  local n

  # --- scheduled backups ---
  if [[ -n "$BACKUP_STORAGE" ]]; then
    on_node 1 "pvesh get /cluster/backup --output-format json | grep -q '\"id\":\"pve-ha-daily\"' || \
      pvesh create /cluster/backup --id pve-ha-daily --schedule '$BACKUP_SCHEDULE' \
        --storage $BACKUP_STORAGE --all 1 --mode snapshot --compress zstd \
        --prune-backups '$BACKUP_KEEP' --enabled 1"
    ok "Backup job: $BACKUP_SCHEDULE → $BACKUP_STORAGE ($BACKUP_KEEP)"
  else
    warn "No BACKUP_STORAGE set — no backup job created. HA is not a backup!"
  fi

  # --- health check + timer on every node ---
  for n in $(all_nodes); do
    copy_to_node "$n" "$ROOT_DIR/tools/healthcheck.sh" /usr/local/sbin/pve-healthcheck
    on_node "$n" "chmod 755 /usr/local/sbin/pve-healthcheck
cat > /etc/systemd/system/pve-healthcheck.service <<'EOF'
[Unit]
Description=Proxmox cluster health check
[Service]
Type=oneshot
Environment=MAILTO=$ADMIN_EMAIL
ExecStart=/usr/local/sbin/pve-healthcheck --quiet
SuccessExitStatus=1 2
EOF
cat > /etc/systemd/system/pve-healthcheck.timer <<'EOF'
[Unit]
Description=Run Proxmox health check every $HEALTHCHECK_INTERVAL
[Timer]
OnBootSec=5min
OnUnitActiveSec=$HEALTHCHECK_INTERVAL
RandomizedDelaySec=60
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload && systemctl enable --now pve-healthcheck.timer"
  done
  ok "Health check timer active on all nodes (every $HEALTHCHECK_INTERVAL)"

  # --- final report ---
  if [[ "$DRY_RUN" != 1 ]]; then
    section "Cluster report"
    query_node 1 'pvecm status | sed -n "/Votequorum/,\$p"; echo; ceph -s; echo; ha-manager status' | sed 's/^/  /'
    query_node 1 '/usr/local/sbin/pve-healthcheck' | sed 's/^/  /' || true
  fi
}
