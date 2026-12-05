#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

missing_path="/tmp/sand-missing-$$.yml"

set +e
output=$("$SAND_BIN" validate --config "$missing_path" 2>&1)
status=$?
set -e

assert_eq 1 "$status"
assert_eq "Error: config file not found: $missing_path" "$output"
