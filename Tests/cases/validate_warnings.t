#!/bin/bash
set -euo pipefail

source "$ROOT/Tests/lib/common.sh"

init_defaults
ensure_e2e_deps

workdir=$(mktemp_dir)
trap 'cleanup_dir "$workdir"' EXIT

runner=$(unique_runner_name)
key_file="$workdir/key.pem"
config="$workdir/warn.yml"

printf 'key' >"$key_file"
chmod 600 "$key_file"

cat >"$config" <<EOF_CONFIG
runnerTypes:
  - name: ${runner}-vm
    stopAfter: 1
    vm:
      source:
        type: oci
        image: ${SAND_E2E_IMAGE}
      ssh:
        user: ${SAND_E2E_SSH_USER}
        password: ${SAND_E2E_SSH_PASSWORD}
        port: ${SAND_E2E_SSH_PORT}
      mounts:
        - host: /path/does/not/exist
          name: e2e
  - name: ${runner}-gh
    vm:
      source:
        type: oci
        image: ${SAND_E2E_IMAGE}
      guest: linux
      hardware: { ramGb: 2 }
      cache:
        host: /tmp/runner-cache
    maxRunners: 1
github:
  - appId: 1
    privateKeyPath: ${key_file}
    organizations: [acme]
script:
  - name: ${runner}
    runnerType: ${runner}-vm
    warm: 0
    run: "echo warn"
EOF_CONFIG

output=$("$SAND_BIN" validate --config "$config")
assert_match "^Config is valid, with [0-9]* warnings:$" "$output"
assert_match "stopAfter has no effect" "$output"
assert_match "has no mode and defaults to rw" "$output"
assert_match "vm.cache.host is now host.caches.runner" "$output"
