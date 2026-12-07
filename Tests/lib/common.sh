#!/bin/bash
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  e2e_diagnostics
  exit 1
}

assert_eq() {
  if [ "$1" != "$2" ]; then
    fail "expected '$1' to equal '$2'"
  fi
}

assert_ne() {
  if [ "$1" = "$2" ]; then
    fail "expected '$1' to not equal '$2'"
  fi
}

assert_match() {
  if ! printf '%s' "$2" | grep -q -- "$1"; then
    fail "expected '$2' to match '$1'"
  fi
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    fail "missing required command: $1"
  fi
}

require_file() {
  if [ ! -x "$1" ]; then
    fail "missing required executable: $1"
  fi
}

mktemp_dir() {
  mktemp -d
}

cleanup_dir() {
  local dir="$1"
  rm -rf "$dir"
}

register_e2e_artifacts() {
  local config="${1:-}"
  local log="${2:-}"
  if [ -n "$config" ]; then
    export SAND_E2E_CONFIG="$config"
  fi
  if [ -n "$log" ]; then
    export SAND_E2E_LOG="$log"
  fi
}

cleanup_runner() {
  local pid="${1:-}"
  local runner="${2:-}"
  local config="${3:-}"
  local workdir="${4:-}"
  local timeout="${5:-180}"
  if [ -n "$pid" ]; then
    stop_process "$pid" TERM 60 || true
  fi
  if [ -n "$config" ]; then
    "$SAND_BIN" destroy --config "$config" >/dev/null 2>&1 || true
  fi
  if [ -n "$runner" ]; then
    wait_for_vm_stopped_or_absent "$runner" "$timeout" || true
  fi
  if [ -n "$workdir" ]; then
    cleanup_dir "$workdir"
  fi
}

e2e_diagnostics() {
  if [ "${SAND_E2E_DIAG:-1}" = "0" ]; then
    return 0
  fi
  set +e
  printf '\n---- e2e diagnostics ----\n' >&2
  if command -v tart >/dev/null 2>&1; then
    printf '[tart list]\n' >&2
    tart list --format json >&2
  fi
  if [ -n "${SAND_E2E_LOG:-}" ] && [ -f "$SAND_E2E_LOG" ]; then
    printf '[sand log tail]\n' >&2
    tail -n 200 "$SAND_E2E_LOG" >&2
  fi
  if [ -n "${SAND_E2E_CONFIG:-}" ] && [ -f "$SAND_E2E_CONFIG" ]; then
    printf '[config]\n' >&2
    cat "$SAND_E2E_CONFIG" >&2
  fi
  printf '%s\n' '---- end diagnostics ----' >&2
  set -e
}

init_defaults() {
  export SAND_E2E_IMAGE="${SAND_E2E_IMAGE:-ghcr.io/cirruslabs/ubuntu:latest}"
  export SAND_E2E_TIMEOUT_SEC="${SAND_E2E_TIMEOUT_SEC:-900}"
  export SAND_E2E_SSH_USER="${SAND_E2E_SSH_USER:-admin}"
  export SAND_E2E_SSH_PASSWORD="${SAND_E2E_SSH_PASSWORD:-admin}"
  export SAND_E2E_SSH_PORT="${SAND_E2E_SSH_PORT:-22}"
  export SAND_E2E_RUNNER_PREFIX="${SAND_E2E_RUNNER_PREFIX:-sand-e2e}"
}

ensure_e2e_deps() {
  require_file "$SAND_BIN"
  require_cmd tart
  require_cmd ssh
  require_cmd python3
}

unique_runner_name() {
  local suffix
  suffix=$(date +%s)
  printf '%s-%s-%s\n' "$SAND_E2E_RUNNER_PREFIX" "$$" "$suffix"
}

write_config() {
  local path="$1"
  local runner_name="$2"
  register_e2e_artifacts "$path"
  cat >"$path" <<EOF_CONFIG
runnerTypes:
  - name: ${runner_name}-vm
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
    healthCheck:
      command: "true"
      interval: 5
      delay: 5
script:
  - name: ${runner_name}
    runnerType: ${runner_name}-vm
    run: |
      echo "e2e provision"
      sleep 2
EOF_CONFIG
}

tart_vm_state() {
  local name="$1"
  python3 - "$name" <<'PY'
import json
import subprocess
import sys
name = sys.argv[1]
output = subprocess.check_output(["tart", "list", "--format", "json"], text=True)
for entry in json.loads(output):
    if entry.get("Name") == name:
        running = entry.get("Running")
        if running is True:
            print("running")
        else:
            print("stopped")
        raise SystemExit(0)
print("missing")
PY
}

wait_for_vm_absent() {
  local name="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  while true; do
    local state
    state=$(tart_vm_state "$name")
    if [ "$state" = "missing" ]; then
      return 0
    fi
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      fail "timed out waiting for VM $name to disappear"
    fi
    sleep 5
  done
}

wait_for_vm_stopped_or_absent() {
  local name="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  while true; do
    local state
    state=$(tart_vm_state "$name")
    if [ "$state" = "missing" ] || [ "$state" = "stopped" ]; then
      return 0
    fi
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      fail "timed out waiting for VM $name to stop or disappear"
    fi
    sleep 5
  done
}

wait_for_vm_running() {
  local name="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  while true; do
    local state
    state=$(tart_vm_state "$name")
    if [ "$state" = "running" ]; then
      return 0
    fi
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      fail "timed out waiting for VM $name to be running"
    fi
    sleep 5
  done
}

wait_for_vm_restarted() {
  local name="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  local seen_running=1
  local seen_missing=0
  while true; do
    local state
    state=$(tart_vm_state "$name")
    case "$state" in
      running)
        if [ "$seen_missing" -eq 1 ]; then
          return 0
        fi
        seen_running=1
        ;;
      stopped|missing)
        if [ "$seen_running" -eq 1 ]; then
          seen_missing=1
        fi
        ;;
    esac
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      fail "timed out waiting for VM $name to restart"
    fi
    sleep 1
  done
}

run_with_timeout() {
  local timeout="$1"
  shift
  if [ "$1" = "$SAND_BIN" ] && [ "${2:-}" = "run" ]; then
    require_no_stop_request
  fi
  "$@" &
  local pid=$!
  local start
  start=$(date +%s)
  while kill -0 "$pid" >/dev/null 2>&1; do
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      kill -TERM "$pid" >/dev/null 2>&1 || true
      sleep 2
      kill -KILL "$pid" >/dev/null 2>&1 || true
      wait "$pid" >/dev/null 2>&1 || true
      fail "timed out running: $*"
    fi
    sleep 2
  done
  local status=0
  wait "$pid" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "exited with $status: $*"
  fi
}

# sand turns password login off in every VM whose Tart guest agent answers (vm.ssh.verify: auto), so the cases read
# the guest through that agent. The limit keeps one call from outlasting a case's own wait.
guest_exec() {
  local name="$1"
  local command="$2"
  python3 - "$name" "$command" <<'PY'
import subprocess
import sys
try:
    result = subprocess.run(
        ["tart", "exec", sys.argv[1], "/bin/sh", "-c", sys.argv[2]],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        timeout=30,
    )
except subprocess.TimeoutExpired:
    raise SystemExit(124)
sys.stdout.write(result.stdout.decode(errors="replace"))
raise SystemExit(result.returncode)
PY
}

wait_for_vm_file() {
  local name="$1"
  local path="$2"
  local timeout="$3"
  local start
  start=$(date +%s)
  while true; do
    if guest_exec "$name" "test -f $path" >/dev/null 2>&1; then
      return 0
    fi
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      fail "timed out waiting for $path in VM $name"
    fi
    sleep 2
  done
}

wait_for_log_line() {
  local pattern="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  until grep -q -- "$pattern" "$SAND_E2E_LOG"; do
    if [ $(($(date +%s) - start)) -ge "$timeout" ]; then
      fail "timed out waiting for '$pattern' in $SAND_E2E_LOG"
    fi
    sleep 1
  done
}

stop_request_path() {
  printf '%s/.local/state/sand/drain-to-stop\n' "${CFFIXED_USER_HOME:-$HOME}"
}

# A sand run without a terminal keeps its drain-to-stop request, and every sand run the cases start drains at once
# while it is there.
require_no_stop_request() {
  local request
  request=$(stop_request_path)
  if [ -e "$request" ]; then
    fail "$request is there, so sand would drain to a stop at once; delete it once no sand service needs it"
  fi
}

# Only the request of the given sand, so that a sand service's own request stays.
remove_stop_request() {
  local pid="$1"
  local request
  request=$(stop_request_path)
  if [ -z "$pid" ] || ! grep -q " to pid ${pid} at " "$request" 2>/dev/null; then
    return 1
  fi
  rm -f "$request"
}

start_sand_run() {
  local config="$1"
  local log="$2"
  shift 2
  require_no_stop_request
  register_e2e_artifacts "$config" "$log"
  export SAND_E2E_LOG="$log"
  export SAND_E2E_CONFIG="$config"
  : >"$log"
  SAND_LOG_FILE="$log" "$SAND_BIN" run --config "$config" "$@" >"$log" 2>&1 &
  sand_pid=$!
}

wait_for_process_exit() {
  local pid="$1"
  local timeout="$2"
  local start
  start=$(date +%s)
  while kill -0 "$pid" >/dev/null 2>&1; do
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      fail "timed out waiting for process $pid to exit"
    fi
    sleep 1
  done
  wait "$pid" >/dev/null 2>&1
}

stop_process() {
  local pid="$1"
  local signal="${2:-TERM}"
  local timeout="${3:-60}"
  if kill -0 "$pid" >/dev/null 2>&1; then
    kill "-$signal" "$pid" >/dev/null 2>&1 || true
  fi
  local start
  start=$(date +%s)
  while kill -0 "$pid" >/dev/null 2>&1; do
    local now
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then
      kill -KILL "$pid" >/dev/null 2>&1 || true
      break
    fi
    sleep 1
  done
  wait "$pid" >/dev/null 2>&1 || true
}
