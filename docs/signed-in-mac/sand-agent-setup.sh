#!/bin/zsh
# Settings. Each one has a sentence above it, and you choose by commenting lines in or out.

# The config that sand runs with.
SAND_CONFIG=$HOME/.config/sand/config.yml

# The sand release to download, and the SHA-256 of its sand-macos-arm64.tar.gz from the release page.
SAND_TAG=REPLACE_ME
SAND_SHA256=REPLACE_ME

# Or a sand binary you already have, by its full path, in place of the two lines above.
# SAND_BIN=/usr/local/bin/sand

# Reload the config by itself when the file changes, which passes --watch-config to sand run.
WATCH_CONFIG=1

# Install Tart into your home folder from its pinned release when no tart is found.
# INSTALL_TART=1

# Check that Softnet is set up, for a config with vm.run.softnet, and print the one-time step that needs sudo if not.
# SOFTNET=1

# The GitHub App key you downloaded, which install copies to ~/.config/sand/github-app.pem for privateKeyPath.
KEY_FILE=$HOME/Downloads/github-app.private-key.pem

# Or let the config load the key with privateKeyCommand, such as the Keychain command in docs/key-stores.md, in place of the line above; install then writes no key file.
# KEY_COMMAND=1

# End of settings.

set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
usage: sand-agent-setup.sh [--phase PHASE]

Runs sand as a launch agent of the user who is signed in, so it starts at login and keeps running until logout.
Run it as yourself, without sudo. Choose the settings at the top of this file first. Every phase can be re-run.

phases:
  install    sand (and Tart if INSTALL_TART is set), the GitHub App key file, the agent's plist
  start      load the agent into your login session, which starts sand
  stop       stop sand, which stops its VMs and any job in them, and keep it stopped until start
  reload     send sand SIGHUP, so it lets running jobs finish and restarts on its config and binary
  status     whether the agent runs, whether tart is there and whether sand reaches its VMs
  uninstall  stop sand and remove the agent and what install put in ~/.local
  all        install, then start (the default)
EOF
}

readonly repo=sebdroid/sand
readonly tart_version=2.42.0
readonly tart_sha256=a95dda214b5f676298430d665a8174992e6b300dd20c653385b60481ae819ddf
readonly softnet_version=0.26.0
readonly softnet_sha256=8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82
readonly label=dev.sand.agent
readonly uid=$(id -u)
readonly files_dir=${0:A:h}
readonly agent_plist=$HOME/Library/LaunchAgents/dev.sand.agent.plist
readonly bin_dir=$HOME/.local/bin
readonly libexec_dir=$HOME/.local/libexec/sand
readonly state_dir=$HOME/.local/state/sand-setup
readonly log_dir=$HOME/Library/Logs
readonly sand_log=$HOME/Library/Logs/sand.log
readonly launchd_log=$HOME/Library/Logs/sand-launchd.log
readonly key_dest=$HOME/.config/sand/github-app.pem
readonly stop_request=$HOME/.local/state/sand/drain-to-stop
readonly tart_app=$HOME/Applications/tart.app
readonly daemon_plist=/Library/LaunchDaemons/dev.sand.runner.plist
readonly shared_agent_plist=/Library/LaunchAgents/dev.sand.runner.plist
# launchd waits ExitTimeOut (60 seconds in the plist) before it kills sand, so this covers a whole cleanup.
readonly unload_timeout=90

# The agent's PATH, so that every tool this script finds is the one sand will find.
export PATH=$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

phase=all
config=${SAND_CONFIG:-}
sand_tag=${SAND_TAG:-}
sand_sha256=${SAND_SHA256:-}
sand_bin=${SAND_BIN:-}
watch_config=${WATCH_CONFIG:-0}
install_tart=${INSTALL_TART:-0}
softnet=${SOFTNET:-0}
key_file=${KEY_FILE:-}
key_command=${KEY_COMMAND:-0}
sand_path=
work=
last_note=
explained=0

# zsh runs the EXIT trap for a set -e failure only at the top level, so the ZERR trap does the same work inside a
# function. A subshell leaves both alone, since its failure may be one the script handles.
finish() {
  (( ZSH_SUBSHELL == 0 )) || return 0
  [[ -z $work ]] || rm -rf "$work"
  (( $1 == 0 || explained )) || print -u2 -r -- "sand-agent-setup: error: stopped with status $1 during: ${last_note:-the start}"
  explained=1
}
trap 'finish $?' EXIT ZERR
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

note() { last_note="$*"; print -r -- "sand-agent-setup: $*"; }
die() { explained=1; print -u2 -r -- "sand-agent-setup: error: $*"; exit 1; }

while (( $# > 0 )); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --phase)
      (( $# >= 2 )) || die "--phase needs a value"
      phase=$2
      shift 2 ;;
    *) usage >&2; die "unknown option $1" ;;
  esac
done

require_match() {
  [[ $2 =~ $3 ]] || die "$1 has an unexpected format: $2"
}

# The plist is XML, and these characters would change its meaning.
require_plain_path() {
  [[ $2 == /* ]] || die "$1 must be a full path, not $2"
  [[ $2 != *[\&\<\>]* ]] || die "$1 must not contain &, < or >: $2"
}

check_settings() {
  (( EUID != 0 )) || die "run this as yourself, without sudo; the agent belongs to your own login session"
  [[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die "needs macOS on Apple silicon"
  require_plain_path HOME "$HOME"
  require_plain_path SAND_CONFIG "$config"
  if [[ -n $sand_bin ]]; then
    [[ $sand_tag == (|REPLACE_ME) && $sand_sha256 == (|REPLACE_ME) ]] || die "set either SAND_BIN or SAND_TAG and SAND_SHA256, and comment out the other"
    require_plain_path SAND_BIN "$sand_bin"
  else
    [[ $sand_tag != REPLACE_ME && $sand_sha256 != REPLACE_ME ]] || die "set SAND_TAG and SAND_SHA256 at the top of this script, or SAND_BIN"
    require_match SAND_TAG "$sand_tag" '^[A-Za-z0-9._-]+$'
    require_match SAND_SHA256 "$sand_sha256" '^[0-9a-f]{64}$'
  fi
  (( key_command == 0 )) || [[ -z $key_file ]] || die "set either KEY_FILE or KEY_COMMAND, and comment out the other"
}

prepare_work() {
  (umask 077; mkdir -p "$state_dir")
  work=$(mktemp -d "$state_dir/work.XXXXXX")
}

fetch() {
  local url=$1 sha=$2 dest=$3
  curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 -o "$dest" "$url"
  print -r -- "$sha  $dest" | shasum -a 256 -c - >/dev/null || die "checksum mismatch for $url"
}

job_loaded() {
  launchctl print "gui/$uid/$label" >/dev/null 2>&1
}

require_gui_session() {
  launchctl print "gui/$uid" >/dev/null 2>&1 || die "you have no GUI login session, so there is no gui/$uid domain to load the agent into; sign in at the Mac's screen and run this from Terminal there"
}

require_tart() {
  local found
  if found=$(command -v tart); then
    note "using tart at $found"
    return 0
  fi
  (( install_tart )) || die "tart is not installed: there is no tart in ${PATH//:/, }. Install it with 'brew trust openai/tools' and 'brew install openai/tools/tart' as https://tart.run/quick-start/ shows, or comment in INSTALL_TART=1 at the top of this script to install it into your home folder"
  install_tart_app
}

install_tart_app() {
  local marker=$libexec_dir/tart-version
  [[ ! -e $tart_app || -f $marker ]] || die "$tart_app is there, but this script did not install it; put its tart on the PATH above, for example with a link at $bin_dir/tart, or move it away"
  if [[ -x $tart_app/Contents/MacOS/tart && -f $marker && $(<"$marker") == "$tart_version" ]]; then
    note "tart $tart_version already installed"
  else
    note "installing tart $tart_version into $tart_app"
    fetch "https://github.com/openai/tart/releases/download/$tart_version/tart.tar.gz" "$tart_sha256" "$work/tart.tar.gz"
    mkdir "$work/tart"
    tar -xzf "$work/tart.tar.gz" -C "$work/tart"
    [[ -x $work/tart/tart.app/Contents/MacOS/tart ]] || die "tart.tar.gz does not contain tart.app/Contents/MacOS/tart"
    mkdir -p "${tart_app:h}" "$libexec_dir"
    [[ ! -e $tart_app ]] || mv "$tart_app" "$work/tart-old.app"
    mv "$work/tart/tart.app" "$tart_app"
    print -r -- "$tart_version" >"$marker"
  fi
  # Tart's own guide runs the binary inside the bundle, which carries the profile it needs, so this is no symlink.
  print -r -- "#!/bin/sh
exec \"$tart_app/Contents/MacOS/tart\" \"\$@\"" >"$work/tart-wrapper"
  mkdir -p "$bin_dir"
  cmp -s "$work/tart-wrapper" "$bin_dir/tart" || install -m 755 "$work/tart-wrapper" "$bin_dir/tart"
}

install_sand() {
  if [[ -n $sand_bin ]]; then
    [[ -x $sand_bin ]] || die "SAND_BIN $sand_bin is not an executable file"
    "$sand_bin" --help >/dev/null || die "$sand_bin does not run"
    sand_path=$sand_bin
    note "using sand at $sand_path"
    return 0
  fi
  local dir=$libexec_dir/$sand_tag
  if [[ -x $dir/sand && -f $dir/.sha256 && $(<"$dir/.sha256") == "$sand_sha256" ]]; then
    note "sand $sand_tag already installed"
  else
    note "installing sand $sand_tag"
    fetch "https://github.com/$repo/releases/download/$sand_tag/sand-macos-arm64.tar.gz" "$sand_sha256" "$work/sand.tar.gz"
    mkdir "$work/sand"
    tar -xzf "$work/sand.tar.gz" -C "$work/sand" sand
    "$work/sand/sand" --help >/dev/null || die "the downloaded sand does not run"
    mkdir -p "$dir"
    install -m 755 "$work/sand/sand" "$dir/sand"
    print -r -- "$sand_sha256" >"$dir/.sha256"
  fi
  mkdir -p "$bin_dir"
  [[ ! -e $bin_dir/sand || -L $bin_dir/sand ]] || die "$bin_dir/sand is a file and not the link this script makes; move it away or set SAND_BIN to it"
  if [[ $(readlink "$bin_dir/sand") != "$dir/sand" ]]; then
    ln -s "$dir/sand" "$work/sand-link"
    mv -fh "$work/sand-link" "$bin_dir/sand"
  fi
  sand_path=$bin_dir/sand
}

print_softnet_steps() {
  cat <<EOF
sand-agent-setup: Softnet needs a one-time step with sudo, which this script does not run. Run these yourself:
  cd "\$(mktemp -d)"
  curl -fsSLO https://github.com/openai/softnet/releases/download/$softnet_version/softnet.tar.gz
  echo "$softnet_sha256  softnet.tar.gz" | shasum -a 256 -c -
  tar -xzf softnet.tar.gz softnet
  sudo install -d -m 755 /usr/local/bin
  sudo install -m 4755 -o root -g wheel softnet /usr/local/bin/softnet
EOF
}

check_softnet() {
  local found version
  version=$(sw_vers -productVersion)
  (( ${version%%.*} >= 26 )) || note "warning: Softnet needs macOS 26 or later, and this Mac has $version"
  if found=$(command -v softnet) && [[ $(stat -f %u "$found") == 0 && -u $found ]]; then
    note "using softnet at $found, owned by root with the setuid bit"
    return 0
  fi
  print_softnet_steps
  note "until then, VMs with vm.run.softnet do not boot"
}

install_key() {
  if (( key_command )); then
    note "the config loads the GitHub App key with privateKeyCommand, so no key file is written"
    grep -q privateKeyCommand "$config" || note "warning: $config does not mention privateKeyCommand"
    return 0
  fi
  if [[ -z $key_file ]]; then
    note "neither KEY_FILE nor KEY_COMMAND is set, which suits a config with no GitHub provisioner"
    return 0
  fi
  [[ -f $key_file ]] || die "KEY_FILE $key_file does not exist"
  mkdir -p "${key_dest:h}"
  chmod 700 "${key_dest:h}"
  if [[ ${key_file:A} == "${key_dest:A}" ]]; then
    chmod 400 "$key_dest"
  elif [[ -f $key_dest && $(stat -f %Lp "$key_dest") == 400 ]] && cmp -s "$key_file" "$key_dest"; then
    note "$key_dest is already up to date"
  else
    install -m 400 "$key_file" "$key_dest"
    note "copied $key_file to $key_dest"
  fi
  grep -q "privateKeyPath: *~/.config/sand/github-app.pem" "$config" || note "warning: $config does not set privateKeyPath: ~/.config/sand/github-app.pem"
}

render_plist() {
  local -a lines=("${(@f)$(<"$files_dir/dev.sand.agent.plist")}")
  (( watch_config )) || lines=("${(@)lines:#*@WATCH_CONFIG@*}")
  local content=${(F)lines}
  content=${content//@WATCH_CONFIG@/--watch-config}
  content=${content//@SAND@/$sand_path}
  content=${content//@CONFIG@/$config}
  content=${content//@HOME@/$HOME}
  print -r -- "$content"
}

install_plist() {
  [[ -f $files_dir/dev.sand.agent.plist ]] || die "dev.sand.agent.plist not found in $files_dir"
  render_plist >"$work/agent.plist"
  plutil -lint "$work/agent.plist" >/dev/null || die "the rendered $agent_plist is not a valid plist"
  mkdir -p "${agent_plist:h}" "$log_dir"
  if [[ -f $agent_plist ]] && cmp -s "$work/agent.plist" "$agent_plist"; then
    note "$agent_plist is already up to date"
    return 0
  fi
  install -m 644 "$work/agent.plist" "$agent_plist"
  note "wrote $agent_plist"
  ! job_loaded || note "sand still runs from the old plist; run --phase stop and then --phase start to apply it, which stops its VMs and any job in them"
}

phase_install() {
  local other
  for other in "$daemon_plist" "$shared_agent_plist"; do
    [[ ! -e $other ]] || die "$other is installed, so launchd already runs a sand on this Mac; two sands would not share its two macOS guests, so remove that one first"
  done
  [[ -d ${config:h} ]] || mkdir -m 700 -p "${config:h}"
  [[ -f $config ]] || die "$config does not exist; put your config there or change SAND_CONFIG"
  prepare_work
  require_tart
  install_sand
  if (( watch_config )) && [[ $("$sand_path" run --help 2>/dev/null) != *--watch-config* ]]; then
    note "this sand does not know --watch-config, so it is left out"
    watch_config=0
  fi
  (( softnet == 0 )) || check_softnet
  install_key
  note "validating $config"
  "$sand_path" validate --config "$config" || die "sand validate found an error in $config"
  install_plist
  note "install done"
}

phase_start() {
  require_gui_session
  [[ -f $agent_plist ]] || die "$agent_plist does not exist; run --phase install first"
  if job_loaded; then
    [[ ! -e $stop_request ]] || die "sand drains to a stop or has drained to one, and serves nothing; once $sand_log says drain to stop: done, run --phase stop and then --phase start"
    # Without -k this leaves a running sand alone and starts one that has exited, such as after its stopAfter runs.
    launchctl kickstart "gui/$uid/$label"
    note "$label is already loaded, and sand runs"
    return 0
  fi
  if [[ -e $stop_request ]]; then
    note "removing $stop_request, which kept sand from serving after a drain to stop"
    rm -f "$stop_request"
  fi
  # stop disables the agent so that it stays stopped at the next login, and a disabled agent does not load.
  launchctl enable "gui/$uid/$label"
  launchctl bootstrap "gui/$uid" "$agent_plist"
  note "started $label; the first time sand reaches a VM, macOS asks whether sand may connect to devices on your local network, and sand needs you to allow it"
  note "check on it with --phase status, and follow $sand_log"
}

stop_job() {
  local waited=0
  job_loaded || return 0
  note "stopping $label; sand stops its VMs first, which can take up to 45 seconds"
  launchctl bootout "gui/$uid/$label" || true
  while job_loaded; do
    (( waited < unload_timeout )) || die "$label is still loaded ${unload_timeout}s after launchctl bootout"
    sleep 2
    (( waited += 2 ))
  done
}

phase_stop() {
  require_gui_session
  stop_job
  launchctl disable "gui/$uid/$label"
  note "$label is stopped and stays stopped, also at your next login, until --phase start"
}

phase_reload() {
  require_gui_session
  job_loaded || die "$label is not loaded; run --phase start"
  launchctl kill SIGHUP "gui/$uid/$label"
  note "sent SIGHUP; sand takes no new jobs, lets the running ones finish and restarts itself, as $sand_log shows"
}

# Counts since sand's last start: "READY TRIES ROUTE" for SSH ready lines, SSH retries and "No route to host".
ssh_counts() {
  awk '
    / === sand run start ===$/ { started = 1; ready = 0; tries = 0; route = 0; next }
    / SSH ready after [0-9]/ { ready++ }
    / SSH not ready, retrying/ { tries++ }
    /No route to host/ { route++ }
    END { if (!started) exit 1; print ready, tries, route }' "$sand_log" 2>/dev/null
}

phase_status() {
  local problems=0 job state pid counts found
  local -a seen
  if [[ -f $agent_plist ]]; then
    print -r -- "agent: installed at $agent_plist"
  else
    print -r -- "agent: not installed; run --phase install"
    problems=1
  fi
  if job=$(launchctl print "gui/$uid/$label" 2>/dev/null); then
    state=$(print -r -- "$job" | awk '$1 == "state" && $2 == "=" { sub(/^[^=]*= /, ""); print; exit }')
    pid=$(print -r -- "$job" | awk '$1 == "pid" && $2 == "=" { print $3; exit }')
    print -r -- "agent: loaded in gui/$uid, ${state:-in an unknown state}${pid:+, pid $pid}"
    if [[ $state != running ]]; then
      problems=1
      print -r -- "agent: sand is not running; the last lines of $launchd_log:"
      tail -n 5 "$launchd_log" 2>/dev/null || true
    fi
    if [[ -e $stop_request ]]; then
      problems=1
      print -r -- "agent: sand drains to a stop or has drained to one, so it takes no new jobs; $sand_log says which, and --phase stop and then --phase start serve again"
    fi
  else
    print -r -- "agent: not loaded; run --phase start"
    problems=1
  fi
  if found=$(command -v tart); then
    print -r -- "tart: $found"
  else
    print -r -- "tart: not installed, so sand cannot start any VM; see install's message about Tart"
    problems=1
  fi
  if ! counts=$(ssh_counts); then
    print -r -- "VMs: $sand_log has no start line from sand yet"
  else
    seen=(${=counts})
    if (( seen[1] > 0 )); then
      print -r -- "VMs: sand reached a VM over SSH ${seen[1]} time(s) since it started, so it has local network access"
    elif (( seen[2] > 0 )); then
      problems=1
      print -r -- "VMs: sand has tried to reach its VMs over SSH ${seen[2]} times since it started and has not reached one."
      (( seen[3] == 0 )) || print -r -- "     Its log shows 'No route to host' ${seen[3]} time(s)."
      cat <<'EOF'
     The usual cause for a launch agent is macOS local network privacy, which keeps it from reaching the VMs:
     - If macOS asks whether sand may find and connect to devices on your local network, choose Allow.
     - If you chose not to allow it, open System Settings > Privacy & Security > Local Network and turn sand on.
     - On macOS 15.5 or later you can allow the VMs' network for every program instead, as docs/signed-in-mac.md shows.
     If sand logs that the SSH login was rejected instead, check vm.ssh.user and vm.ssh.password in the config.
EOF
    else
      print -r -- "VMs: sand has not tried to reach a VM since it started; with no warm runner it waits for a job"
    fi
  fi
  if [[ -f $agent_plist ]] && found=$(plutil -extract ProgramArguments.0 raw -o - "$agent_plist" 2>/dev/null); then
    print -r -- "For sand's own checks, which also load the GitHub App key, run: $found doctor --config $config"
  fi
  # A status that reports a problem has said what it is, so the EXIT trap adds nothing.
  explained=1
  return $problems
}

phase_uninstall() {
  # A disable left by stop stays in launchd's own records, and start enables the agent again before it loads it.
  if launchctl print "gui/$uid" >/dev/null 2>&1; then
    stop_job
  fi
  rm -f "$agent_plist"
  if [[ $(readlink "$bin_dir/sand") == "$libexec_dir"/* ]]; then
    rm -f "$bin_dir/sand"
  fi
  if [[ -f $libexec_dir/tart-version ]]; then
    rm -rf "$tart_app"
    rm -f "$bin_dir/tart"
  fi
  rm -rf "$libexec_dir" "$state_dir"
  note "removed $label and what install put in ~/.local and ~/Applications"
  note "kept $config, $key_dest, $log_dir/sand*.log, the VMs and images under ~/.tart, and sand's state under ~/.local/state/sand and ~/.cache/sand"
}

case $phase in
  install|all) check_settings ;;
  start|stop|reload|status|uninstall) (( EUID != 0 )) || die "run this as yourself, without sudo" ;;
  *) usage >&2; die "unknown phase $phase" ;;
esac

case $phase in
  install) phase_install ;;
  start) phase_start ;;
  stop) phase_stop ;;
  reload) phase_reload ;;
  status) phase_status ;;
  uninstall) phase_uninstall ;;
  all)
    phase_install
    phase_start
    ;;
esac
