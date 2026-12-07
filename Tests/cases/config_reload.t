#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
runner=$(unique_runner_name)
config="$workdir/config.yml"
log="$workdir/sand.log"

# The script entry's command is the job: it marks which config booted the VM and runs for a while, so the reload
# has a running job to wait for.
write_reload_config() {
  local marker="$1"
  cat >"$config.tmp" <<EOF_CONFIG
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
      echo "${marker}" > /tmp/e2e_reload_marker
      sleep 45
EOF_CONFIG
  mv "$config.tmp" "$config"
}

wait_for_log_line() {
  local pattern="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  until grep -q -- "$pattern" "$log"; do
    if [ $(($(date +%s) - start)) -ge "$timeout" ]; then
      fail "timed out waiting for '$pattern' in $log"
    fi
    sleep 1
  done
}

line_number() {
  grep -n -- "$1" "$log" | head -1 | cut -d: -f1
}

cleanup() {
  cleanup_runner "${sand_pid:-}" "${runner}-1" "$config" "$workdir"
}
trap cleanup EXIT

write_reload_config first
register_e2e_artifacts "$config" "$log"
start_sand_run "$config" "$log" --watch-config
pid_before=$sand_pid

wait_for_vm_running "${runner}-1" 180
ip=$(vm_ip "${runner}-1")
wait_for_vm_file "$ip" /tmp/e2e_reload_marker 120
assert_eq "$(ssh_exec "$ip" "cat /tmp/e2e_reload_marker" 2>/dev/null || true)" "first"

write_reload_config second
wait_for_log_line "draining for reload" 30
wait_for_log_line "started by a reload" 180

# The new image runs in the same process.
if ! kill -0 "$pid_before" >/dev/null 2>&1; then
  fail "sand $pid_before is no longer running after the reload"
fi

# The running job finished before sand restarted.
drained=$(line_number "draining for reload")
finished=$(grep -n -- "script provisioner finished" "$log" | cut -d: -f1 | awk -v after="$drained" '$1 > after { print; exit }')
restarted=$(line_number "reload: no job is running")
if [ -z "$finished" ] || [ -z "$restarted" ] || [ "$finished" -gt "$restarted" ]; then
  fail "the job did not finish before the restart"
fi

wait_for_vm_running "${runner}-1" 180
ip=$(vm_ip "${runner}-1")
wait_for_vm_file "$ip" /tmp/e2e_reload_marker 120
assert_eq "$(ssh_exec "$ip" "cat /tmp/e2e_reload_marker" 2>/dev/null || true)" "second"

stop_process "$sand_pid" TERM 60
wait_for_vm_stopped_or_absent "${runner}-1" 180
