#!/bin/zsh
set -euo pipefail

guest_imds_marker=/private/var/db/sand/guest-imds-blocked
guest_imds_max_age=180
guest_imds_wait=120

guest_imds_blocked() {
  local -a st
  [[ -f $guest_imds_marker && ! -L $guest_imds_marker ]] || return 1
  st=($(stat -f '%u %m' "$guest_imds_marker")) || return 1
  (( st[1] == 0 )) || return 1
  local age=$(( $(date +%s) - st[2] ))
  (( age >= 0 && age <= guest_imds_max_age )) || return 1
  [[ $(<"$guest_imds_marker") == "$(sysctl -n kern.bootsessionuuid)" ]]
}

case ${SAND_REQUIRE_GUEST_IMDS_BLOCK:-0} in
  0) ;;
  1)
    waited=0
    until guest_imds_blocked; do
      if (( waited >= guest_imds_wait )); then
        print -u2 "refusing to start sand: SAND_REQUIRE_GUEST_IMDS_BLOCK is 1 and $guest_imds_marker is missing, stale or not from this boot, so guests may be able to reach instance metadata; see /var/log/sand-pf-guest-imds.log"
        exit 75
      fi
      (( waited > 0 )) || print -u2 "waiting up to ${guest_imds_wait}s for $guest_imds_marker"
      sleep 5
      (( waited += 5 ))
    done
    ;;
  *)
    print -u2 "refusing to start sand: SAND_REQUIRE_GUEST_IMDS_BLOCK must be 0 or 1, not '$SAND_REQUIRE_GUEST_IMDS_BLOCK'"
    exit 78
    ;;
esac

env_file="$HOME/.config/sand/env"
if [[ -e $env_file ]]; then
  if [[ $(stat -f '%Lp %u' "$env_file") != (600|400)" "$(id -u) ]]; then
    print -u2 "refusing to read $env_file: it must be owned by $(id -un) with mode 600 or 400"
    exit 78
  fi
  set -a
  source "$env_file"
  set +a
fi

# The README's install by hand puts sand in /usr/local/bin, and Homebrew links one sand formula into its bin.
sand=/usr/local/bin/sand
[[ -x $sand ]] || sand=/opt/homebrew/bin/sand
if [[ ! -x $sand ]]; then
  print -u2 "refusing to start sand: neither /usr/local/bin/sand nor /opt/homebrew/bin/sand can be run"
  exit 78
fi

# A launchd daemon has no user session, so a keychain named without its path is looked for among the system's
# keychains and not found. Every command here names the file.
keychain=$HOME/Library/Keychains/login.keychain-db
step="making the folder for the login keychain"
trap 'st=$?; (( st == 0 )) || print -u2 "sand-launch: stopped with status $st while $step"' EXIT
(umask 077; mkdir -p "${keychain:h}")
if [[ ! -e $keychain ]]; then
  step="creating the login keychain"
  security create-keychain -p '' "$keychain"
fi
step="unlocking the login keychain"
security unlock-keychain -p '' "$keychain"
# A new keychain locks itself after five minutes and on sleep, and tart needs it unlocked for every VM it starts.
security set-keychain-settings "$keychain" || print -u2 "sand-launch: could not turn off the lock timeout of $keychain (status $?); VMs may fail to start once it locks"
trap - EXIT

# A sand from before --watch-config would refuse the flag and exit, and launchd would start it again every 30 seconds.
watch=()
[[ $("$sand" run --help 2>/dev/null) != *--watch-config* ]] || watch=(--watch-config)

# Without SAND_CONFIG, sand finds the config itself from the job's working folder, the run user's home. A sand up to
# 0.1.2 does not say when a later place also holds a config, so this names that file, in the order sand looks.
config=()
if [[ -n ${SAND_CONFIG:-} ]]; then
  config=(--config "$SAND_CONFIG")
else
  folder=$HOME/.config/sand
  [[ ${XDG_CONFIG_HOME:-} != /* ]] || folder=$XDG_CONFIG_HOME/sand
  found=
  for place in "$PWD/sand.yml" "$folder/config.yml" "$HOME/sand.yml"; do
    [[ -e $place && ! -d $place ]] || continue
    if [[ -z $found ]]; then
      found=$place
    elif [[ ! $place -ef $found ]]; then
      print -u2 "sand-launch: sand runs $found, so $place is not read; remove one of them"
    fi
  done
fi
exec "$sand" run $watch $config "$@"
