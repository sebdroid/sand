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
        type: local
        name: golden
    provisioner:
      type: script
      config:
        run: "true"
EOF_CONFIG

expect_exit() {
  local expected="$1" pattern="$2"
  shift 2
  set +e
  output=$(env PATH="$sand_path" "$SAND_BIN" "$@" 2>&1)
  status=$?
  set -e
  assert_eq "$expected" "$status"
  assert_match "$pattern" "$output"
  if printf '%s' "$output" | grep -q "Usage:"; then
    fail "expected no usage text from sand $*"
  fi
}

sand_path=$PATH
for command in run prepare "run --dry-run" destroy; do
  if [ "$command" != destroy ]; then
    # destroy goes on to the real ~/.local/state/sand after a validation error; the unit tests cover its 78.
    expect_exit 78 "Error: $config: runner name must not be empty." $command --config "$config"
  fi
  expect_exit 78 "Error: config file not found: $workdir/missing.yml" $command --config "$workdir/missing.yml"
  expect_exit 78 "Error: cannot open log file $workdir: is a directory" $command --config "$config" --log-file "$workdir"
done

export SAND_LOG_FILE="$workdir"
expect_exit 78 "Error: cannot open log file $workdir: is a directory" run --config "$config"
unset SAND_LOG_FILE

mkdir "$workdir/bin"
printf '#!/bin/sh\nexit 1\n' >"$workdir/bin/tart"
chmod +x "$workdir/bin/tart"
sand_path="$workdir/bin"
expect_exit 78 "Error: required commands not found in PATH: ssh, scp" run --config "$config"
sand_path="$workdir/empty"
expect_exit 78 "Error: required commands not found in PATH: tart" prepare --config "$config"
expect_exit 78 "Error: required commands not found in PATH: tart" run --dry-run --config "$config"
expect_exit 78 "Error: required commands not found in PATH: tart" destroy --config "$config"
