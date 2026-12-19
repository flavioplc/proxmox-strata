#!/usr/bin/env bash
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Flavio Palacin
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Niko1221/Strata

APP="Strata"
var_tags="${var_tags:-ai}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-24576}"
var_disk="${var_disk:-60}"
# Ubuntu, not Debian: NVIDIA's Debian repository ships nvidia-smi as an empty
# package, and Strata identifies the card (and picks its engine) with nvidia-smi.
var_os="${var_os:-ubuntu}"
var_version="${var_version:-24.04}"
var_arm64="${var_arm64:-no}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

export var_strata_family="${var_strata_family:-}"
export var_strata_model="${var_strata_model:-}"
export var_strata_context="${var_strata_context:-}"
export var_strata_api_key="${var_strata_api_key:-}"

# Oldest NVIDIA driver accepted by Strata's CUDA 12 engine (Pascal and Volta).
MIN_NVIDIA_DRIVER="575.51"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/strata/.local/bin/strata ]]; then
    msg_error "No ${APP} installation found!"
    exit 1
  fi

  msg_info "Checking for Updates"
  local report pending
  if ! report=$(/usr/local/bin/strata update --check --output json 2>/dev/null); then
    msg_error "Unable to read the Strata update feed."
    exit 1
  fi
  pending=$(jq -r '[.engine.status, .control.status, (.shape_engines[]?.status)] | map(select(. == "available" or . == "install")) | length' <<<"$report")
  if [[ "$pending" == "0" ]]; then
    msg_ok "No update required. ${APP} is already up to date"
    exit
  fi
  msg_ok "Update available"

  msg_info "Stopping Service"
  systemctl stop strata
  msg_ok "Stopped Service"

  # A failed update keeps the previous engine, so the service is started again
  # either way before the failure is reported.
  msg_info "Updating ${APP}"
  local rc=0
  $STD /usr/local/bin/strata update --yes || rc=$?
  if ((rc == 0)); then
    msg_ok "Updated ${APP}"
  else
    msg_error "The update failed (code ${rc}); the previous version is kept."
  fi

  # Since the "one engine" change (Strata 0.2.32), a Qwen4 build installed for the
  # old second engine has to be converted once, or it no longer starts ("needs a
  # newer engine"). Nothing is downloaded; a build already converted is skipped.
  if ((rc == 0)); then
    local cfg name
    for cfg in /opt/strata/.local/share/strata/install/strata-qwen4-35b-a3b-*.json; do
      [[ -f "$cfg" ]] || continue
      name=$(basename "$cfg" .json)
      name=${name#strata-}
      msg_info "Checking ${name} (Patience)"
      if $STD /usr/local/bin/strata models move-to-main "$name"; then
        msg_ok "Checked ${name}"
      else
        msg_warn "Could not convert ${name}: run 'strata models move-to-main ${name}' to see why"
      fi
    done
  fi

  msg_info "Starting Service"
  systemctl start strata
  msg_ok "Started Service"
  ((rc == 0)) || exit "$rc"
  msg_ok "Updated successfully!"
  exit
}

# Everything below runs on the Proxmox host only: start() exits on its own when
# the script runs inside the container (update mode).

function confirm_or_exit() {
  [[ "${var_strata_force:-no}" == "yes" ]] && return 0
  if [[ -n "${mode:-}" ]] || ! : 2>/dev/null </dev/tty; then
    msg_error "Set var_strata_force=yes to continue anyway in an unattended install."
    exit 1
  fi
  declare -F reclaim_tty >/dev/null && reclaim_tty
  local reply=""
  read -r -p "Continue anyway? [y/N]: " reply </dev/tty || true
  [[ "${reply,,}" =~ ^(y|yes|o|oui)$ ]] || exit 1
}

# Fail before the container exists rather than after a 30 GB download.
function check_host() {
  if ! grep -qw avx2 /proc/cpuinfo; then
    msg_error "This CPU has no AVX2, which the Strata engine requires."
    exit 1
  fi

  local driver=""
  if [[ -r /proc/driver/nvidia/version ]]; then
    driver=$(grep -oP '\d{3,}\.\d+(\.\d+)?' /proc/driver/nvidia/version | head -n1 || true)
  fi
  if [[ -z "$driver" ]]; then
    msg_error "No NVIDIA driver is loaded on this host (/proc/driver/nvidia/version is missing)."
    exit 1
  fi
  if [[ "$(printf '%s\n' "$MIN_NVIDIA_DRIVER" "$driver" | sort -V | head -n1)" != "$MIN_NVIDIA_DRIVER" ]]; then
    msg_error "NVIDIA driver ${driver} is too old: Strata needs ${MIN_NVIDIA_DRIVER} or newer (580 is the last series for Pascal cards)."
    msg_error "Other containers using the GPU need the same driver version as the host: update them together."
    exit 1
  fi
  msg_ok "NVIDIA driver ${driver} is supported"

  local wanted available
  wanted="${RAM_SIZE:-$var_ram}"
  available=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
  if ((available < wanted)); then
    msg_warn "The container may use ${wanted} MiB of RAM but the host has ${available} MiB available."
    msg_warn "Running out of memory can stop other guests on this host, including storage VMs."
    confirm_or_exit
  fi
}

# The installer runs inside the container under lxc-attach, where stdin is never
# a terminal, so every question is asked here on the host, before the container
# is built. lxc-attach carries the exported var_* values into the container.
function ask_strata_settings() {
  if [[ -z "${mode:-}" ]] && : 2>/dev/null </dev/tty; then
    # A previous lxc-attach/pct call can leave us in a background process group.
    declare -F reclaim_tty >/dev/null && reclaim_tty
    echo
    if [[ -z "$var_strata_model" ]]; then
      read -r -p "Qwen4-35B-A3B build, compact or balanced [compact]: " var_strata_model </dev/tty || true
    fi
    if [[ -z "$var_strata_context" ]]; then
      read -r -p "Context size (32k, 64k, 128k) [32k]: " var_strata_context </dev/tty || true
    fi
    if [[ -z "$var_strata_api_key" ]]; then
      read -r -s -p "API key, 16 characters or more [generated]: " var_strata_api_key </dev/tty || true
      echo
    fi
  fi

  var_strata_family="${var_strata_family:-qwen4-35b-a3b}"
  var_strata_model="${var_strata_model:-compact}"
  var_strata_context="${var_strata_context:-32k}"

  # These values end up in a systemd environment file: keep them to plain words.
  local name
  for name in var_strata_family var_strata_model var_strata_context; do
    if [[ ! "${!name}" =~ ^[A-Za-z0-9._-]+$ ]]; then
      msg_error "${name} has an invalid value: ${!name}"
      exit 1
    fi
  done
  if [[ -n "$var_strata_api_key" && ! "$var_strata_api_key" =~ ^[A-Za-z0-9._-]{16,}$ ]]; then
    msg_error "The API key needs 16 characters or more, letters, digits and . _ - only."
    exit 1
  fi
  export var_strata_family var_strata_model var_strata_context var_strata_api_key
}

# The engine locks its lookup table in RAM. An unprivileged container cannot
# raise that limit itself, so it is set in the container config, then applied
# with a restart (the model download resumes where it stopped).
function allow_memory_lock() {
  local conf="/etc/pve/lxc/${CTID}.conf"
  grep -q '^lxc.prlimit.memlock' "$conf" && return 0
  msg_info "Allowing Memory Locking"
  echo "lxc.prlimit.memlock: unlimited" >>"$conf"
  if pct reboot "$CTID" --timeout 180 >/dev/null 2>&1; then
    msg_ok "Allowed Memory Locking"
  else
    msg_warn "Container ${CTID} did not restart; restart it once to apply lxc.prlimit.memlock"
  fi
}

start
check_host
ask_strata_settings
build_container
description
allow_memory_lock

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} The model (about 27 GB for compact) is now downloading. Follow it with:${CL}"
echo -e "${TAB}${BGN}pct exec ${CTID} -- journalctl -u strata -f${CL}"
echo -e "${INFO}${YW} Show the API key with:${CL}"
echo -e "${TAB}${BGN}pct exec ${CTID} -- grep ^API_KEY /etc/strata/strata.env${CL}"
echo -e "${INFO}${YW} Once the model is loaded, the OpenAI-compatible API answers at:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:8080/v1${CL}"
