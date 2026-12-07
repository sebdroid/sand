#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
runner=$(unique_runner_name)
config="$workdir/config.yml"
log="$workdir/sand.log"
write_config "$config" "$runner"
register_e2e_artifacts "$config" "$log"

cleanup() {
  cleanup_runner "" "${runner}-1" "$config" "$workdir"
}
trap cleanup EXIT

# A VM left behind by a crash or a failed clone must not block the runner.
tart clone "$SAND_E2E_IMAGE" "${runner}-1"

run_with_timeout "$SAND_E2E_TIMEOUT_SEC" "$SAND_BIN" run --config "$config" --log-file "$log"
if ! grep -q "deleted leftover VM ${runner}-1" "$log"; then
  fail "sand did not delete the leftover VM ${runner}-1"
fi
if ! grep -q "host.${runner}-1.*boot VM" "$log"; then
  fail "sand did not boot a new VM ${runner}-1"
fi
wait_for_vm_stopped_or_absent "${runner}-1" 180
