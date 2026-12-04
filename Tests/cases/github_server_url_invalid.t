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
runners:
  - name: ${runner}
    vm:
      source:
        type: oci
        image: ${SAND_E2E_IMAGE}
    provisioner:
      type: github
      config:
        serverUrl: https://ghes.example.com/acme
        appId: 1
        organization: acme
        privateKeyPath: ${key_file}
        runnerName: ${runner}
EOF_CONFIG

if output=$("$SAND_BIN" validate --config "$config" 2>&1); then
  fail "expected validate to fail with a serverUrl that contains a path"
fi
assert_match "provisioner.config.serverUrl must be the root of the instance without a path (got '/acme')" "$output"
