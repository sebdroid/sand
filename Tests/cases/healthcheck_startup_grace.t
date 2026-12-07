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
      date +%s%N > /tmp/e2e_boot_id
    healthCheck:
      command: "test -f /tmp/e2e_health_ok"
      interval: 5
      delay: 1
script:
  - name: ${runner}
    runnerType: ${runner}-vm
    run: |
      sleep 3
      touch /tmp/e2e_health_ok
      sleep 20
EOF_CONFIG

cleanup() {
  cleanup_runner "${sand_pid:-}" "${runner}-1" "$config" "$workdir"
}
trap cleanup EXIT

register_e2e_artifacts "$config" "$log"
start_sand_run "$config" "$log"

wait_for_vm_running "${runner}-1" 180
wait_for_vm_file "${runner}-1" /tmp/e2e_boot_id 120
boot_id=""
for _ in 1 2 3 4 5; do
  boot_id=$(guest_exec "${runner}-1" "cat /tmp/e2e_boot_id" 2>/dev/null || true)
  if [ -n "$boot_id" ]; then
    break
  fi
  sleep 2
done
if [ -z "$boot_id" ]; then
  fail "failed to read initial boot id"
fi

wait_for_vm_file "${runner}-1" /tmp/e2e_health_ok 60
sleep 8

boot_id_after=""
for _ in 1 2 3 4 5; do
  boot_id_after=$(guest_exec "${runner}-1" "cat /tmp/e2e_boot_id" 2>/dev/null || true)
  if [ -n "$boot_id_after" ]; then
    break
  fi
  sleep 2
done
if [ -z "$boot_id_after" ]; then
  fail "failed to read boot id after healthcheck"
fi
if [ "$boot_id_after" != "$boot_id" ]; then
  fail "VM restarted during startup grace window"
fi

stop_process "$sand_pid" TERM 60
wait_for_vm_stopped_or_absent "${runner}-1" 180
