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

(umask 077; mkdir -p "$HOME/Library/Keychains")
if [[ ! -e $HOME/Library/Keychains/login.keychain-db ]]; then
  security create-keychain -p '' login.keychain
  security login-keychain -s login.keychain
  security set-keychain-settings login.keychain
fi
security unlock-keychain -p '' login.keychain

exec /usr/local/bin/sand run --config "${SAND_CONFIG:-$HOME/sand.yml}" "$@"
