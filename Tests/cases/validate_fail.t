#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
trap 'cleanup_dir "$workdir"' EXIT

config="$workdir/bad.yml"
cat >"$config" <<'EOF_CONFIG'
runners:
  - name: ""
    vm:
      source:
        type: oci
    provisioner:
      type: script
      config:
        run: ""
EOF_CONFIG

set +e
"$SAND_BIN" validate --config "$config"
status=$?
set -e
assert_eq 1 "$status"
