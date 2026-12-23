#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2023-2025 Zextras <https://www.zextras.com>
#
# SPDX-License-Identifier: AGPL-3.0-only

PENDING_SETUPS_DIR="/etc/zextras/pending-setups.d/"
PERFORMED_SETUPS_DIR="/etc/zextras/pending-setups.d/done/"
SETUP_CONSUL_TOKEN="${SETUP_CONSUL_TOKEN:-}"
LOG_PATH="/var/log/pending-setups"
NUMBER_OF_LOGS_TO_KEEP=100
CURRENT_LOG_DATE="$(date --iso-8601=ns)"

repeated_char() {
  printf "%$1s" | tr " " "$2"
}

check_root() {
  if [[ "$(whoami)" != "root" ]]; then
    echo "Please run as root"
    exit 1
  fi
}

check_token() {
  if [[ "${SETUP_CONSUL_TOKEN}" == "" ]]; then
    echo -n "Insert the cluster credential password: "
    SETUP_CONSUL_TOKEN=$(service-discover bootstrap-token --setup)
    EXIT_CODE="$?"
    if [[ "${EXIT_CODE}" != "0" ]]; then
      echo "Cannot access to bootstrap token"
      exit 1
    fi
    echo ""
  fi
}

check_folder() {
  if [[ ! -d "${PENDING_SETUPS_DIR}" ]] || [[ ! -r "${PENDING_SETUPS_DIR}" ]]; then
    echo "Cannot list directory ${PENDING_SETUPS_DIR}"
    exit 1
  fi
}

# Sidecars skip start while their service-discover token is missing
# (ConditionPathExists) and are not retried. Start the target again once the
# selected setups have run: it starts only inactive sidecars, on this node.
# Never between two setups: it would start sidecars whose setup has not
# registered them yet and exhaust their start limit before their own setup
# restarts them (CO-4798).
start_sidecars() {
  if [[ -d /run/systemd/system ]] && systemctl cat service-discover.target >/dev/null 2>&1; then
    systemctl start --no-block service-discover.target || true
  fi
}

# Consul exits on an invalid hcl, and systemd only retries it every 15 seconds:
# start it again and wait for a leader, or the first setup cannot reach it.
restart_stopped_consul() {
  [[ -d /run/systemd/system ]] || return 0
  systemctl is-active --quiet service-discover.service && return 0
  echo "Consul is not running, restarting service-discover.service"
  if systemctl restart service-discover.service; then
    local deadline=$((SECONDS + 60))
    while ((SECONDS < deadline)); do
      CONSUL_HTTP_TOKEN="${SETUP_CONSUL_TOKEN}" timeout 5 consul operator raft list-peers >/dev/null 2>&1 && return 0
      sleep 1
    done
  fi
  echo "Consul is not available, no setup was run. Check: journalctl -u service-discover.service"
  exit 1
}

# Packages that moved from a packaged hcl to a template lose the hcl on upgrade
# until their own setup renders it again. Every consul reload run by an earlier
# setup then drops their registration and reassigns the sidecar ports, while
# their old envoy still holds its port: another sidecar cannot bind it (CO-5090).
# Render the missing ones up front, as each setup does, so the registrations
# and ports stay as they were. Existing files are left to their setups.
# Some need more than their env file (CO-5131):
# - carbonio-docs-editor's $METADATA_ placeholders are filled in by its own
#   generator, which keeps the service_id while Consul has the registration.
# - templates reading the Consul KV need a token and LOCAL_IP. `key` blocks until
#   the key exists: on a first install, leave those to the setup that writes it.
render_missing_hcl() {
  local hcl_dir=/etc/zextras/service-discover
  local docs_editor_hcl="${hcl_dir}/carbonio-docs-editor.hcl"
  local template service hcl local_ip
  command -v consul-template >/dev/null 2>&1 || return 0
  # pending-setups 1.0.26-1.0.28 left this file invalid: every reload fails
  # shellcheck disable=SC2016
  if grep -qsF '$METADATA_KEY' "${docs_editor_hcl}"; then
    rm -f "${docs_editor_hcl}"
    echo "Removed invalid ${docs_editor_hcl}"
    restart_stopped_consul
  fi
  local_ip=$(hostname -I | tr -s ' ' '\n' | head -n 1)
  for template in "${hcl_dir}"/templates/*-template.hcl; do
    [[ -f "${template}" ]] || continue
    service=$(basename "${template}" -template.hcl)
    hcl="${hcl_dir}/${service}.hcl"
    [[ -e "${hcl}" ]] && continue
    if grep -q '(key ' "${template}" &&
      ! CONSUL_HTTP_TOKEN="${SETUP_CONSUL_TOKEN}" timeout 5 consul kv get "carbonio-videoserver/meta/${local_ip}/service_id" >/dev/null 2>&1; then
      continue
    fi
    if render_hcl "${service}" "${template}" "${hcl}" "${local_ip}" >/dev/null; then
      echo "Rendered missing ${hcl}"
    else
      echo "Cannot render ${hcl}; its setup will retry"
    fi
  done
}

# The token goes through stdin, to keep it out of the process list
render_hcl() {
  # shellcheck disable=SC2016
  if grep -q '\$METADATA_' "$2"; then
    timeout 30 python3 /usr/lib/carbonio-docs-routes-generator.py add -s "$1" -p service_id -d /etc/carbonio/docs-editor/service-discover/
  else
    env -i PATH=/usr/bin:/bin LOCAL_IP="$4" bash -c 'set -a; read -r CONSUL_HTTP_TOKEN; [ -r "$1" ] && . "$1"; exec timeout -s INT 30 consul-template -once -template "$2:$3"' _ \
      "/etc/zextras/service-discover/$1.env" "$2" "$3" <<<"${SETUP_CONSUL_TOKEN}"
  fi
}

execute_script() {
  SCRIPT="${1}"
  repeated_char 80 "-"
  echo
  echo "Executing ${SCRIPT}"
  # limit visibility of secret token as much as possible
  export SETUP_CONSUL_TOKEN
  bash "${SCRIPT}"
  EXIT_CODE="$?"
  export -n SETUP_CONSUL_TOKEN

  if [[ "${EXIT_CODE}" == "0" ]]; then
    local script_basename
    script_basename=$(basename "${SCRIPT}")
    echo "Setup successful, moving $script_basename to ${PERFORMED_SETUPS_DIR}"
    mv "${SCRIPT}" "${PERFORMED_SETUPS_DIR}"
    repeated_char 80 "-"
  else
    echo "Setup script failed, keeping it"
    repeated_char 80 "-"
    exit 1
  fi
}

interactive_menu() {
  local invalid_selection
  invalid_selection=false
  check_root
  check_token
  check_folder
  render_missing_hcl

  local input
  input="${1}"

  while :; do
    SETUPS=()

    while IFS= read -r -d '' LINE; do
      SETUPS+=("${LINE}")
    done < <(find "${PENDING_SETUPS_DIR}" -maxdepth 1 -type f -name "*.sh" -print0 | sort -zV)

    LEN=${#SETUPS[@]}

    if [[ "${LEN}" == "0" ]]; then
      echo "There are no pending-setups to run. Exiting!"
      exit 0
    fi

    if [[ -z "${input}" ]]; then
      echo
      echo "You have $LEN pending setups to run"
      for ((i = 0; i < LEN; i++)); do
        SETUP="${SETUPS[${i}]}"
        NAME=$(basename "${SETUP}")
        echo "${i}) ${NAME}"
      done
      echo
      echo "a) execute all"
      echo "q) quit"
      echo
      echo "Please input your selection:"
      echo -n "> "
      read -r input
    fi

    shopt -s extglob

    case "${input}" in
    "a" | "all")
      echo
      echo "Executing all setup scripts..."
      echo
      for ((i = 0; i < LEN; i++)); do
        execute_script "${SETUPS[${i}]}"
        echo
      done
      start_sidecars
      ;;
    "q")
      exit 0
      ;;
    [0-9]*)
      if [[ ${input} -lt ${LEN} ]]; then
        echo
        execute_script "${SETUPS[${input}]}"
        start_sidecars
        echo
        break
      else
        echo
        echo "Invalid selection, please try again..."
        invalid_selection=true
        echo
        break
      fi
      ;;
    *)
      echo
      echo "Invalid selection, please try again..."
      echo
      break
      ;;
    esac
    echo
  done

  if [ $invalid_selection = true ] || [ "$LEN" -gt 0 ]; then
    interactive_menu
  fi
}

usage() {
  echo "Keep track of needed setups for Zextras products"
  echo "Without arguments it will show an interactive menu"
  echo
  echo "Optional arguments"
  echo "  --execute-all or -a  process all the scripts under ${PENDING_SETUPS_DIR}"
  echo "                       (doesn't require user interactivity)"
  echo "  --help or -h         show this help message"
}

check_and_rotate() {
  local number_of_logs
  number_of_logs="$(find "${LOG_PATH}" -type f -iname "*.log" 2> /dev/null | wc -l)"

  if [[ ${number_of_logs} -gt ${NUMBER_OF_LOGS_TO_KEEP} ]]
  then
    local number_of_files_to_delete

    number_of_files_to_delete=$((number_of_logs - NUMBER_OF_LOGS_TO_KEEP))
    find "${LOG_PATH}" -type f -iname "*.log" 2> /dev/null | sort | head -n"${number_of_files_to_delete}" | xargs rm
  fi
}

process_args() {
  case "${1}" in
  --help | -h) usage ;;
  --execute-all | -a) interactive_menu all ;;
  *) interactive_menu ;;
  esac
}

(check_and_rotate && process_args "$@") 2>&1 | tee -a "${LOG_PATH}/${CURRENT_LOG_DATE}.log"
# Exit with the setups' status, not tee's: a failed setup must fail the caller.
exit "${PIPESTATUS[0]}"
