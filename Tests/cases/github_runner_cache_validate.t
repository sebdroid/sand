#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
trap 'cleanup_dir "$workdir"' EXIT

runner=$(unique_runner_name)
key_file="$workdir/key.pem"
cache_dir="$workdir/runner-cache"
config="$workdir/config.yml"

printf 'key' >"$key_file"
chmod 600 "$key_file"
mkdir -p "$cache_dir"

cat >"$config" <<EOF_CONFIG
host:
  caches:
    runner: ${cache_dir}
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
  - appId: 1
    privateKeyPath: ${key_file}
    organizations: [acme]
EOF_CONFIG

output=$("$SAND_BIN" validate --config "$config")
assert_match "Runner cache: ${cache_dir}" "$output"
assert_eq "0" "$(printf '%s\n' "$output" | grep -c -E '^- \[(warning|error)\]')"
