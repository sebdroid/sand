#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
runner=$(unique_runner_name)
config="$workdir/config.yml"
log="$workdir/sand.log"
register_e2e_artifacts "$config" "$log"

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
    healthCheck:
      command: "true"
      interval: 5
      delay: 1
script:
  - name: ${runner}
    runnerType: ${runner}-vm
    run: |
      echo "e2e log file ${runner}"
      sleep 2
EOF_CONFIG

cleanup() {
  cleanup_runner "" "${runner}-1" "$config" "$workdir"
}
trap cleanup EXIT

run_with_timeout "$SAND_E2E_TIMEOUT_SEC" "$SAND_BIN" run --config "$config" --log-file "$log"

if [ ! -s "$log" ]; then
  fail "log file not created"
fi

if ! grep -q "host.${runner}-1.*boot VM" "$log"; then
  fail "log file missing boot entry"
fi
