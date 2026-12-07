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
      interval: 2
      delay: 1
script:
  - name: ${runner}
    runnerType: ${runner}-vm
    run: |
      echo "e2e crash provision ${runner}"
      sleep 60
EOF_CONFIG

cleanup() {
  cleanup_runner "${sand_pid:-}" "${runner}-1" "$config" "$workdir"
}
trap cleanup EXIT

register_e2e_artifacts "$config" "$log"
start_sand_run "$config" "$log"

wait_for_vm_running "${runner}-1" 180

tart stop "${runner}-1" >/dev/null || fail "tart stop ${runner}-1 failed"
wait_for_vm_restarted "${runner}-1" 180

stop_process "$sand_pid" TERM 60
wait_for_vm_stopped_or_absent "${runner}-1" 180
