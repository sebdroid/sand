#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
runner=$(unique_runner_name)
config="$workdir/config.yml"
log="$workdir/sand.log"

cat >"$config" <<EOF_CONFIG
runnerTypes:
  - name: ${runner}-vm
    stopAfter: 1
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
    preRun: |
      echo "e2e preRun ${runner}"
      touch /tmp/e2e_pre
    postRun: |
      echo "e2e postRun ${runner}"
      touch /tmp/e2e_post
      sleep 20
    healthCheck:
      command: "true"
      interval: 5
      delay: 2
script:
  - name: ${runner}
    runnerType: ${runner}-vm
    run: |
      echo "e2e provision ${runner}"
      touch /tmp/e2e_provision
      sleep 5
EOF_CONFIG

cleanup() {
  cleanup_runner "${sand_pid:-}" "${runner}-1" "$config" "$workdir"
}
trap cleanup EXIT

register_e2e_artifacts "$config" "$log"
start_sand_run "$config" "$log"

wait_for_vm_running "${runner}-1" 180

wait_for_vm_file "${runner}-1" /tmp/e2e_pre 120
wait_for_vm_file "${runner}-1" /tmp/e2e_provision 120
wait_for_vm_file "${runner}-1" /tmp/e2e_post 180

status=0
wait_for_process_exit "$sand_pid" "$SAND_E2E_TIMEOUT_SEC" || status=$?
assert_eq "$status" 0
wait_for_vm_stopped_or_absent "${runner}-1" 180
