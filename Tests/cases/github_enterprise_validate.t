#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
trap 'cleanup_dir "$workdir"' EXIT

runner=$(unique_runner_name)
key_file="$workdir/key.pem"
config="$workdir/config.yml"

printf 'key' >"$key_file"
chmod 600 "$key_file"

cat >"$config" <<EOF_CONFIG
runnerTypes:
  - name: ${runner}
    vm:
      source:
        type: oci
        image: ${SAND_E2E_IMAGE}
      guest: linux
      hardware: { ramGb: 2 }
    maxRunners: 1
github:
  - serverUrl: https://ghes.example.com
    appId: 1
    privateKeyPath: ${key_file}
    organizations: [acme]
EOF_CONFIG

output=$("$SAND_BIN" validate --config "$config")
assert_match "is valid" "$output"
assert_match "ghes.example.com  https://ghes.example.com, app 1" "$output"
assert_eq "0" "$(printf '%s\n' "$output" | grep -c -E '^- \[(warning|error)\]')"
