#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
trap 'cleanup_dir "$workdir"' EXIT

cat >"$workdir/sand.yml" <<'EOF_CONFIG'
script: []
EOF_CONFIG

set +e
output=$(cd "$workdir" && "$SAND_BIN" doctor 2>&1)
status=$?
set -e

assert_eq 1 "$status"

assert_match "sand doctor found issues" "$output"
assert_match "the config serves nothing" "$output"

cat >"$workdir/sand.yml" <<'EOF_CONFIG'
runners: []
EOF_CONFIG

set +e
output=$(cd "$workdir" && "$SAND_BIN" doctor 2>&1)
status=$?
set -e

assert_eq 1 "$status"
assert_match "runners is no longer read" "$output"
