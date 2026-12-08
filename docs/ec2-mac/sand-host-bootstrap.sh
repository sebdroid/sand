#!/bin/zsh
set -euo pipefail
# user-data.sh runs this under umask 077, and install -d makes every missing parent of a folder through the umask,
# so a new /usr/local/libexec would be root-only and ec2-user could not run sand. Files that must stay private set
# their own umask or live in the work directory, which mktemp makes 700.
umask 022

usage() {
  cat <<'EOF'
usage: sudo sand-host-bootstrap.sh --phase PHASE [options]

Turns a Mac with macOS 26 or later into a sand host. Run as root. Every phase can be re-run, and a re-run changes
only what differs.

phases:
  install    sand and tart with Homebrew, pinned, with the chosen sand linked into Homebrew's bin, softnet with
             --softnet, the dhcp lease time, the launchd files
  configure  config and GitHub App key from SSM Parameter Store or Secrets Manager (or either one alone
             from Secrets Manager; with --key-route command, the config alone), then validate; sand
             pulls missing images itself when it starts
  start      load the launchd jobs, reload the pf job when its files changed, and apply changes to
             sand's files only with --reload or --restart; a sand started with --watch-config
             reloads a changed config by itself
  verify     sand doctor, job state, then wait for a VM that accepts ssh, or with no warm runner,
             for sand to poll GitHub without a failed poll; it waits longer while sand pulls an image
             and fails when a pull fails
  stop       drain sand (SIGUSR1): it takes no new jobs, lets its running jobs finish and stops its VMs;
             then take its job out of launchd and disable it, so a reboot does not start it; start
             serves again
  all        install, configure, start, verify (the default); it never stops sand

options:
  --user NAME           account that runs sand and tart (default ec2-user); Homebrew runs as the user that
                        owns /opt/homebrew
  --tap OWNER/TAP       Homebrew tap whose sand formula installs sand, trusted as a whole (default sebdroid/tap)
  --sand-version X.Y.Z  install that release from the tap's sand@X.Y.Z (default: the newest, from sand)
  --upgrade             let install upgrade sand, tart and Homebrew's softnet, which it otherwise leaves pinned
  --files-dir DIR       directory with the plists, wrapper and pf files (default: next to this script)
  --softnet             also install softnet in /usr/local/bin, owned by root with the setuid bit
  --block-imds          install the pf rules that keep guests away from instance metadata,
                        and make the runner refuse to start unless they are in force
  --key-route ROUTE     how sand gets the GitHub App key: file (the default) has configure write the key
                        to ~/.config/sand/github-app.pem for privateKeyPath; command has configure fetch
                        and write no key, for a sand.yml that names every key with privateKeyCommand
  --region REGION       AWS region, needed with any of the four options below
  --ssm-prefix PREFIX   read PREFIX/sand.yml and PREFIX/github-app-private-key from Parameter Store
  --secrets-prefix PREFIX
                        read them from Secrets Manager instead; give only one of the two
  --key-secret ID       read only the GitHub App key from this Secrets Manager secret (a name or an ARN);
                        not with --key-route command
  --config-secret ID    read only sand.yml from this Secrets Manager secret (a name or an ARN);
                        either one works alone, and together they replace --secrets-prefix
  --runner-prefix NAME  replaces @RUNNER_PREFIX@ in sand.yml
  --restart             let start restart a running sand whose plist, sand-launch.sh, binary, config
                        or key changed; this stops its VMs and any job in them
  --reload              let start apply a changed binary, key or config by sending sand SIGHUP and
                        waiting until it has restarted itself, once its running jobs finish; a changed
                        plist or sand-launch.sh still needs --restart
  --reload-timeout SEC  how long --reload waits for sand to restart (default 0, no limit)
  --stop-timeout SEC    how long stop waits for sand's running jobs (default 0, no limit)
  --min-free-gb N       fail the first install below this much free disk (default 50)
  --verify-timeout SEC  how long verify waits for a VM (default 900), not counting the time sand spends
                        pulling images; with no warm runner it waits at least long enough for 2.5 poll
                        intervals
EOF
}

phase=all
run_user=ec2-user
tap=sebdroid/tap
sand_version=
upgrade=0
files_dir=${0:A:h}
softnet=0
softnet_version=0.26.0
softnet_sha256=8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82
block_imds=0
key_route=file
region=
ssm_prefix=
secrets_prefix=
key_secret=
config_secret=
runner_prefix=
restart=0
reload=0
reload_timeout=0
stop_timeout=0
min_free_gb=50
verify_timeout=900

readonly state_dir=/var/db/sand-bootstrap
readonly libexec_dir=/usr/local/libexec/sand
readonly brew_prefix=/opt/homebrew
readonly brew=$brew_prefix/bin/brew
readonly brew_sand=$brew_prefix/bin/sand
readonly tart_tap=openai/tools
readonly tart_app=/Applications/tart.app
readonly bin_dir=/usr/local/bin
readonly old_tart_wrapper='#!/bin/sh'$'\n''exec /Applications/tart.app/Contents/MacOS/tart "$@"'
readonly runner_label=dev.sand.runner
readonly runner_plist=/Library/LaunchDaemons/dev.sand.runner.plist
readonly pf_label=dev.sand.pf-guest-imds
readonly pf_plist=/Library/LaunchDaemons/dev.sand.pf-guest-imds.plist
readonly pf_anchor=com.apple/050.sand-guest-imds
readonly pf_rules=/usr/local/etc/sand/guest-imds.pf
readonly pf_marker=/private/var/db/sand/guest-imds-blocked
readonly pf_marker_max_age=180
# As pfctl -sr prints the rules in sand-guest-imds.pf.
readonly pf_block_rules=(
  'block drop in quick inet from any to 169.254.169.254'
  'block drop in quick inet6 from any to fd00:ec2::254'
)
readonly unload_timeout=120
# launchd starts a KeepAlive job at most once every ThrottleInterval (30s in dev.sand.runner.plist), and stop gives it
# that long and a margin to start sand again after sand ended during its drain.
readonly restart_wait=45
# A reload keeps the arguments and environment sand-launch.sh gave sand, so only a restart applies these.
readonly restart_only_parts=(plist sand-launch.sh)

# Root runs nothing from Homebrew's folder, which a user owns. The run user's commands find sand as the wrapper does,
# softnet in /usr/local/bin before Homebrew's, which has no setuid bit, since Tart runs the first softnet on PATH, and
# Tart in Homebrew's folder, where on Amazon's macOS AMIs the AWS CLI can be too. The job's plist sets the same order.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin
readonly user_path=/usr/local/bin:$brew_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin

work=
brew_user=
aws_cli=
store_prefix=
store_kind=
key_source=
config_source=
store_read=0
last_note=
explained=0
# Set while stop has disabled the job but not yet sent SIGUSR1, so a stop that ends there leaves the host as it was.
stop_disabled=0
# What install unpinned to upgrade, so a run that ends before it pins them again leaves nothing free to move.
unpinned=()
# The sand that install unlinked from Homebrew's bin, so a run that ends with no sand there links this one again and
# leaves the host a sand to start.
relink=
# A command that fails without a message of its own would otherwise end the script in silence. zsh runs the EXIT trap
# for such a failure only at the top level, not inside a function, so the ZERR trap does the same work first. A
# subshell leaves both alone: its failure may be one the script handles, and the work directory is still in use.
finish() {
  (( ZSH_SUBSHELL == 0 )) || return 0
  [[ -z $work ]] || rm -rf "$work"
  (( stop_disabled == 0 )) || launchctl enable "system/$runner_label" || true
  stop_disabled=0
  (( ! $#unpinned )) || as_brew pin $unpinned || print -u2 -r -- "sand-bootstrap: error: Homebrew could not pin $unpinned again; pin them by hand as $brew_user"
  unpinned=()
  [[ -z $relink || -e $brew_sand ]] || as_brew link "$relink" || print -u2 -r -- "sand-bootstrap: error: Homebrew could not link $relink again; link it by hand as $brew_user"
  relink=
  (( $1 == 0 || explained )) || print -u2 -r -- "sand-bootstrap: error: stopped with status $1 during: ${last_note:-the start}"
  explained=1
}
trap 'finish $?' EXIT ZERR
# zsh skips the EXIT trap when a signal kills it, and the work directory can hold the key.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

note() { last_note="$*"; print -r -- "$(date -u +%Y-%m-%dT%H:%M:%SZ) sand-bootstrap: $*"; }
die() { explained=1; print -u2 -r -- "sand-bootstrap: error: $*"; exit 1; }

while (( $# > 0 )); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --softnet) softnet=1; shift ;;
    --block-imds) block_imds=1; shift ;;
    --restart) restart=1; shift ;;
    --reload) reload=1; shift ;;
    --upgrade) upgrade=1; shift ;;
    --phase|--user|--tap|--sand-version|--files-dir|--key-route|--region|--ssm-prefix|--secrets-prefix|--key-secret|--config-secret|--runner-prefix|--min-free-gb|--verify-timeout|--reload-timeout|--stop-timeout)
      (( $# >= 2 )) || die "$1 needs a value"
      case $1 in
        --phase) phase=$2 ;;
        --user) run_user=$2 ;;
        --tap) tap=$2 ;;
        --sand-version) sand_version=$2 ;;
        --files-dir) files_dir=$2 ;;
        --key-route) key_route=$2 ;;
        --region) region=$2 ;;
        --ssm-prefix) ssm_prefix=$2 ;;
        --secrets-prefix) secrets_prefix=$2 ;;
        --key-secret) key_secret=$2 ;;
        --config-secret) config_secret=$2 ;;
        --runner-prefix) runner_prefix=$2 ;;
        --min-free-gb) min_free_gb=$2 ;;
        --verify-timeout) verify_timeout=$2 ;;
        --reload-timeout) reload_timeout=$2 ;;
        --stop-timeout) stop_timeout=$2 ;;
      esac
      shift 2 ;;
    *) usage >&2; die "unknown option $1" ;;
  esac
done

# user-data.sh starts this from a folder only root can enter, and the run user's commands inherit the folder.
files_dir=${files_dir:A}
cd /
sand_formula=$tap/sand${sand_version:+@$sand_version}
# The chosen formula's own sand, whose opt path is there whether or not Homebrew has linked it.
sand_program=$brew_prefix/opt/${sand_formula:t}/bin/sand

require_match() {
  [[ $2 =~ $3 ]] || die "$1 has an unexpected format: $2"
}

fetch() {
  local url=$1 sha=$2 dest=$3
  curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 -o "$dest" "$url"
  print -r -- "$sha  $dest" | shasum -a 256 -c - >/dev/null || die "checksum mismatch for $url"
}

render() {
  local content
  content=$(<"$1")
  shift
  local pair
  for pair in "$@"; do
    content=${content//${pair%%=*}/${pair#*=}}
  done
  print -r -- "$content"
}

# -C leaves a target that already has this content untouched. Recent install(1) always replaces a target through a
# temporary file and -S makes older ones do the same, so a running process never finds it missing or half written.
install_root_file() {
  # install -C keeps the content of a file that matches but sets its owner and mode again, which moves its ctime.
  if [[ -f $3 && ! -L $3 && $(stat -f '%u %g %Mp%Lp' "$3") == "0 0 ${(l:4::0:)1}" ]] && cmp -s "$2" "$3"; then
    return 0
  fi
  install -C -S -m "$1" -o root -g wheel "$2" "$3"
}

as_user() {
  sudo -u "$run_user" -H env "PATH=$user_path" "$@"
}

# As the prefix owner and never as root, so no code in the prefix runs as root. Without cleanup the old kegs that a
# running sand or VM may still use stay, and without install upgrade a re-run moves nothing that is installed.
as_brew() {
  sudo -u "$brew_user" -H env "PATH=$brew_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ASK=1 \
    HOMEBREW_NO_COLOR=1 HOMEBREW_NO_EMOJI=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_INSTALL_UPGRADE=1 "$brew" "$@"
}

file_sha() {
  if [[ -f $1 ]]; then
    shasum -a 256 <"$1" | cut -c1-64
  else
    print -r -- none
  fi
}

user_file_sha() {
  sudo -u "$1" -H env "PATH=$PATH" zsh -f -c 'if [[ -f $1 ]]; then shasum -a 256 <"$1" | cut -c1-64; else print -r -- none; fi' _ "$2"
}

require_root_only_dir() {
  local dir=$1 part prefix= mode
  local -a st
  for part in ${(s:/:)dir}; do
    prefix+=/$part
    [[ -e $prefix || -L $prefix ]] || return 0
    [[ ! -L $prefix && -d $prefix ]] || die "$prefix is not a plain directory; refusing to install under it"
    st=($(stat -f '%u %Lp' "$prefix"))
    mode=$(( 8#${st[2]} ))
    (( st[1] == 0 && (mode & 8#022) == 0 )) || die "$prefix must be owned by root and not writable by group or others"
  done
}

job_loaded() {
  launchctl print "system/$1" >/dev/null 2>&1
}

unload_job() {
  launchctl bootout "system/$1" || true
  local waited=0
  while job_loaded "$1"; do
    (( waited < unload_timeout )) || die "$1 is still loaded ${unload_timeout}s after launchctl bootout"
    sleep 2
    (( waited += 2 ))
  done
}

# /Users/@USER@ goes first, so a run user whose home is not in /Users gets its own.
render_runner_plist() {
  local plist
  plist=$(render "$files_dir/dev.sand.runner.plist" "/Users/@USER@=$run_home" "@USER@=$run_user")
  if (( block_imds )); then
    print -r -- "$plist" | plutil -replace EnvironmentVariables.SAND_REQUIRE_GUEST_IMDS_BLOCK -string 1 -o - -
  else
    print -r -- "$plist"
  fi
}

# The plist's values as this Mac's plutil writes them, so that neither a comment nor a plutil that writes the same
# values otherwise after a macOS update counts as a change to the job.
plist_sha() {
  local xml
  if [[ -f $1 ]] && xml=$(plutil -convert xml1 -o - "$1" 2>/dev/null); then
    print -r -- "$xml" | shasum -a 256 | cut -c1-64
  else
    file_sha "$1"
  fi
}

# The SHA-256 of the sand that the wrapper starts: /usr/local/bin/sand when the run user can run it, and otherwise
# Homebrew's.
installed_sand() {
  local program=$brew_sand
  ! as_user test -x "$bin_dir/sand" || program=$bin_dir/sand
  user_file_sha "$run_user" "$program"
}

# Whether the sand.yml on standard input sets $1 outside a comment. awk reads all of it, so with pipefail a writer
# into this never dies of SIGPIPE.
sets_key() {
  awk -v key="$1" '{ sub(/(^|[ \t])#.*/, "") } $0 ~ "(^|[ \t{,])[\"\047]?" key "[\"\047]?[ \t]*:" { found = 1 } END { exit !found }'
}

# Whether the sand.yml at $2, read as user $1, sets $3.
config_sets() {
  sudo -u "$1" -H env "PATH=$PATH" cat "$2" 2>/dev/null | sets_key "$3"
}

# The config sand finds for the home $1, or the run user's: the job runs from that home, so ./sand.yml is ~/sand.yml
# and wins over the config folder's. It holds while the env file sets neither SAND_CONFIG nor XDG_CONFIG_HOME, which
# this script never writes.
job_config() {
  local home=${1:-$run_home}
  if [[ -e $home/sand.yml && ! -d $home/sand.yml ]]; then
    print -r -- "$home/sand.yml"
  else
    print -r -- "$home/.config/sand/config.yml"
  fi
}

# Whether the sand.yml that configure leaves in place, the one read from the store or the one already there, sets $1.
planned_config_sets() {
  if [[ -f $work/sand.yml ]]; then
    sets_key "$1" <"$work/sand.yml"
  else
    config_sets "$run_user" "$(job_config)" "$1"
  fi
}

# What the running sand was started from, one "name value" line each, read as the user the installed plist names.
# The config's line keeps the name sand.yml, which records from older scripts use, whichever file the job runs.
runner_state() {
  local user home config
  user=$(plutil -extract UserName raw -o - "$runner_plist" 2>/dev/null) || user=$run_user
  home=$(plutil -extract EnvironmentVariables.HOME raw -o - "$runner_plist" 2>/dev/null) || home=$run_home
  config=$(job_config "$home")
  print -r -- "plist $(plist_sha "$runner_plist")"
  print -r -- "sand-launch.sh $(file_sha "$libexec_dir/sand-launch.sh")"
  print -r -- "sand $(installed_sand)"
  print -r -- "sand.yml $(user_file_sha "$user" "$config")"
  # A config that names every key with privateKeyCommand never reads the key file, so removing one left from an
  # earlier setup is no change to what sand runs from.
  if config_sets "$user" "$config" privateKeyPath; then
    print -r -- "github-app.pem $(user_file_sha "$user" "$home/.config/sand/github-app.pem")"
  fi
}

# runner_state as it will be once this run's install and configure are done.
planned_runner_state() {
  render_runner_plist >"$work/runner.plist"
  print -r -- "plist $(plist_sha "$work/runner.plist")"
  print -r -- "sand-launch.sh $(file_sha "$files_dir/sand-launch.sh")"
  if (( ! upgrade )) && [[ -f $sand_program ]]; then
    print -r -- "sand $(user_file_sha "$run_user" "$sand_program")"
  else
    print -r -- "sand new"
  fi
  if [[ -f $work/sand.yml ]]; then
    print -r -- "sand.yml $(file_sha "$work/sand.yml")"
  else
    print -r -- "sand.yml $(user_file_sha "$run_user" "$(job_config)")"
  fi
  if ! planned_config_sets privateKeyPath; then
    return 0
  elif [[ -f $work/github-app.pem ]]; then
    print -r -- "github-app.pem $(file_sha "$work/github-app.pem")"
  else
    print -r -- "github-app.pem $(user_file_sha "$run_user" "$run_home/.config/sand/github-app.pem")"
  fi
}

pf_state() {
  print -r -- "plist $(file_sha "$pf_plist")"
  print -r -- "rules $(file_sha "$pf_rules")"
}

boot_session() {
  sysctl -n kern.bootsessionuuid
}

record_loaded() {
  local file=$state_dir/loaded-$1
  (umask 077; print -r -- "boot $(boot_session)"$'\n'"$2" >"$file.tmp")
  mv -f "$file.tmp" "$file"
}

# Prints the state recorded when the job was loaded in this boot, and fails if there is none.
loaded_state() {
  local file=$state_dir/loaded-$1
  [[ -f $file ]] || return 1
  local -a lines
  lines=("${(@f)$(<"$file")}")
  [[ ${lines[1]} == "boot $(boot_session)" ]] || return 1
  # An older script recorded the runner plist's bytes, which stand for its values while that file is still installed.
  [[ $1 != "$runner_label" || ${lines[2]-} != "plist $(file_sha "$runner_plist")" ]] || lines[2]="plist $(plist_sha "$runner_plist")"
  print -r -- "${(F)lines[2,-1]}"
}

# A value is the last word of its line, since a record from an older script has sand's path before its SHA-256.
changed_parts() {
  local -A was
  local -a changed=()
  local line name
  for line in ${(f)1}; do
    was[${line%% *}]=${line##* }
  done
  for line in ${(f)2}; do
    name=${line%% *}
    [[ ${was[$name]-} == "${line#* }" ]] || changed+=($name)
  done
  print -r -- ${(j:, :)changed}
}

# A job loaded at boot, by hand or by an older copy of this script has no record for this boot. As far as this script
# can tell it was loaded from the files as they are now, and recording that lets start see what this run changes.
record_jobs_loaded_elsewhere() {
  if job_loaded "$runner_label" && ! loaded_state "$runner_label" >/dev/null; then
    record_loaded "$runner_label" "$(runner_state)"
  fi
  if job_loaded "$pf_label" && ! loaded_state "$pf_label" >/dev/null; then
    record_loaded "$pf_label" "$(pf_state)"
  fi
}

# $2 is what changed; a reload can apply it unless it holds a part only a restart applies or sand does not watch.
restart_refusal() {
  if [[ -n $(restart_only "$2") ]] || ! runner_watches_config; then
    print -r -- "$runner_label is running and $1; run again with --restart to restart it, which stops its VMs and any job in them"
  else
    print -r -- "$runner_label is running and $1; run again with --reload to apply it once its running jobs finish, or with --restart to restart it now, which stops its VMs and any job in them"
  fi
}

# The comma list $1 without the parts named after it.
drop_parts() {
  local list=$1 part
  shift
  local -a kept=()
  for part in ${(s:, :)list}; do
    if (( ! ${argv[(Ie)$part]} )); then
      kept+=($part)
    fi
  done
  print -r -- ${(j:, :)kept}
}

# The parts of the comma list $1 that only a restart applies.
restart_only() {
  local part
  local -a kept=()
  for part in ${(s:, :)1}; do
    if (( ${restart_only_parts[(Ie)$part]} )); then
      kept+=($part)
    fi
  done
  print -r -- ${(j:, :)kept}
}

sand_log() {
  print -r -- "$run_home/Library/Logs/sand.log"
}

# A sand started with --watch-config parsed the flag, so it also handles SIGHUP; an older one would die of it.
runner_watches_config() {
  local pid
  pid=$(job_pid "$runner_label") || return 1
  [[ " $(ps -o command= -p "$pid" 2>/dev/null) " == *" --watch-config "* ]]
}

require_watching() {
  runner_watches_config || die "the running sand was not started with --watch-config, so it may not handle SIGHUP; run again with --restart, which stops its VMs and any job in them"
}

# At every start sand logs "running config PATH sha256 SHA; program LAUNCH -> TARGET", also after it reloads or
# starts again in its own process, and the same line after "without a reload: " when it takes a config that serves the
# same. Prints "SHA TARGET" from the last such line since the job's process started.
running_sand() {
  local since
  since=$(job_started_at "$runner_label") || return 1
  as_user awk -v since="$since" '
    $1 >= since && $2 == "[info]" && $3 == "sand" && / running config .* sha256 [0-9a-f]+; program / {
      sha = $0; sub(/.* sha256 /, "", sha); sub(/;.*/, "", sha)
      target = $0; sub(/.* -> /, "", target)
    }
    END { if (sha == "") exit 1; print sha " " target }' "$(sand_log)" 2>/dev/null
}

# The loaded record $1 with its sand and sand.yml lines as sand itself last reported them, since a reload can change
# both without this script. A record made from a config that named no key file has no line for it, but a sand that
# then loaded another config by itself read the key file that config names, so one changed before that load is the one
# it runs on. An upgrade at the same path leaves a file there that is newer than the sand that runs, which then counts
# as unknown. A sand too old to report them leaves the record as it is.
running_state() {
  local line sha target sand_sha=none entry since started loaded pem=$run_home/.config/sand/github-app.pem
  local -a lines=()
  line=$(running_sand) || { print -r -- "$1"; return 0; }
  sha=${line%% *} target=${line#* }
  if since=$(job_started_at "$runner_label") && started=$(run_started_since "$since" "$(sand_log)") && changed_before "$target" "$started"; then
    sand_sha=$(user_file_sha "$run_user" "$target")
  fi
  for entry in ${(f)1}; do
    case ${entry%% *} in
      sand) lines+=("sand $sand_sha") ;;
      sand.yml) lines+=("sand.yml $sha") ;;
      *) lines+=("$entry") ;;
    esac
  done
  if [[ $'\n'$1$'\n' != *$'\n'"sand.yml $sha"$'\n'* && $'\n'$1 != *$'\n'"github-app.pem "* ]] &&
    since=$(job_started_at "$runner_label") && loaded=$(loaded_since "$since" "$(sand_log)") && changed_before "$pem" "$loaded"; then
    lines+=("github-app.pem $(user_file_sha "$run_user" "$pem")")
  fi
  print -r -- ${(F)lines}
}

# Whether the run user's file $1 last changed before $2, a UTC time as sand.log writes it. The inode change time is
# the one that a rename or a copy that keeps the modification time still moves, and pointing a link elsewhere moves
# the link's own.
changed_before() {
  local link target
  link=$(as_user stat -f %c "$1" 2>/dev/null) && target=$(as_user stat -L -f %c "$1" 2>/dev/null) || return 1
  [[ $(utc_time $(( link > target ? link : target ))) < $2 ]]
}

# sand's problems with the sand.yml whose SHA-256 is $1, from its "not applied" lines since the job started.
sand_rejected() {
  local since
  since=$(job_started_at "$runner_label") || return 1
  as_user awk -v since="$since" -v sha="$1" '
    $1 >= since && $3 == "sand.reload" && index($0, "(sha256 " sha ") not applied: ") {
      line = $0; sub(/.* not applied: /, "", line)
      if (!(line in seen)) { seen[line] = 1; problems = problems "\n  " line }
    }
    END { if (problems == "") exit 1; print substr(problems, 2) }' "$(sand_log)" 2>/dev/null
}

# What to say about a config that a watching sand does not serve yet.
config_note() {
  local problems
  if problems=$(sand_rejected "$(user_file_sha "$run_user" "$(job_config)")"); then
    print -r -- "sand did not apply the current config and keeps serving its old one; it reported:"$'\n'"$problems"
  else
    print -r -- "the config changed; sand applies it by itself, at once if it serves the same and otherwise once its running jobs finish"
  fi
}

# What became of a SIGHUP sent at $1: "started" once a new sand image logged its start, "in process" when sand started
# again without replacing its image, or sand's own line when it refused or called the reload off.
reload_outcome() {
  as_user awk -v since="$1" '
    $1 < since { next }
    $3 == "sand" && / === sand run start ===$/ { print "started"; found = 1; exit }
    $3 == "sand.reload" && / reload: started again in this process/ { print "in process"; found = 1; exit }
    $3 == "sand.reload" && (/ reload refused: / || / reload called off: / || / drain to stop: SIGHUP ignored; /) {
      line = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", line); print line; found = 1; exit
    }
    END { exit !found }' "$(sand_log)" 2>/dev/null
}

last_waiting_line() {
  as_user awk -v since="$1" '$1 >= since && $3 == "sand.reload" && / reload waiting for / { line = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", line) } END { if (line == "") exit 1; print line }' "$(sand_log)" 2>/dev/null
}

# Sends sand SIGHUP and waits until it has restarted itself, which happens once its running jobs finish. Stopping
# this script does not stop that.
reload_runner() {
  local pid sent outcome line state waited=0 reported=0
  pid=$(job_pid "$runner_label") || die "$runner_label has no running process to reload; run start again"
  [[ ${${(z)$(ps -o command= -p "$pid" 2>/dev/null)}[1]} == */sand ]] || die "$runner_label is still in sand-launch.sh (pid $pid); run start again once sand runs"
  require_watching
  ! state=$(runner_drain_state) || die "$runner_label has drained to a stop or is draining to one ($state), and sand does not reload then; run --phase start, which starts it again once it has stopped"
  sent=$(date -u +%Y-%m-%dT%H:%M:%S)
  note "sending SIGHUP to $runner_label (pid $pid); sand restarts itself once its running jobs finish"
  launchctl kill SIGHUP "system/$runner_label"
  while true; do
    sleep 10
    (( waited += 10 ))
    if outcome=$(reload_outcome "$sent"); then
      case $outcome in
        started) note "sand restarted itself"; return 0 ;;
        'in process') note "sand started again in its own process without replacing its binary; run --phase start --restart to apply a new binary"; return 0 ;;
        *) die "sand did not reload: $outcome" ;;
      esac
    fi
    if (( waited - reported >= 60 )); then
      reported=$waited
      if line=$(last_waiting_line "$sent"); then
        note "sand: $line"
      fi
    fi
    (( reload_timeout == 0 || waited < reload_timeout )) || die "sand has not restarted after ${reload_timeout}s; it keeps waiting for its running jobs and restarts by itself, and stopping this script does not stop that"
  done
}

# Where sand's drain to stop stands in sand.log since $1: "stopped" once sand logged that it is done, "incomplete" when it
# gave up on its runners and has not finished stopping them since, "draining" while it drains, and nothing (a failure)
# when no drain to stop began.
drain_state() {
  as_user awk -v since="$1" '
    $1 < since || $3 != "sand.reload" { next }
    / drain to stop: done; / || / drain to stop: SIGUSR1 again; sand is already stopped$/ { state = "stopped"; next }
    / drain to stop: incomplete; / { if (state != "stopped") state = "incomplete"; next }
    / drain to stop: started by / { if (state == "") state = "draining" }
    END { if (state == "") exit 1; print state }' "$(sand_log)" 2>/dev/null
}

# sand keeps a drain to stop here, so that a sand launchd starts again drains to a stop too, until the file is deleted.
stop_request() {
  print -r -- "$run_home/.local/state/sand/drain-to-stop"
}

# drain_state since the job's process started.
runner_drain_state() {
  local since
  since=$(job_started_at "$runner_label") || return 1
  drain_state "$since"
}

# The last line from sand.reload since $1 that contains $2, without its time, level and label.
last_reload_line() {
  as_user awk -v since="$1" -v text="$2" '$1 >= since && $3 == "sand.reload" && index($0, text) { line = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", line) } END { if (line == "") exit 1; print line }' "$(sand_log)" 2>/dev/null
}

# True when sand started since $1 and logged no drain to stop after that start, so a SIGUSR1 sent before it was lost:
# sand-launch.sh dies of it, and a sand that launchd started again, or that replaced its image, began without it. The
# running config line comes once sand keeps SIGUSR1 for itself and names the image that runs, which require_drain_stop
# asks for its help. A config taken without a reload is no start, since the sand that got the signal still runs.
started_without_drain() {
  as_user awk -v since="$1" '
    $1 < since { next }
    $3 == "sand" && $4 == "running" && / running config .* sha256 [0-9a-f]+; program / { started = 1; next }
    $3 == "sand.reload" && / drain to stop: / { started = 0 }
    END { exit !started }' "$(sand_log)" 2>/dev/null
}

# The job's pid while it runs sand itself and not sand-launch.sh, which SIGUSR1 would end.
sand_pid() {
  local pid
  pid=$(job_pid "$runner_label") || return 1
  [[ ${${(z)$(ps -o command= -p "$pid" 2>/dev/null)}[1]} == */sand ]] || return 1
  print -r -- "$pid"
}

# For a loaded job whose process logged no drain since it started: true when it has no process, as while launchd waits
# out its throttle, or when the request is there, which sand-launch.sh or a sand that has not reached it yet would take
# and drain at once. Loading the job again starts it, since KeepAlive implies RunAtLoad.
runner_has_no_sand() {
  as_user test -e "$(stop_request)" || ! job_pid "$runner_label" >/dev/null
}

# After a drain no sand may be left to take up VMs that still run a job, and the sand that start brings up would stop
# them. $1 says how the job stands.
refuse_vms_after_drain() {
  (( ! restart )) && as_user test -e "$(stop_request)" || return 0
  local vms
  vms=$(running_vms) || die "$1, and tart list failed as $run_user; check tart list for VMs that may hold a job, and run --phase start --restart once their jobs have ended"
  [[ -z $vms ]] || die "$1, and these VMs still run: $vms; they may hold a job, so run --phase start --restart once their jobs have ended, or now to stop them and any job in them"
}

# SIGUSR1's default action ends a process, so an older sand would end at once without cleaning up, and launchd would
# start it again into serving. This asks the image that runs now, as its own start line names it, whether its
# run --help knows the signal. A brew upgrade by hand can remove that keg while sand runs, and then Homebrew's sand is
# asked instead.
runner_drains_to_stop() {
  local line program
  line=$(running_sand) || return 1
  program=${line#* }
  [[ -e $program ]] || program=$brew_sand
  [[ $(as_user "$program" run --help 2>/dev/null) == *SIGUSR1* ]]
}

require_drain_stop() {
  runner_drains_to_stop && return 0
  ! has_old_tart || die "the running sand is too old to drain to a stop: SIGUSR1 would end it at once, as a kill does, and launchd would start it again; this host still has the Tart from before Homebrew, which install replaces only while the job is out, so once no job runs, take it out with launchctl bootout system/$runner_label, then run --phase install and --phase start"
  if runner_watches_config; then
    die "the running sand is too old to drain to a stop: SIGUSR1 would end it at once, as a kill does, and launchd would start it again; install a newer sand with --phase install --upgrade, apply it with --phase start --reload, which waits for its running jobs, or with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again"
  fi
  die "the running sand is too old to drain to a stop: SIGUSR1 would end it at once, as a kill does, and launchd would start it again; install a newer sand with --phase install --upgrade, apply it with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again"
}

# The VMs that tart lists as running for the run user. On a sand host they are sand's, and one can hold a job.
running_vms() {
  local list name i=0
  local -a names=()
  list=$(as_user tart list --format json) || return 1
  while name=$(print -r -- "$list" | plutil -extract "$i.Name" raw -o - - 2>/dev/null); do
    [[ $(print -r -- "$list" | plutil -extract "$i.Running" raw -o - - 2>/dev/null) != true ]] || names+=("$name")
    (( i += 1 ))
  done
  print -r -- ${(j:, :)names}
}

send_drain_request() {
  stop_disabled=1
  launchctl disable "system/$runner_label"
  note "sending SIGUSR1 to $runner_label (pid $1); sand takes no new jobs and stops once its running jobs finish"
  launchctl kill SIGUSR1 "system/$runner_label"
  stop_disabled=0
}

# sand ended during its drain and launchd has not started it again within its ThrottleInterval and a margin. Its VMs can
# still be running jobs, and only a sand cleans them up after those jobs, so the job is loaded again; the sand it starts
# drains to a stop by the request the first one kept. Should this end before the disable, the job stays enabled, and that
# request still keeps a sand that starts from serving.
reload_job_for_drain() {
  note "sand ended before its drain finished and launchd has not started it again; loading $runner_label again so that it takes up its VMs and finishes the drain"
  unload_job "$runner_label"
  launchctl enable "system/$runner_label"
  launchctl bootstrap system "$runner_plist"
  record_loaded "$runner_label" "$(runner_state)"
  launchctl disable "system/$runner_label"
}

# With the job not loaded no sand runs, but a sand that ended during its drain can have left VMs that run jobs.
stop_unloaded() {
  local vms
  launchctl disable "system/$runner_label"
  vms=$(running_vms) || die "$runner_label is not loaded and is disabled now, but tart list failed as $run_user, so check for running VMs before a reboot"
  [[ -z $vms ]] || die "$runner_label is not loaded, but these VMs still run: $vms; they may hold a job. It is disabled now; once their jobs have ended, run --phase start --restart, which cleans them up, and then --phase stop"
  note "$runner_label is not loaded and no VM runs; it is disabled now, so a reboot does not start it; run --phase start to serve again"
}

# Asks sand to drain to a stop and waits until it has: no new jobs, running jobs finish, VMs stop. Then takes the job
# out and leaves it disabled, which launchctl keeps across reboots. Stopping this script does not stop the drain.
phase_stop() {
  local pid since state sent line vms waited=0 reported=0 gone=0 resume=0
  if ! job_loaded "$runner_label"; then
    stop_unloaded
    return 0
  fi
  # A disabled job cannot be loaded, but launchd still starts a loaded KeepAlive job again after its throttle, and that
  # sand drains at once when a request is there, so the wait below lets it finish the drain an earlier sand began. With
  # no request no sand is left to drain, so the job goes out now and start cleans up what one that ended left behind. A
  # sand that launchd started just before the disable drains as usual.
  if ! pid=$(job_pid "$runner_label"); then
    launchctl disable "system/$runner_label"
    if ! pid=$(job_pid "$runner_label"); then
      if ! as_user test -e "$(stop_request)"; then
        note "$runner_label is loaded with no process, so no sand is left to drain; taking it out"
        unload_job "$runner_label"
        stop_unloaded
        return 0
      fi
      resume=1
      note "$runner_label is loaded with no process, and $(stop_request) is there, so a sand ended during its drain; waiting for the sand that launchd starts again to finish it"
    fi
  fi
  sent=$(date -u +%Y-%m-%dT%H:%M:%S)
  if (( ! resume )); then
    sand_pid >/dev/null || die "$runner_label is still in sand-launch.sh (pid $pid); run stop again once sand runs"
    since=$(job_started_at "$runner_label") || die "cannot tell when $runner_label started; run stop again in a moment"
    if state=$(drain_state "$since"); then
      launchctl disable "system/$runner_label"
    else
      require_drain_stop
      send_drain_request "$pid"
    fi
  fi
  while true; do
    state=
    if pid=$(job_pid "$runner_label"); then
      gone=0
      since=$(job_started_at "$runner_label") || since=$sent
      state=$(drain_state "$since") || state=
      case $state in
        stopped) break ;;
        incomplete)
          line=$(last_reload_line "$since" " drain to stop: incomplete; ") || line=
          unload_job "$runner_label"
          die "sand gave up on its runners: $line; $runner_label is taken out and stays disabled, so check tart list for VMs before a reboot" ;;
      esac
      if [[ -z $state ]] && started_without_drain "$sent" && pid=$(sand_pid); then
        require_drain_stop
        note "sand started again before it took the request; sending SIGUSR1 again"
        sent=$(date -u +%Y-%m-%dT%H:%M:%S)
        send_drain_request "$pid"
      fi
    elif (( (gone += 10) > restart_wait )); then
      reload_job_for_drain
      gone=0
    fi
    if (( stop_timeout > 0 && waited >= stop_timeout )); then
      [[ -z $state ]] || die "sand still waits for its running jobs after ${stop_timeout}s ($(last_reload_line "$sent" " drain to stop waiting for " || print -r -- "no waiting line yet")); it stops by itself once they finish and stays disabled, so a reboot does not start it; run --phase stop again to wait and take it out. Stopping this script does not stop the drain"
      die "sand has not logged that it drains to a stop ${stop_timeout}s after the request; it does once it has started, and it keeps the request in $(stop_request), so a sand that starts again drains to a stop too. The job stays disabled, so a reboot does not start it; run --phase stop again to wait and take it out"
    fi
    sleep 10
    (( waited += 10 ))
    if (( waited - reported >= 60 )); then
      reported=$waited
      if line=$(last_reload_line "$sent" " drain to stop waiting for "); then
        note "sand: $line"
      fi
    fi
  done
  line=$(last_reload_line "$since" " drain to stop: done; ") || line="drain to stop: done"
  note "sand: $line"
  unload_job "$runner_label"
  vms=$(running_vms) || die "$runner_label is stopped and disabled, but tart list failed as $run_user, so check for running VMs before a reboot"
  [[ -z $vms ]] || die "$runner_label is stopped and disabled, but these VMs still run: $vms; they may hold a job, so do not reboot before their jobs have ended. Then run --phase start --restart to serve again, which cleans them up"
  note "$runner_label is stopped and disabled, so a reboot does not start it; run --phase start to serve again"
}

# A run killed by SIGKILL or a power loss leaves its work directory behind. Each name holds the pid of its run.
remove_stale_work_dirs() {
  local dir pid
  for dir in "$state_dir"/work.*(N/); do
    pid=${${dir:t}#work.}
    pid=${pid%%.*}
    if [[ $pid != <-> ]] || ! kill -0 "$pid" 2>/dev/null; then
      rm -rf "$dir"
    fi
  done
}

# Tart's formula needs Softnet's, which does not run before macOS 26.
require_macos() {
  local version
  version=$(sw_vers -productVersion)
  (( ${version%%.*} >= 26 )) || die "needs macOS 26 or later, and this Mac has macOS $version; set up an older Mac by hand as the README's Install describes"
}

# Homebrew rejects a prefix that root owns, and the script runs brew only as the user that owns it, who can differ from
# the run user.
require_brew() {
  [[ -x $brew ]] || die "Homebrew is not installed at $brew_prefix; install it first, or install sand by hand as the README's Install describes"
  brew_user=$(stat -f %Su "$brew_prefix")
  [[ $brew_user != root ]] || die "$brew_prefix is owned by root, and the script never runs Homebrew as root; give it to the user that installed Homebrew"
  [[ $brew_user != <-> ]] || die "$brew_prefix is owned by uid $brew_user, which has no account; give it to the user that installed Homebrew"
}

prepare() {
  [[ $EUID -eq 0 ]] || die "run as root"
  [[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die "needs macOS on Apple silicon"
  require_macos
  require_match --user "$run_user" '^[A-Za-z0-9._-]+$'
  [[ $run_user != root ]] || die "sand must not run as root"
  id -u "$run_user" >/dev/null 2>&1 || die "user $run_user does not exist"
  run_home=$(dscl . -read "/Users/$run_user" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
  [[ -d $run_home ]] || die "home directory $run_home of $run_user does not exist"
  [[ $phase != (install|all) ]] || require_brew
  local dir
  for dir in /usr/local/bin "$libexec_dir" "${pf_rules:h}" "${pf_marker:h}" "${runner_plist:h}"; do
    require_root_only_dir "$dir"
  done
  install -d -m 755 -o root -g wheel "$state_dir"
  remove_stale_work_dirs
  work=$(mktemp -d "$state_dir/work.$$.XXXXXX")
  record_jobs_loaded_elsewhere
}

check_disk() {
  require_match --min-free-gb "$min_free_gb" '^[0-9]+$'
  local free_kb
  free_kb=$(df -k /System/Volumes/Data | awk 'NR == 2 { print $4 }')
  (( free_kb >= min_free_gb * 1024 * 1024 )) || die "less than ${min_free_gb} GB free; grow the root volume or lower --min-free-gb"
}

brew_installed() {
  [[ -x $brew_prefix/opt/${1:t}/bin/${${1:t}%@*} ]]
}

# Homebrew loads a formula only from a tap it trusts. Naming one formula in full trusts that formula alone, and a
# formula named after a version also loads the one without a version, so each tap is trusted as a whole.
trust_taps() {
  local name
  for name in "$tart_tap" "$tap"; do
    as_brew tap "$name" || die "brew tap $name failed; see the lines above"
    as_brew trust "$name" || die "brew trust $name failed; see the lines above"
  done
}

# Homebrew fixes a formula's linkage in a sandbox, where macOS can refuse it a change to Tart's signed app that nothing
# needed. Homebrew then reports an error, though it goes on and installs everything. So any Homebrew error is accepted
# that leaves every opt link and Homebrew's tart command in place, after an upgrade nothing outdated, and Tart's app
# signed with a certificate Apple issued, which an ad-hoc signature is not. codesign only reads, as Homebrew's owner.
brew_left_all_in_place() {
  local name outdated state=installed
  for name in "$sand_formula" "$tart_tap/tart" "$tart_tap/softnet"; do
    brew_installed "$name" || return 1
  done
  [[ $brew_prefix/bin/tart -ef $brew_prefix/opt/tart/bin/tart ]] || return 1
  if [[ ${1:-} == upgrade ]]; then
    outdated=$(as_brew outdated --formula --quiet "$sand_formula" "$tart_tap/tart" "$tart_tap/softnet") && [[ -z $outdated ]] || return 1
    state="installed and up to date"
  fi
  sudo -u "$brew_user" -H env "PATH=$PATH" codesign --verify --strict -R='anchor apple generic' "$brew_prefix/opt/tart/libexec/tart.app" \
    || return 1
  note "Homebrew ended with an error, but $sand_formula, tart and softnet are $state and tart's signature is valid; going on. See its lines above"
}

# Homebrew links one sand into its bin and refuses to link another over it. That link is ../Cellar/RACK/VERSION/bin/sand,
# so the rack that owns it is read from it, and an alias such as sand@1, which is no rack, never comes up. A link that
# someone made by hand is a rack's only when it leads into the folder that the rack's opt link leads into.
unlink_other_sand() {
  local target rack
  target=$(readlink "$brew_sand") || return 0
  rack=${target:h:h:h:t}
  [[ $rack == sand(|@*) && $rack != "${sand_formula:t}" ]] || return 0
  [[ ${brew_sand:A:h:h:h} == ${${:-$brew_prefix/opt/$rack}:A:h} ]] || return 0
  note "unlinking $rack from $brew_prefix/bin"
  as_brew unlink "$rack" || die "brew unlink $rack failed; see the lines above"
  relink=$rack
}

# Homebrew links a formula named after a version by itself only when no other sand is linked.
link_chosen_sand() {
  local what=missing
  if [[ ! $brew_sand -ef $sand_program ]]; then
    note "linking $sand_formula into $brew_prefix/bin"
    as_brew link "$sand_formula" || die "brew link $sand_formula failed; see the lines above"
  fi
  if [[ $brew_sand -ef $sand_program ]]; then
    relink=
    return 0
  fi
  if [[ -L $brew_sand ]]; then
    what="a link to $(readlink "$brew_sand")"
  elif [[ -e $brew_sand ]]; then
    what="a file"
  fi
  die "$brew_sand is $what, not the sand of $sand_formula, which the wrapper is to start; have Homebrew link $sand_formula there as $brew_user and run install again"
}

# Installs only what is missing, so a re-run changes nothing that is installed, and upgrades only when asked. sand's
# formula brings Tart and Softnet. Homebrew installs nothing that needs a newer release of a pinned formula, so only
# --upgrade unpins, and finish pins again what a failed run left unpinned. A formula named after a version never
# changes, so only the one without a version is pinned.
install_with_brew() {
  local name hint=
  local -a pins=("$tart_tap/tart" "$tart_tap/softnet") missing=() left=() pinned=()
  [[ -n $sand_version ]] || pins+=("$tap/sand")
  for name in "$sand_formula" "$tart_tap/tart" "$tart_tap/softnet"; do
    brew_installed "$name" || missing+=("$name")
  done
  if (( upgrade )); then
    note "upgrading $sand_formula, tart and softnet with Homebrew as $brew_user"
    trust_taps
    as_brew update
    for name in $pins; do
      ! brew_installed "$name" || pinned+=("$name")
    done
    if (( $#pinned )); then
      as_brew unpin $pinned
      unpinned=($pinned)
    fi
  elif (( $#missing )); then
    hint="; when it names a pinned formula, run again with --upgrade, which lets tart and softnet move too"
  else
    note "$sand_formula, tart and softnet already installed"
  fi
  unlink_other_sand
  if (( $#missing )); then
    note "installing ${(j:, :)missing} with Homebrew as $brew_user"
    (( upgrade )) || trust_taps
    [[ ${missing[1]} != "$sand_formula" ]] || as_brew install "$sand_formula" || brew_left_all_in_place || die "brew install failed; see the lines above$hint"
    for name in ${missing:#$sand_formula}; do
      brew_installed "$name" || left+=("$name")
    done
    (( ! $#left )) || as_brew install $left || brew_left_all_in_place || die "brew install failed; see the lines above$hint"
  fi
  if (( upgrade )); then
    as_brew upgrade "$sand_formula" "$tart_tap/tart" "$tart_tap/softnet" || brew_left_all_in_place upgrade \
      || die "brew upgrade failed; see the lines above. What it upgraded stays, and what it unpinned is pinned again"
  fi
  as_brew pin $pins
  unpinned=()
  link_chosen_sand
}

# Homebrew's owner can be another user than the run user, so what it installed must be readable and searchable by others.
require_run_user_can_run() {
  local program
  for program in "$brew_sand" "$brew_prefix/bin/tart"; do
    as_user "$program" --help >/dev/null 2>&1 || die "$run_user cannot run $program, which Homebrew installed as $brew_user; let other users read and search $brew_prefix"
  done
}

is_old_tart_wrapper() {
  [[ -f $bin_dir/tart && ! -L $bin_dir/tart && $(<"$bin_dir/tart") == "$old_tart_wrapper" ]]
}

has_old_tart() {
  [[ -f $state_dir/tart-version ]] || is_old_tart_wrapper
}

# The job's PATH searches /usr/local/bin before Homebrew's folder, so the Tart wrapper from before Homebrew would win over
# Homebrew's tart. Install runs with no job loaded while it is there, and removes it before the new plist is in place;
# start removes it before it loads the job, in case an install stopped in between.
remove_tart_wrapper() {
  is_old_tart_wrapper && [[ -x $brew_prefix/bin/tart ]] || return 0
  note "removing $bin_dir/tart, which runs the Tart from before Homebrew"
  rm -f "$bin_dir/tart"
}

# Tart runs the first softnet on PATH, and runs it as root only through its setuid bit. Homebrew's comes without the bit,
# so root installs its own from a pinned release.
install_softnet() {
  require_match softnet-version "$softnet_version" '^[A-Za-z0-9._-]+$'
  local marker=$state_dir/softnet-version
  if [[ -f $bin_dir/softnet && $(stat -f '%u %Mp%Lp' "$bin_dir/softnet") == "0 4755" && -f $marker && $(<"$marker") == "$softnet_version" ]]; then
    note "softnet $softnet_version already installed"
    return
  fi
  note "installing softnet $softnet_version"
  fetch "https://github.com/openai/softnet/releases/download/$softnet_version/softnet.tar.gz" "$softnet_sha256" "$work/softnet.tar.gz"
  mkdir "$work/softnet"
  tar -xzf "$work/softnet.tar.gz" --no-same-owner -C "$work/softnet" softnet
  install -d -m 755 -o root -g wheel "$bin_dir"
  install_root_file 4755 "$work/softnet/softnet" "$bin_dir/softnet"
  chmod 4755 "$bin_dir/softnet"
  print -r -- "$softnet_version" >"$marker"
}

# A link at /usr/local/bin/sand into Homebrew's folder or a tag folder in libexec_dir, as this script, the guides and the
# README's install by hand once made. The wrapper starts /usr/local/bin/sand before Homebrew's sand.
is_old_sand_link() {
  local target
  target=$(readlink "$bin_dir/sand") || return 1
  [[ $target == $brew_prefix/* || $target == $libexec_dir/* ]]
}

# A sand started through an old link runs that path again when it reloads, so while the job is loaded the link leads to
# Homebrew's sand, moved in one rename, until a start that loads the job again removes it.
retire_sand_link() {
  is_old_sand_link || return 0
  if ! job_loaded "$runner_label"; then
    note "removing $bin_dir/sand, which the wrapper would start before Homebrew's sand"
    rm -f "$bin_dir/sand"
    return 0
  fi
  if [[ $(readlink "$bin_dir/sand") != "$brew_sand" ]]; then
    ln -s "$brew_sand" "$work/sand-link"
    mv -fh "$work/sand-link" "$bin_dir/sand"
  fi
  note "$bin_dir/sand leads to $brew_sand while $runner_label is loaded, since the sand started through it runs it again when it reloads; a start that loads the job again removes it"
}

# Only the link that retire_sand_link leaves, just before the job loads, so a host whose older link an install has not
# moved yet keeps the sand it runs.
remove_sand_link() {
  [[ $(readlink "$bin_dir/sand") == "$brew_sand" ]] || return 0
  note "removing $bin_dir/sand, which leads to $brew_sand"
  rm -f "$bin_dir/sand"
}

# Removes what the script installed before it used Homebrew, as its records show: tag folders that hold a .sha256 in
# libexec_dir, and Tart in /Applications with its wrapper. A sand that runs from a tag folder needs it for its drain
# check, so they go only once /usr/local/bin/sand leads elsewhere and sand runs from elsewhere or not at all.
retire_old_install() {
  local line
  local -a tags=("$libexec_dir"/*/.sha256(N:h))
  (( $#tags )) || [[ -f $state_dir/tart-version ]] || return 0
  [[ $(readlink "$bin_dir/sand") != $libexec_dir/* ]] || return 0
  if job_loaded "$runner_label" && { ! line=$(running_sand) || [[ ${line#* } == $libexec_dir/* ]]; }; then
    note "keeping the install from before Homebrew until Homebrew's sand runs; a later start or verify removes it"
    return 0
  fi
  note "removing the install from before Homebrew"
  (( ! $#tags )) || rm -rf $tags
  if [[ -f $state_dir/tart-version ]]; then
    [[ ! -e $tart_app ]] || mv "$tart_app" "$work/tart-old.app"
    ! is_old_tart_wrapper || rm -f "$bin_dir/tart"
    rm -f "$state_dir/tart-version"
  fi
}

# -dict-add keeps the other keys in bootpd, which -dict would replace.
set_dhcp_lease() {
  local plist=/Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist
  if [[ $(plutil -extract bootpd.DHCPLeaseTimeSecs raw -expect integer -o - "$plist" 2>/dev/null) != 600 ]]; then
    defaults write "$plist" bootpd -dict-add DHCPLeaseTimeSecs -int 600
  fi
}

require_runner_files() {
  [[ -f $files_dir/sand-launch.sh && -f $files_dir/dev.sand.runner.plist ]] || die "sand-launch.sh and dev.sand.runner.plist not found in $files_dir"
}

install_runner_job() {
  require_runner_files
  install -d -m 755 -o root -g wheel "$libexec_dir"
  install_root_file 755 "$files_dir/sand-launch.sh" "$libexec_dir/sand-launch.sh"
  render_runner_plist >"$work/runner.plist"
  plutil -lint "$work/runner.plist" >/dev/null || die "rendered $runner_plist is not a valid plist"
  install_root_file 644 "$work/runner.plist" "$runner_plist"
}

install_pf_rules() {
  local f
  for f in sand-guest-imds.pf sand-pf-load.sh dev.sand.pf-guest-imds.plist; do
    [[ -f $files_dir/$f ]] || die "$f not found in $files_dir"
  done
  # The private copy makes the file that pfctl checked the one that gets installed.
  cp "$files_dir/sand-guest-imds.pf" "$work/guest-imds.pf"
  pfctl -n -a "$pf_anchor" -f "$work/guest-imds.pf" >"$work/pfctl.out" 2>&1 || { cat "$work/pfctl.out" >&2; die "sand-guest-imds.pf does not parse"; }
  install -d -m 755 -o root -g wheel /usr/local/etc/sand "$libexec_dir"
  install_root_file 644 "$work/guest-imds.pf" "$pf_rules"
  install_root_file 755 "$files_dir/sand-pf-load.sh" "$libexec_dir/sand-pf-load.sh"
  plutil -lint "$files_dir/dev.sand.pf-guest-imds.plist" >/dev/null || die "dev.sand.pf-guest-imds.plist is not a valid plist"
  install_root_file 644 "$files_dir/dev.sand.pf-guest-imds.plist" "$pf_plist"
}

check_install_options() {
  require_match --tap "$tap" '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
  [[ -z $sand_version ]] || require_match --sand-version "$sand_version" '^[0-9]+\.[0-9]+\.[0-9]+$'
  [[ $block_imds == 1 || ! -f $pf_plist ]] || die "$pf_plist is installed, so pass --block-imds again; to drop the metadata block, remove that job first"
  [[ $softnet == 1 || ! -f $state_dir/softnet-version && ! -e $bin_dir/softnet ]] || die "$bin_dir/softnet is installed, so pass --softnet again; to drop Softnet, remove $bin_dir/softnet and $state_dir/softnet-version first"
  [[ ! -e $bin_dir/tart && ! -L $bin_dir/tart ]] || is_old_tart_wrapper || die "$bin_dir/tart would come before Homebrew's tart in the job's PATH, and it is not the wrapper this script installed before it used Homebrew; remove it"
  [[ ! -e $bin_dir/sand && ! -L $bin_dir/sand ]] || is_old_sand_link || die "the wrapper would start $bin_dir/sand instead of Homebrew's sand, and it is not a link that this script or sand's guides made; remove it"
  # A sand on the old plist would take up Homebrew's tart as soon as it is installed, and the new plist must not load
  # while the old Tart is still there.
  ! has_old_tart || ! job_loaded "$runner_label" || die "$runner_label is loaded and this host still has the Tart from before Homebrew; run --phase stop first, then install and start"
}

phase_install() {
  check_install_options
  # After the first install, the images that this check leaves room for take up that space.
  [[ -e $brew_prefix/opt/tart || -f $state_dir/tart-version ]] || check_disk
  install_with_brew
  require_run_user_can_run
  remove_tart_wrapper
  (( softnet == 0 )) || install_softnet
  set_dhcp_lease
  install_runner_job
  retire_sand_link
  (( block_imds == 0 )) || install_pf_rules
  retire_old_install
  note "install done"
}

# The AWS CLI runs as the run user, since it can be in Homebrew's folder, which a user owns.
find_aws_cli() {
  aws_cli=$(PATH=$user_path; command -v aws) || die "the AWS CLI is not installed; looked for aws in ${user_path//:/, }"
  note "using the AWS CLI at $aws_cli as $run_user"
}

fetch_parameter() {
  local name=$1 out=$2
  as_user "$aws_cli" ssm get-parameter --region "$region" --name "$name" --with-decryption --query Parameter.Value --output text >"$out" || die "could not read parameter $name"
  [[ -s $out ]] || die "parameter $name is empty"
}

fetch_secret() {
  local name=$1 out=$2
  as_user "$aws_cli" secretsmanager get-secret-value --region "$region" --secret-id "$name" --query SecretString --output text >"$out" || die "could not read secret $name"
  case $(<"$out") in
    None) die "secret $name has no string value; store it with --secret-string, not --secret-binary" ;;
    '') die "secret $name is empty" ;;
  esac
}

select_store() {
  local option pattern
  if [[ -n $ssm_prefix ]]; then
    option=--ssm-prefix store_prefix=$ssm_prefix store_kind=parameter pattern='^/[A-Za-z0-9_./-]*[A-Za-z0-9_-]$'
  elif [[ -n $secrets_prefix ]]; then
    option=--secrets-prefix store_prefix=$secrets_prefix store_kind=secret pattern='^[A-Za-z0-9/_+=.@][A-Za-z0-9/_+=.@-]*[A-Za-z0-9_+=.@-]$'
  elif [[ -n $key_secret$config_secret ]]; then
    option=--key-secret store_kind=secret pattern='^(arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:)?[A-Za-z0-9/_+=.@][A-Za-z0-9/_+=.@-]*$'
    [[ -n $key_secret ]] || option=--config-secret
  else
    return 0
  fi
  [[ -n $region ]] || die "--region is required with $option"
  require_match --region "$region" '^[a-z0-9-]+$'
  if [[ -n $store_prefix ]]; then
    require_match "$option" "$store_prefix" "$pattern"
    key_source=$store_prefix/github-app-private-key config_source=$store_prefix/sand.yml
  else
    [[ -z $key_secret ]] || require_match --key-secret "$key_secret" "$pattern"
    [[ -z $config_secret ]] || require_match --config-secret "$config_secret" "$pattern"
    key_source=$key_secret config_source=$config_secret
  fi
  [[ $key_route == file ]] || key_source=
  [[ -z $runner_prefix ]] || require_match --runner-prefix "$runner_prefix" '^[A-Za-z0-9_-]+$'
}

fill_runner_prefix() {
  local file=$1
  grep -q '@RUNNER_PREFIX@' "$file" || return 0
  [[ -n $runner_prefix ]] || die "sand.yml contains @RUNNER_PREFIX@ and --runner-prefix was not given"
  render "$file" "@RUNNER_PREFIX@=$runner_prefix" >"$file.filled"
  mv "$file.filled" "$file"
}

# Leaves a file that already has this content and mode alone, and otherwise replaces it in one rename.
place_file() {
  local result
  result=$(as_user zsh -f -c '
    umask 077
    tmp=$(mktemp "$(dirname "$1")/.sand-parameter.XXXXXX") && cat >"$tmp" || exit 1
    if [[ -f $1 && ! -L $1 && $(stat -f %Lp "$1") == $2 ]] && cmp -s "$tmp" "$1"; then
      rm -f "$tmp"
      print -r -- unchanged
    else
      chmod "$2" "$tmp" && mv -f "$tmp" "$1"
    fi' _ "$2" "$3" <"$1")
  [[ $result != unchanged ]] || note "$2 is already up to date"
}

# Reads the store into the work directory once, so that phase all can see what configure will change before install.
read_store() {
  (( store_read == 0 )) || return 0
  store_read=1
  local config
  config=$(job_config)
  if [[ -z $config_source && ! -f $config ]]; then
    [[ -z $key_source ]] || die "$config does not exist and --key-secret reads only the key; put the config there first, or give --config-secret as well"
    die "$config does not exist and none of --ssm-prefix, --secrets-prefix or --config-secret was given"
  fi
  if [[ $key_route == file && -n $config_source && -z $key_source ]] && ! as_user test -f "$run_home/.config/sand/github-app.pem"; then
    die "$run_home/.config/sand/github-app.pem does not exist and --config-secret reads only sand.yml; put the key there first, or give --key-secret as well"
  fi
  if [[ -n $store_kind ]]; then
    find_aws_cli
    [[ -z $store_prefix ]] || note "reading ${store_kind}s under $store_prefix"
    if [[ -n $key_source ]]; then
      [[ -n $store_prefix ]] || note "reading the GitHub App key from secret $key_source"
      fetch_$store_kind "$key_source" "$work/github-app.pem"
    fi
    if [[ -n $config_source ]]; then
      [[ -n $store_prefix ]] || note "reading sand.yml from secret $config_source"
      fetch_$store_kind "$config_source" "$work/sand.yml"
      fill_runner_prefix "$work/sand.yml"
    fi
  fi
  check_key_route
}

# sand loads a key only from where sand.yml names it, so the config decides the route and the options have to match it.
check_key_route() {
  if [[ $key_route == command ]]; then
    ! planned_config_sets privateKeyPath || die "--key-route command writes no key file, but sand.yml names a key with privateKeyPath; set privateKeyCommand in every entry instead, or leave out --key-route command"
    if planned_config_sets privateKeyCommand; then
      note "sand.yml names every key with privateKeyCommand, so configure fetches no key and writes no key file"
    else
      note "--key-route command, so configure fetches no key and writes no key file; sand.yml names no key with privateKeyCommand"
    fi
  elif [[ -n $key_source ]] && ! planned_config_sets privateKeyPath && planned_config_sets privateKeyCommand; then
    die "sand.yml names every key with privateKeyCommand, and sand loads a key only from where the config names it, so sand would never read the key file configure writes; run with --key-route command, which writes none, or point privateKeyPath at ~/.config/sand/github-app.pem"
  fi
}

phase_configure() {
  local config_dir=$run_home/.config/sand config
  config=$(job_config)
  read_store
  as_user zsh -f -c 'umask 077; mkdir -p "$1" "$2" && chmod 700 "$1"' _ "$config_dir" "$run_home/Library/Logs"
  [[ -z $key_source ]] || place_file "$work/github-app.pem" "$config_dir/github-app.pem" 400
  [[ -z $config_source ]] || place_file "$work/sand.yml" "$config" 600
  note "validating $config"
  as_user sand validate --config "$config"
  note "configure done"
}

imds_block_required() {
  [[ $(plutil -extract EnvironmentVariables.SAND_REQUIRE_GUEST_IMDS_BLOCK raw -o - "$runner_plist" 2>/dev/null) == 1 ]]
}

pf_enabled() {
  [[ $'\n'$(pfctl -s info 2>/dev/null) == *$'\n'"Status: Enabled"* ]]
}

pf_marker_fresh() {
  local -a st
  [[ -f $pf_marker && ! -L $pf_marker ]] || return 1
  st=($(stat -f '%u %m' "$pf_marker"))
  (( st[1] == 0 && $(date +%s) - st[2] <= pf_marker_max_age )) || return 1
  [[ $(<"$pf_marker") == "$(sysctl -n kern.bootsessionuuid)" ]]
}

# For phase all: refuses before install when start would have to restart sand and --restart was not given.
# A sand that watches its config reloads a changed sand.yml by itself, so that is no reason to refuse.
refuse_unasked_restart() {
  (( restart == 0 )) || return 0
  if ! job_loaded "$runner_label"; then
    refuse_vms_after_drain "$runner_label is not loaded after a drain"
    return 0
  fi
  require_runner_files
  local was changes blocked state
  if state=$(runner_drain_state); then
    [[ $state != draining ]] || die "$(draining_refusal)"
    [[ $state != incomplete ]] || refuse_vms_after_drain "$runner_label gave up on its runners during a drain"
    return 0
  fi
  # start loads such a job again, which applies every change.
  if runner_has_no_sand; then
    refuse_vms_after_drain "$runner_label is loaded with no sand serving after a drain"
    return 0
  fi
  was=$(loaded_state "$runner_label") || return 0
  changes=$(changed_parts "$(running_state "$was")" "$(planned_runner_state)")
  ! runner_watches_config || changes=$(drop_parts "$changes" sand.yml)
  [[ -n $changes ]] || return 0
  if (( reload )); then
    blocked=$(restart_only "$changes")
    [[ -z $blocked ]] || die "$runner_label is running and this run changes its $blocked, which only --restart applies; it stops its VMs and any job in them"
    require_watching
    return 0
  fi
  die "$(restart_refusal "this run changes its $changes" "$changes")"
}

note_pending_restart() {
  local was changes reloadable blocked
  job_loaded "$runner_label" || return 0
  was=$(loaded_state "$runner_label") || return 0
  changes=$(changed_parts "$(running_state "$was")" "$(runner_state)")
  if [[ ", $changes, " == *", sand.yml, "* ]] && runner_watches_config; then
    changes=$(drop_parts "$changes" sand.yml)
    note "$(config_note)"
  fi
  if runner_watches_config; then
    reloadable=$(drop_parts "$changes" $restart_only_parts)
    blocked=$(restart_only "$changes")
  else
    reloadable= blocked=$changes
  fi
  [[ -z $reloadable ]] || note "$runner_label still runs from the old $reloadable until --phase start --reload or --restart applies them"
  [[ -z $blocked ]] || note "$runner_label still runs from the old $blocked until --phase start --restart restarts it"
}

draining_refusal() {
  print -r -- "$runner_label is draining to a stop; run --phase stop to wait for it, or --phase start --restart to restart it now, which stops its VMs and any job in them"
}

phase_start() {
  local config
  config=$(job_config)
  [[ -f $config ]] || die "$config does not exist; run the configure phase first"
  [[ -f $runner_plist ]] || die "$runner_plist does not exist; run the install phase first"
  ! imds_block_required || [[ -f $pf_plist ]] || die "$runner_plist requires the metadata block but $pf_plist is not installed; run the install phase with --block-imds"
  local runner_changes= pf_changes= was blocked config_changed= state
  if job_loaded "$runner_label" && state=$(runner_drain_state); then
    if [[ $state != draining ]]; then
      [[ $state != incomplete ]] || refuse_vms_after_drain "$runner_label gave up on its runners during a drain"
      note "$runner_label stopped after a drain; starting it again"
      unload_job "$runner_label"
    elif (( restart )); then
      note "restarting $runner_label, which is draining to a stop; this stops its VMs and any job in them"
      unload_job "$runner_label"
    else
      die "$(draining_refusal)"
    fi
  elif job_loaded "$runner_label" && runner_has_no_sand; then
    refuse_vms_after_drain "$runner_label is loaded with no sand serving after a drain"
    note "$runner_label is loaded but no sand serves in it; loading it again"
    unload_job "$runner_label"
  elif ! job_loaded "$runner_label"; then
    refuse_vms_after_drain "$runner_label is not loaded after a drain"
  fi
  if as_user test -e "$(stop_request)"; then
    note "removing $(stop_request), which kept sand from serving after a drain to stop"
    as_user rm -f "$(stop_request)"
  fi
  if job_loaded "$runner_label"; then
    was=$(loaded_state "$runner_label") || was=$(runner_state)
    runner_changes=$(changed_parts "$(running_state "$was")" "$(runner_state)")
    if [[ ", $runner_changes, " == *", sand.yml, "* ]] && runner_watches_config; then
      runner_changes=$(drop_parts "$runner_changes" sand.yml)
      config_changed=1
    fi
    if [[ -n $runner_changes ]] && (( reload )); then
      blocked=$(restart_only "$runner_changes")
      [[ -z $blocked ]] || die "$runner_label is running and its $blocked changed, which only --restart applies; it stops its VMs and any job in them"
      require_watching
    elif [[ -n $runner_changes && $restart != 1 ]]; then
      die "$(restart_refusal "its $runner_changes changed since it was started" "$runner_changes")"
    fi
  fi
  # A stop leaves the job disabled, and one that ended early may have left it so while sand still serves. The request
  # is gone first, so a sand that launchd starts from now on serves.
  launchctl enable "system/$runner_label"
  if [[ -f $pf_plist ]]; then
    if job_loaded "$pf_label"; then
      was=$(loaded_state "$pf_label") || was=$(pf_state)
      pf_changes=$(changed_parts "$was" "$(pf_state)")
    fi
    if [[ $pf_changes == *rules* ]]; then
      note "loading the changed $pf_rules into anchor $pf_anchor"
      pfctl -q -a "$pf_anchor" -f "$pf_rules"
    fi
    "$libexec_dir/sand-pf-load.sh" || die "the pf rules could not be put in force; see the lines above"
    if [[ $pf_changes == *plist* ]]; then
      note "reloading $pf_label, whose plist changed"
      unload_job "$pf_label"
    fi
    job_loaded "$pf_label" || launchctl bootstrap system "$pf_plist"
    record_loaded "$pf_label" "$(pf_state)"
  fi
  [[ -z $config_changed ]] || note "$(config_note)"
  if [[ -n $runner_changes ]] && (( reload )); then
    note "reloading $runner_label, whose $runner_changes changed"
    reload_runner
    record_loaded "$runner_label" "$(runner_state)"
  else
    if [[ -n $runner_changes ]]; then
      note "restarting $runner_label, whose $runner_changes changed; this stops its VMs and any job in them"
      unload_job "$runner_label"
    fi
    if job_loaded "$runner_label"; then
      note "$runner_label is already loaded and up to date"
    else
      remove_tart_wrapper
      remove_sand_link
      launchctl bootstrap system "$runner_plist"
      record_loaded "$runner_label" "$(runner_state)"
    fi
  fi
  retire_old_install
  note "start done"
}

job_pid() {
  local pid
  pid=$(launchctl print "system/$1" 2>/dev/null | awk '/^\tpid = / && !found { print $3; found = 1 }') || return 1
  [[ -n $pid ]] || return 1
  print -r -- "$pid"
}

process_started() {
  local started
  started=$(LC_ALL=C ps -o lstart= -p "$1" | sed 's/[[:space:]]*$//')
  [[ -n $started ]] || return 1
  LC_ALL=C date -j -f '%a %b %e %T %Y' "$started" +%s
}

utc_time() {
  date -u -r "$1" +%Y-%m-%dT%H:%M:%S
}

job_started_at() {
  local pid started
  pid=$(job_pid "$1") || return 1
  started=$(process_started "$pid") || return 1
  utc_time "$started"
}

ssh_ready_since() {
  as_user awk -v since="$1" '$1 >= since && $2 == "[info]" && $3 ~ /^host\./ && /SSH ready after [0-9]/ { found = 1 } END { exit !found }' "$2" 2>/dev/null
}

# In sand doctor's Routes table a route row reads "  NAME  TARGETS  warm N  max ..." and a script row "  NAME  TYPE  warm N".
# Output without the table is taken to keep a VM warm, as every entry of a sand older than the table did.
has_warm_runner() {
  local line
  [[ $'\n'$1 == *$'\n'Routes:* ]] || return 0
  for line in ${(f)1}; do
    [[ $line != '  '*'  warm '<1->(|'  max '*) ]] || return 0
  done
  return 1
}

duration_seconds() {
  local -A unit=(s 1 sec 1 second 1 seconds 1 m 60 min 60 minute 60 minutes 60 h 3600 hr 3600 hour 3600 hours 3600
    d 86400 day 86400 days 86400 w 604800 week 604800 weeks 604800 month 2592000 months 2592000)
  [[ $1 =~ '^([0-9]+)[[:space:]]*([a-z]+)$' && -n ${unit[${match[2]}]-} ]] || return 1
  print -r -- $(( match[1] * unit[${match[2]}] ))
}

# The longest poll interval sand can use: each github server's from the Routes table, the config's top-level pollInterval,
# and sand's default of 30s.
longest_poll() {
  local -a intervals
  local line interval seconds longest=30
  intervals=(${(f)"$(as_user awk '/^pollInterval:/ { v = $0; sub(/^pollInterval:[ \t]*/, "", v); sub(/[ \t]+#.*$/, "", v); gsub(/["\047]/, "", v); print v }' "$2" 2>/dev/null || true)"})
  for line in ${(f)1}; do
    [[ $line != *', polls every '* ]] || intervals+=("${line##*, polls every }")
  done
  for interval in $intervals; do
    seconds=$(duration_seconds "$interval") || continue
    (( seconds <= longest )) || longest=$seconds
  done
  print -r -- "$longest"
}

# The scheduler logs "no successful poll of SERVER ..." once no poll of a server has succeeded for 2.5 poll intervals,
# and "polls of SERVER succeed again" when one does. Prints the last warning not followed by its recovery.
failed_poll_since() {
  as_user awk -v since="$1" '
    $1 < since || $3 != "sand.scheduler" { next }
    $2 == "[warning]" && sub(/^.* no successful poll of /, "") { server = $0; sub(/ for [0-9][^(]*\([^)]*\)$/, "", server); failed[server] = "no successful poll of " $0; next }
    $2 == "[info]" && sub(/^.* polls of /, "") && sub(/ succeed again$/, "") { delete failed[$0] }
    END { for (server in failed) { print failed[server]; exit 0 } exit 1 }' "$2" 2>/dev/null
}

# Prints the time sand last replaced its VMs since $1: at a start, also after a reload or in its own process, or when it
# called a reload off, since the drain before that removed idle runners. A config taken without a reload replaces none.
served_since() {
  as_user awk -v since="$1" '$1 >= since && $2 == "[info]" && ($3 == "sand" && (/ === sand run start ===$/ || $4 == "running" && / running config .* sha256 [0-9a-f]+; program /) || $3 == "sand.reload" && / reload called off: /) { last = substr($1, 1, 19) } END { if (last == "") exit 1; print last }' "$2" 2>/dev/null
}

# Prints the time sand last loaded its config and keys since $1: at a start, or when it took a config without a reload.
loaded_since() {
  as_user awk -v since="$1" '$1 >= since && $2 == "[info]" && $3 == "sand" && (/ === sand run start ===$/ || / running config .* sha256 [0-9a-f]+; program /) { last = substr($1, 1, 19) } END { if (last == "") exit 1; print last }' "$2" 2>/dev/null
}

# Prints the time of the last "=== sand run start ===" line since $1, which comes after sand-launch.sh's wait.
run_started_since() {
  as_user awk -v since="$1" '$1 >= since && $2 == "[info]" && $3 == "sand" && / === sand run start ===$/ { last = substr($1, 1, 19) } END { if (last == "") exit 1; print last }' "$2" 2>/dev/null
}

# The longest verify waits for one pull, in seconds of wall time. An image is tens of gigabytes, and a slow registry or
# link can take hours.
readonly pull_limit=10800

# The prepare line comes whether or not the image needs a pull, so verify looks for the `tart pull IMAGE` that sand
# runs.
pulling_image() {
  ps -A -o ppid= -o command= | awk -v pid="$1" '$1 == pid && $2 ~ /(^|\/)tart$/ && $3 == "pull" { print $4; found = 1; exit } END { exit !found }'
}

# A warm runner logs "prepare source IMAGE failed: ..." and the on-demand scheduler "prepare image IMAGE failed: ...",
# and both try the pull again later. Prints the last such line since $1 for each image, as the image, a tab, and the
# line without its time, level and label.
pull_failed_since() {
  as_user awk -v since="$1" '
    $1 < since || $4 != "prepare" || $7 != "failed:" { next }
    ($2 == "[error]" && $5 == "source") || ($2 == "[warning]" && $5 == "image") { image = $6; sub(/^[^ ]+ [^ ]+ [^ ]+ /, ""); failed[image] = $0 }
    END { for (image in failed) { print image "\t" failed[image]; found = 1 } exit !found }' "$2" 2>/dev/null
}

# Succeeds while sand ($1) pulls an image, saying so once a minute, so that the caller does not count that time against
# --verify-timeout. A failed pull stops verify unless sand pulls that image again now or has it by now. Keeps its state
# in the caller's pull_image, pull_started and pull_noted.
pull_in_progress() {
  local pid=$1 since=$2 log_file=$3 image= failed line failed_image have elapsed
  image=$(pulling_image "$pid") || image=
  if failed=$(pull_failed_since "$since" "$log_file"); then
    have=$(as_user tart list --source oci --quiet 2>/dev/null) || have=
    for line in "${(@f)failed}"; do
      failed_image=${${line%%$'\t'*}#oci://}
      [[ $failed_image == "${image#oci://}" || $'\n'${have//oci:\/\//}$'\n' == *$'\n'"$failed_image"$'\n'* ]] && continue
      die "sand could not pull an image, so it cannot boot a VM from it, and tries again by itself; fix the cause and run --phase verify again. It logged: ${line#*$'\t'}"
    done
  fi
  [[ -n $image ]] || return 1
  if [[ $image != "$pull_image" ]]; then
    pull_image=$image
    pull_started=$(date +%s)
    pull_noted=0
    note "sand is pulling $image; verify waits for it without counting the time against --verify-timeout"
  fi
  elapsed=$(( $(date +%s) - pull_started ))
  (( elapsed < pull_limit )) || die "sand is still pulling $image after ${pull_limit}s; check the host's network and free disk, then run --phase verify again"
  if (( elapsed / 60 > pull_noted )); then
    pull_noted=$(( elapsed / 60 ))
    note "sand is still pulling $image after ${pull_noted}m"
  fi
}

# Counts from the time sand last replaced its VMs, since a reload keeps the process and its start time. A config taken
# without a reload replaces none, so an "SSH ready" line from before it still counts unless a reload was called off.
wait_for_ssh() {
  local log_file=$1 started since pid pull_image= pull_started=0 pull_noted=0 waited=0
  note "waiting up to ${verify_timeout}s for a VM that accepts ssh in $log_file, and longer while sand pulls an image"
  while true; do
    if started=$(job_started_at "$runner_label") && since=$(served_since "$started" "$log_file"); then
      if ssh_ready_since "$since" "$log_file"; then
        return 0
      fi
      if pid=$(job_pid "$runner_label") && pull_in_progress "$pid" "$since" "$log_file"; then
        sleep 10
        continue
      fi
    fi
    (( waited < verify_timeout )) || die "no 'SSH ready' line from $runner_label in $log_file after ${verify_timeout}s"
    sleep 10
    (( waited += 10 ))
  done
}

# With no warm runner nothing boots until a job waits, so verify instead waits until sand has run for 2.5 poll
# intervals (and a margin) holding the on-demand lock, without logging a failed poll.
wait_for_polls() {
  local log_file=$1 poll=$2 lock=$run_home/.local/state/sand/on-demand.lock
  local quiet=$(( (poll * 5 + 1) / 2 + 30 )) limit waited=0 pid started since failed problem ran pull_image= pull_started=0 pull_noted=0
  limit=$(( verify_timeout > quiet + 60 ? verify_timeout : quiet + 60 ))
  note "no runner is warm, so waiting up to ${limit}s for sand to poll GitHub for ${quiet}s without a failed poll in $log_file"
  while true; do
    problem="$runner_label is not running"
    if pid=$(job_pid "$runner_label") && started=$(process_started "$pid"); then
      since=$(utc_time "$started")
      if failed=$(failed_poll_since "$since" "$log_file"); then
        die "sand cannot read GitHub's queue; it logged: $failed"
      fi
      if pull_in_progress "$pid" "$since" "$log_file"; then
        sleep 10
        continue
      fi
      if [[ -n $pull_image ]]; then
        # sand runs `tart list` between two pulls, so one tick without a pull is not yet the end of them.
        pull_image=
        sleep 10
        continue
      fi
      if ! ran=$(run_started_since "$since" "$log_file"); then
        problem="no '=== sand run start ===' line in $log_file since $runner_label started"
      elif [[ $(as_user cat "$lock" 2>/dev/null) != "$pid" ]]; then
        problem="$lock does not hold the pid of $runner_label, so it serves no on-demand runner"
      elif (( $(date +%s) - $(date -j -u -f '%Y-%m-%dT%H:%M:%S' "$ran" +%s) < quiet )); then
        problem="$runner_label did not keep running for ${quiet}s"
      else
        return 0
      fi
    fi
    (( waited < limit )) || die "$problem after ${limit}s"
    sleep 10
    (( waited += 10 ))
  done
}

phase_verify() {
  local config log_file=$run_home/Library/Logs/sand.log job_state anchor_rules rule routes problems state
  config=$(job_config)
  require_match --verify-timeout "$verify_timeout" '^[0-9]+$'
  if config_sets "$run_user" "$config" privateKeyCommand; then
    note "sand doctor, which loads each key and so runs each privateKeyCommand as $run_user"
  else
    note "sand doctor"
  fi
  as_user sand doctor --config "$config"
  if imds_block_required || [[ -f $pf_plist ]]; then
    pf_enabled || die "pf is not enabled; see /var/log/sand-pf-guest-imds.log"
    anchor_rules=$(pfctl -a "$pf_anchor" -sr 2>/dev/null) || true
    for rule in $pf_block_rules; do
      [[ $'\n'$anchor_rules$'\n' == *$'\n'"$rule"$'\n'* ]] || die "the pf rule '$rule' is not loaded in anchor $pf_anchor; see /var/log/sand-pf-guest-imds.log"
    done
    pf_marker_fresh || die "$pf_marker is missing or stale, so $runner_label will refuse to start sand; see /var/log/sand-pf-guest-imds.log"
    imds_block_required || die "$runner_plist does not set SAND_REQUIRE_GUEST_IMDS_BLOCK to 1; re-run the install phase with --block-imds"
  fi
  job_state=$(launchctl print "system/$runner_label" 2>/dev/null) || true
  [[ $job_state =~ $'(^|\n)[[:space:]]*state = running' ]] || die "$runner_label is not running; see launchctl print system/$runner_label and $run_home/Library/Logs/sand-launchd.log"
  if state=$(runner_drain_state); then
    [[ $state == draining ]] || die "$runner_label has drained to a stop and serves nothing; run --phase start to serve again"
    die "$runner_label is draining to a stop and takes no new jobs; run --phase stop to finish, or --phase start --restart to serve again now"
  fi
  local yml_sha
  yml_sha=$(user_file_sha "$run_user" "$config")
  if runner_watches_config && [[ $(running_sand) != "$yml_sha "* ]] && problems=$(sand_rejected "$yml_sha"); then
    die "sand did not apply $config and keeps serving its old config; it reported:"$'\n'"$problems"
  fi
  routes=$(as_user sand validate --config "$config") || { print -u2 -r -- "$routes"; die "sand validate failed for $config"; }
  if has_warm_runner "$routes"; then
    wait_for_ssh "$log_file"
  else
    wait_for_polls "$log_file" "$(longest_poll "$routes" "$config")"
  fi
  retire_old_install
  : >"$state_dir/ready"
  note "verify done"
}

[[ -z $ssm_prefix || -z $secrets_prefix ]] || die "--ssm-prefix and --secrets-prefix cannot be used together; give one of them"
(( restart == 0 || reload == 0 )) || die "--restart and --reload cannot be used together; give one of them"
require_match --reload-timeout "$reload_timeout" '^[0-9]+$'
require_match --stop-timeout "$stop_timeout" '^[0-9]+$'
[[ $phase != stop ]] || (( restart == 0 && reload == 0 && reload_timeout == 0 )) || die "--phase stop takes none of --restart, --reload and --reload-timeout; it only drains sand and takes it out"
[[ $key_route == (file|command) ]] || die "--key-route must be file or command, not $key_route"
[[ $key_route == file || -z $key_secret ]] || die "--key-secret reads the key into a file, which --key-route command never writes; leave it out and name that secret in the config's privateKeyCommand"
[[ -z $key_secret$config_secret || -z $ssm_prefix$secrets_prefix ]] || die "--key-secret and --config-secret cannot be used with --ssm-prefix or --secrets-prefix; --secrets-prefix is the short form of both"
case $phase in
  install|start|verify|stop) ;;
  configure|all) select_store ;;
  *) usage >&2; die "unknown phase $phase" ;;
esac

prepare
case $phase in
  install) phase_install; note_pending_restart ;;
  configure) phase_configure; note_pending_restart ;;
  start) phase_start ;;
  verify) phase_verify ;;
  stop) phase_stop ;;
  all)
    check_install_options
    read_store
    refuse_unasked_restart
    phase_install
    phase_configure
    phase_start
    phase_verify
    ;;
esac
