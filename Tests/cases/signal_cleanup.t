#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
log="$workdir/sand.log"

cleanup() {
  cleanup_runner "${sand_pid:-}" "" "${config:-}" "$workdir"
  remove_stop_request "${sand_pid:-}" || true
}
trap cleanup EXIT

start_signal_case() {
  local runner="$1"
  local config_path="$2"

  cat >"$config_path" <<EOF_CONFIG
runnerTypes:
  - name: ${runner}-vm
    vm:
      source:
        type: oci
        image: ${SAND_E2E_IMAGE}
        refresh: never
      ssh:
        user: ${SAND_E2E_SSH_USER}
        password: ${SAND_E2E_SSH_PASSWORD}
        port: ${SAND_E2E_SSH_PORT}
      run:
        noGraphics: true
    healthCheck:
      command: "true"
      interval: 5
      delay: 1
script:
  - name: ${runner}
    runnerType: ${runner}-vm
    run: |
      echo "e2e signal provision ${runner}"
      sleep 60
EOF_CONFIG

  register_e2e_artifacts "$config_path" "$log"
  start_sand_run "$config_path" "$log"
  wait_for_vm_running "${runner}-1" 180
}

# The cases start sand without a terminal, so the first SIGINT drains to a stop and sand then waits for another signal.
runner_int=$(unique_runner_name)
config="$workdir/config-int.yml"
start_signal_case "$runner_int" "$config"
kill -INT "$sand_pid"
wait_for_log_line "drain to stop: done; the VMs are stopped; waiting to be stopped" 180
wait_for_vm_stopped_or_absent "${runner_int}-1" 180
kill -INT "$sand_pid"
status=0
wait_for_process_exit "$sand_pid" 60 || status=$?
assert_eq "$status" 0
remove_stop_request "$sand_pid" || fail "sand $sand_pid kept no drain-to-stop request"

runner_term=$(unique_runner_name)
config="$workdir/config-term.yml"
start_signal_case "$runner_term" "$config"
wait_for_log_line "e2e signal provision ${runner_term}" 180
sleep 2
kill -TERM "$sand_pid"
status=0
wait_for_process_exit "$sand_pid" 60 || status=$?
assert_eq "$status" 143
wait_for_vm_stopped_or_absent "${runner_term}-1" 180
