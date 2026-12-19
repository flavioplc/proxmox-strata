#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Flavio Palacin
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Niko1221/Strata

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Asked on the host by ct/strata.sh: there is no terminal in here.
STRATA_FAMILY="${var_strata_family:-qwen4-35b-a3b}"
STRATA_MODEL="${var_strata_model:-compact}"
STRATA_CONTEXT="${var_strata_context:-32k}"
STRATA_API_KEY="${var_strata_api_key:-$(openssl rand -hex 24)}"

msg_info "Installing Dependencies"
$STD apt install -y \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating strata User"
useradd --system --user-group --create-home --home-dir /opt/strata --shell /usr/sbin/nologin strata
msg_ok "Created strata User"

export INSTALL_NVIDIA_DRIVERS=yes # nobody can answer the question under lxc-attach
setup_hwaccel "strata"

msg_info "Checking the GPU"
if ! command -v nvidia-smi >/dev/null 2>&1; then
  DRIVER_SERIES=$(grep -oP '\d{3,}(?=\.\d+)' /proc/driver/nvidia/version 2>/dev/null | head -n1 || true)
  [[ -n "$DRIVER_SERIES" ]] && $STD apt install -y --no-install-recommends "nvidia-utils-${DRIVER_SERIES}" || true
fi
# As the service user: root could reach devices that the service cannot.
if ! GPU_NAME=$(runuser -u strata -- nvidia-smi --query-gpu=name --format=csv,noheader 2>&1 | head -n1) || [[ -z "$GPU_NAME" ]]; then
  msg_error "nvidia-smi does not work in this container, so Strata cannot use the GPU: ${GPU_NAME:-no output}"
  msg_error "Check the /dev/nvidia* devices in the container config and that the driver libraries match the host driver."
  exit 1
fi
msg_ok "Found ${GPU_NAME}"

msg_info "Installing Strata"
cat <<'EOS' >/usr/local/bin/strata
#!/usr/bin/env bash
# Runs the Strata terminal as the service user, with the API key of the service.
cd /opt/strata || exit 1
# Read, not sourced: EXTRA_ARGS may hold unquoted spaces.
STRATA_API_KEY=$(sed -n 's/^API_KEY=//p' /etc/strata/strata.env 2>/dev/null)
export STRATA_API_KEY
if [[ $EUID -eq 0 ]]; then
  exec runuser -u strata -- env HOME=/opt/strata /opt/strata/.local/bin/strata "$@"
fi
exec env HOME=/opt/strata /opt/strata/.local/bin/strata "$@"
EOS
chmod 755 /usr/local/bin/strata
curl -fsSL https://github.com/Niko1221/Strata/releases/latest/download/install.sh -o /opt/strata/install.sh
(cd /opt/strata && $STD runuser -u strata -- env HOME=/opt/strata sh /opt/strata/install.sh)
rm -f /opt/strata/install.sh
msg_ok "Installed Strata"

msg_info "Downloading the Engine (Patience)"
$STD /usr/local/bin/strata update --yes
if ! /usr/local/bin/strata components engine --output json | jq -e '.usable == true' >/dev/null; then
  msg_error "Strata has no engine for this GPU (${GPU_NAME})."
  exit 1
fi
msg_ok "Downloaded Engine $(/usr/local/bin/strata components engine --output json | jq -r '.engine.version + " (" + .engine.variant + ")"')"

msg_info "Configuring Strata"
mkdir -p /etc/strata
cat <<EOS >/etc/strata/strata.env
# Settings of the strata service. After a change: systemctl restart strata
# Models that fit this machine: strata launch --plan --family <family> --model <model>
# (the names are those of Strata's Docker image)
FAMILY=${STRATA_FAMILY}
MODEL=${STRATA_MODEL}
CONTEXT=${STRATA_CONTEXT}
VISION=off
PORT=8080
DATA_DIR=/opt/strata/models
API_KEY=${STRATA_API_KEY}
# More "strata launch" options, separated by spaces (see: strata launch --help)
# idle-unload: seconds without requests before the model leaves the GPU and the
# RAM; the next request loads it again. Remove it to keep the model loaded.
EXTRA_ARGS=--set idle-unload=900
# RAM caps of the engine, in MiB. Left empty, they are worked out at each start
# from the container's RAM: STRATA_MEMORY_LIMIT_MIB = all of it, and
# STRATA_Q4S_PCIE_TIER_MIB (experts locked in RAM for the GPU) = a third of it,
# 4096 to 16384. Without these caps the engine can count the host's free RAM
# and get killed for lack of memory. Larger tier = faster, closer to the limit.
STRATA_MEMORY_LIMIT_MIB=
STRATA_Q4S_PCIE_TIER_MIB=
EOS
chown root:strata /etc/strata/strata.env
chmod 640 /etc/strata/strata.env
install -d -o strata -g strata /opt/strata/models

cat <<'EOS' >/usr/local/bin/strata-service
#!/usr/bin/env bash
# Started by strata.service. "strata launch --no-tui" downloads, loads and serves
# the model, then returns and leaves the server in the background, so this script
# stays up to watch it and stops it cleanly (same approach as Strata's own image).
set -u
STRATA=/opt/strata/.local/bin/strata
launch_pid=""
stopping=""
export STRATA_LAUNCH_KEY="$API_KEY"

on_term() {
  stopping=1
  if [[ -n "$launch_pid" ]] && kill -0 "$launch_pid" 2>/dev/null; then
    kill -INT "$launch_pid" 2>/dev/null # still downloading or loading
    for _ in {1..30}; do
      kill -0 "$launch_pid" 2>/dev/null || break
      sleep 1
    done
    kill -TERM "$launch_pid" 2>/dev/null
  fi
  "$STRATA" launch --stop
  exit 0
}
trap on_term TERM INT

if ! "$STRATA" components engine --output json | grep -q '"usable": *true'; then
  echo "No engine matches this GPU, or the GPU is not visible in this container:"
  "$STRATA" components engine
  exit 3
fi

# Inside the container /proc/meminfo shows the container's limit (lxcfs), while
# the engine may read the host's free RAM: give it explicit caps.
mem_mib=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
if [[ -z "${STRATA_MEMORY_LIMIT_MIB:-}" ]]; then
  STRATA_MEMORY_LIMIT_MIB=$mem_mib
fi
if [[ -z "${STRATA_Q4S_PCIE_TIER_MIB:-}" ]]; then
  tier=$((mem_mib / 3 / 1024 * 1024))
  ((tier < 4096)) && tier=4096
  ((tier > 16384)) && tier=16384
  STRATA_Q4S_PCIE_TIER_MIB=$tier
fi
export STRATA_MEMORY_LIMIT_MIB STRATA_Q4S_PCIE_TIER_MIB
echo "RAM caps: ${STRATA_MEMORY_LIMIT_MIB} MiB in all, ${STRATA_Q4S_PCIE_TIER_MIB} MiB locked for the GPU"

read -ra extra_args <<<"${EXTRA_ARGS:-}"
echo "Starting ${FAMILY}/${MODEL} with a ${CONTEXT} context"
# A background job ignores SIGINT; env restores it so that a download can be stopped.
env --default-signal=INT "$STRATA" launch --no-tui --yes --restart \
  --family "$FAMILY" --model "$MODEL" --context "$CONTEXT" \
  --vision "$VISION" --data-dir "$DATA_DIR" \
  --access lan --port "$PORT" --api-key-env STRATA_LAUNCH_KEY \
  "${extra_args[@]}" &
launch_pid=$!
wait "$launch_pid"
rc=$?
launch_pid=""
[[ -n "$stopping" ]] && exit 0
if ((rc != 0)); then
  echo "strata launch stopped with code ${rc}; the lines above say why."
  exit "$rc"
fi

failures=0
while [[ -z "$stopping" ]]; do
  if "$STRATA" launch --status --output json 2>/dev/null | grep -q '"state": *"ready"'; then
    failures=0
  else
    failures=$((failures + 1))
  fi
  if ((failures >= 3)); then
    echo "The Strata server is no longer running."
    exit 1
  fi
  sleep 20 &
  wait $!
done
EOS
chmod 755 /usr/local/bin/strata-service
msg_ok "Configured Strata"

msg_info "Creating Service"
cat <<'EOS' >/etc/systemd/system/strata.service
[Unit]
Description=Strata LLM Server
Documentation=https://github.com/Niko1221/Strata
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=1h
StartLimitBurst=5

[Service]
Type=exec
User=strata
Group=strata
WorkingDirectory=/opt/strata
Environment=HOME=/opt/strata
EnvironmentFile=/etc/strata/strata.env
ExecStart=/usr/local/bin/strata-service
Restart=on-failure
RestartSec=30
RestartPreventExitStatus=3
KillMode=mixed
TimeoutStopSec=150
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOS
systemctl enable -q --now strata
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
