#!/usr/bin/env bash
# =============================================================================
#  Proxmox VE HA-Cluster installer
#  Fresh Proxmox VE nodes -> identity -> network -> cluster -> Ceph -> HA
#  -> SDN -> templates -> operations
#
#  Usage:
#    ./install.sh --stage deps             # install missing tools on this admin machine
#    ./install.sh --stage wizard           # connect to the nodes, ask questions, write config
#    ./install.sh                          # run all stages
#    ./install.sh --stage iso              # (optional) unattended bare-metal install ISOs
#    ./install.sh --from ceph              # resume from a stage
#    ./install.sh --stage ha --dry-run     # show what a stage would do
# =============================================================================
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export ROOT_DIR

# Stand-alone commands: run on a Proxmox node, need no config file.
case "${1:-}" in
  new-cluster|replace-node|post-setup) tool="$1"; shift; exec bash "$ROOT_DIR/tools/$tool.sh" "$@" ;;
esac

# Stages, in order. Starting point: freshly installed, unconfigured PVE nodes.
# "wizard" asks the questions; "iso" is optional (unattended bare-metal install).
STAGES=(bootstrap preflight network identity prepare cluster ceph ha sdn templates ops)
ALL_STAGES=(deps wizard iso "${STAGES[@]}")

usage() {
  cat <<EOF
Usage: $0 [options]
       $0 new-cluster --name NAME IP IP...   cluster without Ceph/HA (run on first node)
       $0 replace-node STEP [options]        replace a dead cluster node (run on new node)
       $0 post-setup COMMAND                 status, update, backup, restore-vms, ssh-keys
       (add --help to these commands for details)

  --stage NAME     run only this stage (${ALL_STAGES[*]})
                   "deps" installs missing tools on this admin machine
  --from NAME      run post-install stages starting at NAME
  --config FILE    config file (default: config/cluster.conf)
  --dry-run        print commands instead of executing them
  --offline        with --dry-run: don't contact nodes at all
  --force          re-run stages already marked done
  -y, --yes        don't ask for confirmation
  -h, --help       this help
EOF
}

if (( BASH_VERSINFO[0] < 4 )); then
  echo "This installer needs bash 4 or newer (found $BASH_VERSION)." >&2
  echo "Run it from a Linux admin machine, or on macOS: brew install bash coreutils" >&2
  exit 1
fi

ONLY="" FROM="" FORCE=0
while (($#)); do
  case "$1" in
    --stage)   ONLY="$2"; shift 2 ;;
    --from)    FROM="$2"; shift 2 ;;
    --config)  CONFIG_FILE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; export CONFIG_FILE; shift 2 ;;
    --dry-run) export DRY_RUN=1; shift ;;
    --offline) export OFFLINE=1; shift ;;
    --force)   FORCE=1; shift ;;
    -y|--yes)  export ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

# shellcheck source=lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=lib/config.sh
source "$ROOT_DIR/lib/config.sh"
# shellcheck source=lib/deps.sh
source "$ROOT_DIR/lib/deps.sh"
# shellcheck source=lib/remote.sh
source "$ROOT_DIR/lib/remote.sh"
# shellcheck source=lib/wizard.sh
source "$ROOT_DIR/lib/wizard.sh"
for f in "$ROOT_DIR"/stages/*.sh; do
  # shellcheck disable=SC1090
  source "$f"
done

trap 'warn "Aborted at line $LINENO. Log: $LOG_FILE"' ERR

run_stage() {
  local s="$1"
  declare -F "stage_$s" >/dev/null || die "Unknown stage: $s"
  if [[ "$FORCE" != 1 && "$s" != wizard ]] && state_done "$s"; then
    ok "Stage '$s' already done (use --force to re-run)"; return 0
  fi
  section "Stage: $s"
  "stage_$s"
  state_mark "$s"
  ok "Stage '$s' finished"
}

main() {
  info "Log: $LOG_FILE${DRY_RUN:+  }$([[ "${DRY_RUN:-0}" == 1 ]] && echo '(DRY RUN)')"

  # Dependencies of this admin machine — before anything else
  if [[ "$ONLY" == deps ]]; then section "Stage: deps"; stage_deps; exit 0; fi
  check_deps
  if [[ "$ONLY" == iso ]]; then check_iso_deps; fi

  if [[ "$ONLY" == wizard ]]; then run_stage wizard; exit 0; fi
  load_config

  if [[ -n "$ONLY" ]]; then run_stage "$ONLY"; exit 0; fi

  local started=0 s
  [[ -z "$FROM" ]] && started=1
  for s in "${STAGES[@]}"; do
    [[ "$s" == "$FROM" ]] && started=1
    (( started )) && run_stage "$s"
  done
  (( started )) || die "Unknown stage for --from: $FROM"

  section "Done"
  ok "Cluster '$CLUSTER_NAME' is up. GUI: https://$(node_ip 1):8006"
  info "Health: ./tools/healthcheck.sh (also runs every $HEALTHCHECK_INTERVAL on the nodes)"
}

main
