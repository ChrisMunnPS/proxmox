#!/usr/bin/env bash

# Copyright (c) 2021-2026 tteck
# Author: tteck (tteckster)
# License: MIT
# https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE

function header_info() {
  clear 2>/dev/null || printf '\033[H\033[2J\033[3J'
  cat <<"EOF"
   __  __          __      __          __   _  ________
  / / / /___  ____/ /___ _/ /____     / /  | |/ / ____/
 / / / / __ \/ __  / __ `/ __/ _ \   / /   |   / /
/ /_/ / /_/ / /_/ / /_/ / /_/  __/  / /___/   / /___
\____/ .___/\__,_/\__,_/\__/\___/  /_____/_/|_\____/
    /_/

EOF
}

set -eEuo pipefail
YW=$(echo "\033[33m")
BL=$(echo "\033[36m")
RD=$(echo "\033[01;31m")
CM='\xE2\x9C\x94\033'
GN=$(echo "\033[1;92m")
CL=$(echo "\033[m")

NON_INTERACTIVE=false
SKIP_STOPPED=""
EXCLUDED_IDS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cron|--non-interactive)
      NON_INTERACTIVE=true
      shift
      ;;
    --skip-stopped)
      SKIP_STOPPED="yes"
      shift
      ;;
    --exclude)
      if [[ -z "${2:-}" ]]; then
        echo "Error: --exclude requires a comma- or space-separated list of CT IDs." >&2
        exit 1
      fi
      for id in ${2//,/ }; do
        [[ -n "$id" ]] && EXCLUDED_IDS+=("$id")
      done
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--cron|--non-interactive] [--skip-stopped] [--exclude 101,102]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

# Telemetry
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/api/api.func") 2>/dev/null || true
declare -f init_tool_telemetry &>/dev/null && init_tool_telemetry "update-lxcs" "pve"

if ! $NON_INTERACTIVE; then
  header_info
  echo "Loading..."
  if ! whiptail --backtitle "Proxmox VE Helper Scripts" --title "Proxmox VE LXC Updater" --yesno "This Will Update LXC Containers. Proceed?" 10 58; then
    echo "Cancelled."
    exit 0
  fi

  if [[ -z "$SKIP_STOPPED" ]]; then
    if whiptail --backtitle "Proxmox VE Helper Scripts" --title "Skip Not-Running Containers" --yesno "Do you want to skip containers that are not currently running?" 10 58; then
      SKIP_STOPPED="yes"
    else
      SKIP_STOPPED="no"
    fi
  fi

  NODE=$(hostname)
  mapfile -t CT_LIST < <(pct list | awk 'NR>1 {print $1, $2}')
  ALL_SKIP_MODE=false

  while true; do
    STATE="OFF"
    $ALL_SKIP_MODE && STATE="ON"

    EXCLUDE_MENU=("ALL" "Toggle skip all ON/OFF " "$STATE")
    MSG_MAX_LENGTH=28

    for entry in "${CT_LIST[@]}"; do
      TAG="${entry%% *}"
      ITEM="${entry#* }"
      OFFSET=2
      ((${#ITEM} + OFFSET > MSG_MAX_LENGTH)) && MSG_MAX_LENGTH=${#ITEM}+OFFSET
      EXCLUDE_MENU+=("$TAG" "$ITEM " "$STATE")
    done

    CHOICE_WIDTH=$((MSG_MAX_LENGTH + 25))
    ((CHOICE_WIDTH < 58)) && CHOICE_WIDTH=58

    set +e
    selected=$(whiptail \
      --backtitle "Proxmox VE Helper Scripts" \
      --title "Containers on $NODE" \
      --checklist "\nCheck containers to SKIP (blank = update all):\n" \
      18 "$CHOICE_WIDTH" 8 \
      "${EXCLUDE_MENU[@]}" \
      3>&1 1>&2 2>&3 | tr -d '"')
    wt_rc=$?
    set -e

    if [ "$wt_rc" -ne 0 ]; then
      echo "Cancelled."
      exit 0
    fi

    if [[ " $selected " == *" ALL "* ]]; then
      if $ALL_SKIP_MODE; then
        ALL_SKIP_MODE=false
      else
        ALL_SKIP_MODE=true
      fi
      continue
    fi

    EXCLUDED_IDS=()
    for id in $selected; do
      [[ -n "$id" ]] && EXCLUDED_IDS+=("$id")
    done
    break
  done
else
  [[ -z "$SKIP_STOPPED" ]] && SKIP_STOPPED="no"
fi

# The failing containers' output, for the user and for the telemetry trace.
RUN_LOG="/tmp/update-lxcs-$(date +%Y%m%d_%H%M%S).log"
SILENT_LOGFILE="$RUN_LOG"
UPDATE_OUTPUT=$(mktemp)

cleanup() {
  rm -f "$UPDATE_OUTPUT"
}
trap cleanup EXIT

is_excluded() {
  local target="$1"
  for id in "${EXCLUDED_IDS[@]+"${EXCLUDED_IDS[@]}"}"; do
    [[ "$id" == "$target" ]] && return 0
  done
  return 1
}

function needs_reboot() {
  local container=$1
  local os
  os=$(pct config "$container" | awk '/^ostype/ {print $2}')
  local reboot_required_file="/var/run/reboot-required.pkgs"
  if pct exec "$container" -- [ -f "$reboot_required_file" ] 2>/dev/null; then
    if [[ "$os" == "ubuntu" || "$os" == "debian" ]]; then
      if pct exec "$container" -- [ -s "$reboot_required_file" ]; then
        return 0
      fi
    fi
  fi
  return 1
}

function update_container() {
  local container=$1
  local name os rc=0
  $NON_INTERACTIVE || header_info
  name=$(pct exec "$container" hostname 2>/dev/null || pct config "$container" | awk '/^hostname:/ {print $2}')
  os=$(pct config "$container" | awk '/^ostype/ {print $2}')

  if [[ "$os" == "ubuntu" || "$os" == "debian" || "$os" == "fedora" ]]; then
    disk_info=$(pct exec "$container" df /boot 2>/dev/null | awk 'NR==2{gsub("%","",$5); printf "%s %.1fG %.1fG %.1fG", $5, $3/1024/1024, $2/1024/1024, $4/1024/1024 }' || true)
    if [[ -n "$disk_info" ]]; then
      read -ra disk_info_array <<<"$disk_info"
      echo -e "${BL}[Info]${GN} Updating ${BL}$container${CL} : ${GN}$name${CL} - ${YW}Boot Disk: ${disk_info_array[0]}% full [${disk_info_array[1]}/${disk_info_array[2]} used, ${disk_info_array[3]} free]${CL}\n"
    else
      echo -e "${BL}[Info]${GN} Updating ${BL}$container${CL} : ${GN}$name${CL}\n"
    fi
  else
    echo -e "${BL}[Info]${GN} Updating ${BL}$container${CL} : ${GN}$name${CL} - ${YW}[No disk info for ${os}]${CL}\n"
  fi

  : >"$UPDATE_OUTPUT"
  set +e
  case "$os" in
  alpine)
    pct exec "$container" -- ash -c "apk -U upgrade" 2>&1 | tee "$UPDATE_OUTPUT"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && grep -qE "OK:.*0 MiB in 0 packages" "$UPDATE_OUTPUT"; then
      echo -e "${GN}[Info] Container $container ($name): System up to date${CL}"
    fi
    ;;
  archlinux)
    pct exec "$container" -- bash -c "pacman -Syyu --noconfirm" 2>&1 | tee "$UPDATE_OUTPUT"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && grep -q "there is nothing to do" "$UPDATE_OUTPUT"; then
      echo -e "${GN}[Info] Container $container ($name): System up to date${CL}"
    fi
    ;;
  fedora | rocky | centos | alma)
    pct exec "$container" -- bash -c "dnf -y upgrade" 2>&1 | tee "$UPDATE_OUTPUT"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && grep -q "Nothing to do." "$UPDATE_OUTPUT"; then
      echo -e "${GN}[Info] Container $container ($name): System up to date${CL}"
    fi
    ;;
  ubuntu | debian | devuan)
    pct exec "$container" -- bash -c "
      apt-get -qq update
      upgradable=\$(apt list --upgradable 2>/dev/null | grep -v '^Listing\.\.\.' || true)
      if [ -z \"\$upgradable\" ]; then
        echo '__SYSTEM_UP_TO_DATE__'
        exit 0
      fi
      printf '%s\n' \"\$upgradable\"
      DEBIAN_FRONTEND=noninteractive apt-get -yq dist-upgrade
      apt-get -yq autoremove
      apt-get -yq autoclean
      rm -rf /usr/lib/python3.*/EXTERNALLY-MANAGED
    " 2>&1 | tee "$UPDATE_OUTPUT"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && grep -q "__SYSTEM_UP_TO_DATE__" "$UPDATE_OUTPUT"; then
      echo -e "${GN}[Info] Container $container ($name): System up to date${CL}"
    fi
    ;;
  opensuse)
    pct exec "$container" -- bash -c "zypper -n ref && zypper -n dup" 2>&1 | tee "$UPDATE_OUTPUT"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && grep -q "Nothing to do." "$UPDATE_OUTPUT"; then
      echo -e "${GN}[Info] Container $container ($name): System up to date${CL}"
    fi
    ;;
  *)
    echo -e "${YW}[Warn] Unsupported OS '$os' in container $container${CL}"
    rc=1
    ;;
  esac
  set -e

  return "$rc"
}

# record_failure <ctid> <what> [output file] - adds the output's last error line
function record_failure() {
  local name reason=""
  name=$(pct config "$1" 2>/dev/null | awk '/^hostname:/ {print $2}' || true)
  if [[ -s "${3:-}" ]]; then
    reason=$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$3" | grep -E '^(E:|ERROR|Error|error)' | tail -n1 || true)
    [[ -n "$reason" ]] || reason=$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g' "$3" | grep -v '^[[:space:]]*$' | tail -n1 || true)
    { echo "CT $1${name:+ ($name)}: $2"; tail -n 20 "$3"; echo; } >>"$RUN_LOG"
  fi
  failed_containers+=("$1${name:+ ($name)}: $2${reason:+ - $reason}")
}

containers_needing_reboot=()
failed_containers=()
$NON_INTERACTIVE || header_info

for container in $(pct list | awk '{if(NR>1) print $1}'); do
  if is_excluded "$container"; then
    $NON_INTERACTIVE || header_info
    echo -e "${BL}[Info]${GN} Skipping ${BL}$container${CL}"
    $NON_INTERACTIVE || sleep 1
    continue
  fi

  if ! status=$(pct status "$container" 2>&1); then
    record_failure "$container" "pct status failed: $status"
    continue
  fi

  if [ "$SKIP_STOPPED" == "yes" ] && [ "$status" == "status: stopped" ]; then
    $NON_INTERACTIVE || header_info
    echo -e "${BL}[Info]${GN} Skipping ${BL}$container${CL}${GN} (not running)${CL}"
    $NON_INTERACTIVE || sleep 1
    continue
  fi

  template=$(pct config "$container" | grep -q "template:" && echo "true" || echo "false")
  was_stopped=false

  if [ "$template" == "false" ] && [ "$status" == "status: stopped" ]; then
    was_stopped=true
    echo -e "${BL}[Info]${GN} Starting${BL} $container ${CL} \n"
    if ! pct start "$container" >"$UPDATE_OUTPUT" 2>&1; then
      cat "$UPDATE_OUTPUT"
      record_failure "$container" "did not start" "$UPDATE_OUTPUT"
      continue
    fi
    echo -e "${BL}[Info]${GN} Waiting For${BL} $container${CL}${GN} To Start ${CL} \n"
    sleep 5
    status="status: running"
  fi

  if [ "$status" == "status: running" ]; then
    rc=0
    update_container "$container" || rc=$?
    [ "$rc" -eq 0 ] || record_failure "$container" "update exited with $rc" "$UPDATE_OUTPUT"

    if pct exec "$container" -- [ -e "/var/run/reboot-required" ] 2>/dev/null; then
      container_hostname=$(pct exec "$container" hostname 2>/dev/null || pct config "$container" | awk '/^hostname:/ {print $2}')
      containers_needing_reboot+=("$container ($container_hostname)")
    fi

    if pct exec "$container" -- [ -e "/usr/local/bin/patchmon-agent" ] 2>/dev/null; then
      echo -e "${BL}[Info]${GN} patchmon-agent found in ${BL} $container ${CL}, triggering report. \n"
      pct exec "$container" -- "/usr/local/bin/patchmon-agent" "report" || echo -e "${YW}[Warn]${CL} patchmon-agent report failed in $container\n"
    fi

    if $was_stopped; then
      echo -e "${BL}[Info]${GN} Shutting down${BL} $container ${CL} \n"
      pct shutdown "$container" &
    fi
  fi
done

wait
$NON_INTERACTIVE || header_info

if [ "${#failed_containers[@]}" -gt 0 ]; then
  echo -e "${RD}The update failed in these containers:${CL}"
  printf '%s\n' "${failed_containers[@]}"
  echo ""
  [ -s "$RUN_LOG" ] && echo -e "Their output: $RUN_LOG\n"
else
  echo -e "${GN}The process is complete, and the containers have been successfully updated.${CL}\n"
fi

if [ "${#containers_needing_reboot[@]}" -gt 0 ]; then
  echo -e "${RD}The following containers require a reboot:${CL}"
  for container_name in "${containers_needing_reboot[@]}"; do
    echo "$container_name"
  done
fi

echo ""

if [ "${#failed_containers[@]}" -gt 0 ]; then
  printf -v CS_ERROR_MSG '%s; ' "${failed_containers[@]}"
  CS_ERROR_MSG="Update failed in ${#failed_containers[@]} container(s): ${CS_ERROR_MSG%; }"
  codes=$(printf '%s\n' "${failed_containers[@]}" | sed -n 's/^[^:]*: update exited with \([0-9]*\).*/\1/p')
  if [[ -n "$codes" && $(wc -l <<<"$codes") -eq ${#failed_containers[@]} && $(sort -u <<<"$codes" | wc -l) -eq 1 ]]; then
    exit "$(head -n1 <<<"$codes")"
  fi
  exit 1
fi
