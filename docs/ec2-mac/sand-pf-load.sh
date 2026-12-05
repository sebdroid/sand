#!/bin/zsh
set -euo pipefail

anchor=com.apple/050.sand-guest-imds
rules=/usr/local/etc/sand/guest-imds.pf
marker_dir=/private/var/db/sand
marker=$marker_dir/guest-imds-blocked
runner_label=dev.sand.runner
runner_plist=/Library/LaunchDaemons/dev.sand.runner.plist

note() { print -r -- "$(date -u +%Y-%m-%dT%H:%M:%SZ) sand-pf-load: $*"; }

block_required() {
  [[ $(plutil -extract EnvironmentVariables.SAND_REQUIRE_GUEST_IMDS_BLOCK raw -o - "$runner_plist" 2>/dev/null) == 1 ]]
}

failed() {
  rm -f -- "$marker" ${tmp:+"$tmp"}
  note "error: failed, removed $marker so the runner will not start"
  if (( unblocked )) && block_required && launchctl kill SIGTERM "system/$runner_label" >/dev/null 2>&1; then
    note "sent SIGTERM to $runner_label so sand stops its VMs"
  fi
}

count_block_rules() {
  print -r -- "$1" | grep -Ec '^block drop in quick inet6? from any to (169\.254\.169\.254|fd00:ec2::254)$' || true
}

pf_enabled() {
  [[ $'\n'$(/sbin/pfctl -s info 2>/dev/null) == *$'\n'"Status: Enabled"* ]]
}

blocking() {
  local main expected actual
  pf_enabled || return 1
  main=$(/sbin/pfctl -sr 2>/dev/null) || return 1
  [[ $'\n'$main == *$'\n''anchor "com.apple/*"'* ]] || return 1
  expected=$(count_block_rules "$(/sbin/pfctl -nv -a "$anchor" -f "$rules" 2>/dev/null)")
  actual=$(count_block_rules "$(/sbin/pfctl -a "$anchor" -sr 2>/dev/null)")
  (( expected > 0 && actual == expected ))
}

tmp=
unblocked=0
trap failed EXIT

if ! blocking; then
  unblocked=1
  note "pf is off or the rules are not in anchor $anchor; loading $rules"
  /sbin/pfctl -q -a "$anchor" -f "$rules"
  pf_enabled || /sbin/pfctl -q -E
  if ! blocking; then
    note "error: pf is still off or the rules are still missing after loading"
    exit 1
  fi
  unblocked=0
  note "guests are blocked from instance metadata"
fi

[[ ! -L $marker_dir ]] || { note "error: $marker_dir is a symbolic link"; exit 1; }
install -d -m 755 -o root -g wheel "$marker_dir"
[[ $(stat -f '%u %Lp' "$marker_dir") == "0 755" ]] || { note "error: $marker_dir must be owned by root with mode 755"; exit 1; }
tmp=$(mktemp "$marker_dir/.guest-imds-blocked.XXXXXX")
sysctl -n kern.bootsessionuuid >"$tmp"
chmod 644 "$tmp"
mv -f "$tmp" "$marker"
trap - EXIT
