#!/usr/bin/env bash
# lib/common.sh — logging, command execution, remote helpers, state tracking.
# shellcheck disable=SC2034

# ---- Output -----------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\e[0m'; C_DIM=$'\e[2m'; C_RED=$'\e[31m'; C_GRN=$'\e[32m'
  C_YLW=$'\e[33m'; C_BLU=$'\e[34m'; C_BOLD=$'\e[1m'
else
  C_RESET=""; C_DIM=""; C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_BOLD=""
fi

LOG_FILE="${LOG_FILE:-${ROOT_DIR:-.}/logs/install-$(date +%Y%m%d-%H%M%S).log}"
mkdir -p "$(dirname "$LOG_FILE")"

_log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE"; }
info()    { _log "INFO  $*"; printf '%s•%s %s\n' "$C_BLU" "$C_RESET" "$*"; }
ok()      { _log "OK    $*"; printf '%s✔%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn()    { _log "WARN  $*"; printf '%s!%s %s\n' "$C_YLW" "$C_RESET" "$*" >&2; }
die()     { _log "FATAL $*"; printf '%s✘ %s%s\n' "$C_RED" "$*" "$C_RESET" >&2; exit 1; }
section() { _log "==== $* ===="; printf '\n%s━━ %s ━━%s\n' "$C_BOLD" "$*" "$C_RESET"; }

# ---- Command execution (dry-run aware) --------------------------------------
DRY_RUN="${DRY_RUN:-0}"

# run CMD...  — run locally
run() {
  _log "RUN   $*"
  if [[ "$DRY_RUN" == 1 ]]; then printf '%s  [dry] %s%s\n' "$C_DIM" "$*" "$C_RESET"; return 0; fi
  "$@" >>"$LOG_FILE" 2>&1 || die "Command failed: $* (see $LOG_FILE)"
}

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new
          -o ServerAliveInterval=15)

# on_node N CMD-STRING — run a shell snippet on node N as root
on_node() {
  local n="$1"; shift
  local ip; ip="$(node_addr "$n")"
  _log "SSH   [$(node_name "$n")@$ip] $*"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '%s  [dry:%s@%s] %s%s\n' "$C_DIM" "$(node_name "$n")" "$ip" "$*" "$C_RESET"; return 0
  fi
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "root@$ip" "set -euo pipefail; $*" 2>&1 | tee -a "$LOG_FILE" >/dev/null \
    || die "Remote command failed on $(node_name "$n"): $*"
}

# on_node_script N  < script — pipe a multi-line script (stdin) to node N
on_node_script() {
  local n="$1" ip; ip="$(node_addr "$n")"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '%s  [dry:%s@%s] <script>%s\n' "$C_DIM" "$(node_name "$n")" "$ip" "$C_RESET"
    local body; body="$(cat)"
    if grep -q '^# --- end remote_lib ---$' <<<"$body"; then
      echo "      | <helper functions: boot_disks, disk_state, discover>"
      body="$(sed '1,/^# --- end remote_lib ---$/d' <<<"$body")"
    fi
    sed 's/^/      | /' <<<"$body" | grep -v '^      | *#' | head -n 30; return 0
  fi
  ssh "${SSH_OPTS[@]}" "root@$ip" 'bash -s' 2>&1 | tee -a "$LOG_FILE" >/dev/null \
    || die "Remote script failed on $(node_name "$n")"
}

# query_node N CMD — run read-only command, return stdout (also in dry-run)
query_node() {
  local n="$1"; shift
  [[ "$DRY_RUN" == 1 && "${OFFLINE:-0}" == 1 ]] && return 0
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "root@$(node_addr "$n")" "$*" 2>/dev/null
}

# query_node_script N < script — run a script read-only, return stdout
query_node_script() {
  local n="$1"
  if [[ "$DRY_RUN" == 1 && "${OFFLINE:-0}" == 1 ]]; then cat >/dev/null; return 0; fi
  ssh "${SSH_OPTS[@]}" "root@$(node_addr "$n")" 'bash -s' 2>>"$LOG_FILE"
}

# copy_to_node N LOCAL REMOTE
copy_to_node() {
  local n="$1" src="$2" dst="$3"
  _log "SCP   $src -> $(node_name "$n"):$dst"
  [[ "$DRY_RUN" == 1 ]] && { printf '%s  [dry:%s@%s] copy %s -> %s%s\n' "$C_DIM" "$(node_name "$n")" "$(node_addr "$n")" "$src" "$dst" "$C_RESET"; return 0; }
  scp -q "${SSH_OPTS[@]}" "$src" "root@$(node_addr "$n"):$dst" || die "Copy to $(node_name "$n") failed"
}

wait_for_ssh() {
  local n="$1" timeout="${2:-300}" t=0
  [[ "$DRY_RUN" == 1 ]] && return 0
  until ssh "${SSH_OPTS[@]}" "root@$(node_addr "$n")" true 2>/dev/null; do
    (( t += 5 )); (( t >= timeout )) && die "$(node_name "$n") not reachable at $(node_addr "$n") after ${timeout}s"
    sleep 5
  done
}

# ---- Interaction ------------------------------------------------------------
ASSUME_YES="${ASSUME_YES:-0}"
confirm() {
  [[ "$ASSUME_YES" == 1 ]] && return 0
  local reply; read -r -p "$1 [y/N] " reply; [[ "$reply" =~ ^[Yy] ]]
}

# ---- State (resumable stages) -----------------------------------------------
STATE_DIR="${ROOT_DIR:-.}/state"
mkdir -p "$STATE_DIR"
state_done() { [[ -f "$STATE_DIR/$1.done" ]]; }
state_mark() { [[ "$DRY_RUN" == 1 ]] || date -Is >"$STATE_DIR/$1.done"; }
state_reset() { rm -f "$STATE_DIR/$1.done"; }

# ---- Small utils ------------------------------------------------------------
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command missing: $1"; }
cidr_prefix() { echo "${1#*/}"; }
is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
