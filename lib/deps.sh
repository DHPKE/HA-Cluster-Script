#!/usr/bin/env bash
# lib/deps.sh — dependencies on the ADMIN machine (the nodes need nothing
# extra: stock Proxmox has every tool the installer uses there, and stage
# "prepare" installs the rest). Checked before every run; installable with
#   ./install.sh --stage deps

# command -> package, per package manager
_pkg_for() {  # _pkg_for CMD PM
  local c="$1" pm="$2"
  case "$c" in
    ssh|scp|ssh-keygen|ssh-copy-id)
      case "$pm" in apt) echo openssh-client ;; pacman) echo openssh ;; brew) [[ "$c" == ssh-copy-id ]] && echo ssh-copy-id ;; *) echo openssh-clients ;; esac ;;
    ping)                 case "$pm" in apt) echo iputils-ping ;; brew) ;; *) echo iputils ;; esac ;;
    timeout|realpath|seq|md5sum) echo coreutils ;;
    awk)                  echo gawk ;;
    sed)                  case "$pm" in brew) echo gnu-sed ;; *) echo sed ;; esac ;;
    grep)                 echo grep ;;
    diff)                 echo diffutils ;;
    xargs|find)           echo findutils ;;
    unzip)                echo unzip ;;
    xorriso)              echo xorriso ;;
  esac
}

# Commands every stage relies on
DEP_CMDS=(ssh scp ssh-keygen ssh-copy-id ping timeout realpath seq awk sed grep diff xargs find)

_pkg_manager() {
  local pm
  for pm in apt-get dnf yum zypper pacman brew; do
    command -v "$pm" >/dev/null 2>&1 && { case "$pm" in apt-get) echo apt ;; *) echo "$pm" ;; esac; return; }
  done
  echo unknown
}

_install_cmd() {  # _install_cmd PM PKG... -> the command line to install them
  local pm="$1"; shift
  local sudo=""; [[ $EUID -ne 0 && "$pm" != brew ]] && sudo="sudo "
  case "$pm" in
    apt)    echo "${sudo}apt-get update && ${sudo}apt-get install -y $*" ;;
    dnf)    echo "${sudo}dnf install -y $*" ;;
    yum)    echo "${sudo}yum install -y $*" ;;
    zypper) echo "${sudo}zypper --non-interactive install $*" ;;
    pacman) echo "${sudo}pacman -S --needed --noconfirm $*" ;;
    brew)   echo "brew install $*" ;;
  esac
}

# missing_deps CMD... -> prints the missing commands
missing_deps() { local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || echo "$c"; done; }

# check_deps [install] — verify the admin machine; with "install", offer to
# install what is missing (asks first unless -y; never in --dry-run)
check_deps() {
  local mode="${1:-check}" pm missing pkgs c p
  # pure bash here: the check must not depend on the tools it checks for
  missing="$(missing_deps "${DEP_CMDS[@]}")"; missing="${missing//$'\n'/ }"
  if [[ -z "${missing// /}" ]]; then
    [[ "$mode" == install ]] && ok "Admin machine has every required tool"
    return 0
  fi
  pm="$(_pkg_manager)"
  local -A seen=(); pkgs=""
  for c in $missing; do p="$(_pkg_for "$c" "$pm")"; [[ -n "$p" && -z "${seen[$p]:-}" ]] && { seen[$p]=1; pkgs+="$p "; }; done
  pkgs="${pkgs% }"
  warn "Missing on this admin machine: $missing"
  if [[ "$pm" == unknown || -z "$pkgs" ]]; then
    die "Install these tools with your package manager, then run again: $missing"
  fi
  local cmd; cmd="$(_install_cmd "$pm" $pkgs)"
  if [[ "$mode" != install && "${OFFLINE:-0}" == 1 ]]; then
    warn "Offline dry run continues; install them before a real run:  $cmd"; return 0
  fi
  if [[ "$mode" != install || "$DRY_RUN" == 1 ]]; then
    die "Install them with:  $cmd   (or: ./install.sh --stage deps)"
  fi
  confirm "Install now with: $cmd ?" || die "Not installed. Run: $cmd"
  bash -c "$cmd" || die "Installation failed — run it by hand: $cmd"
  missing="$(missing_deps "${DEP_CMDS[@]}")"
  [[ -z "$missing" ]] || die "Still missing after install: ${missing//$'\n'/ }"
  ok "Dependencies installed"
}

# Extra tools for the optional ISO stage (Debian/Proxmox admin machine only)
check_iso_deps() {
  local missing; missing="$(missing_deps proxmox-auto-install-assistant xorriso | xargs)"
  [[ -z "$missing" ]] && return 0
  [[ "$DRY_RUN" == 1 ]] && { warn "ISO stage needs: $missing (not installed)"; return 0; }
  die "The ISO stage needs: $missing. On Debian 13: add the Proxmox repository
     (see the manual, 'Preparing the admin machine'), then: apt-get install -y proxmox-auto-install-assistant xorriso"
}

stage_deps() {
  check_deps install
  local iso; iso="$(missing_deps proxmox-auto-install-assistant xorriso | xargs)"
  if [[ -n "$iso" ]]; then info "Only for the optional ISO stage (not needed with installed Proxmox nodes): $iso"
  else ok "ISO stage tools present"; fi
}
