import Foundation

// The guest half of the tool cache disks: one fixed script that sand runs over SSH once the VM answers and before
// preRun, after a `set --` line naming the caches sand attached. Every outside effect comes from a variable with a
// default, so a test can point the script at a folder of its own: SAND_TC_ROOT prefixes every absolute path, and HOME,
// the sudo and diskutil commands, the wait for the volumes and the login shell can be replaced.
enum ToolCacheGuest {
    static let marker = ".sand-tool-cache"

    static func volumeName(for name: String) -> String {
        "SandToolCache-\(name)"
    }

    // Exit codes the warning turns into words. A cache the guest cannot use is reported on its own line instead, so one
    // bad cache never takes the others down. 1, 2, 126, 127 and 255 are bash's and ssh's own.
    enum Exit: Int32 {
        case noFolder = 6
        case loginFile = 7
    }

    // What the step gets about one attached cache.
    struct Cache: Equatable, Sendable {
        let name: String
        // The tool-cache entries its lock file records, as <tool>/<version>/<arch>, each with @<minimum macOS> when
        // known, or nil to link every entry of an image sand did not build, which is the operator's own.
        let entries: [String]?
        // The Python framework versions sand's own Python step installed, as Python.framework/<x.y>.
        let frameworks: [String]
        let env: [String: String]
        let commands: [String: String]

        init(name: String, entries: [String]?, frameworks: [String] = [], env: [String: String] = [:], commands: [String: String] = [:]) {
            self.name = name
            self.entries = entries
            self.frameworks = frameworks
            self.env = env
            self.commands = commands
        }
    }

    // Every value goes into the script in single quotes and is read back split at spaces, so a value with a quote, a
    // space or a control character is left out. The config validator already allows none of them.
    static func arguments(_ caches: [Cache]) -> String {
        var words: [String] = []
        for cache in caches where isWord(cache.name) {
            words += ["cache", cache.name]
            if let entries = cache.entries {
                words += entries.filter(isEntry).flatMap { ["entry", $0] }
            } else {
                words.append("all")
            }
            words += cache.frameworks.filter(isWord).flatMap { ["framework", $0] }
            words += cache.env.keys.sorted().filter { name in
                let value = cache.env[name] ?? ""
                return isWord(name) && (value.isEmpty || isWord(value))
            }.flatMap { ["env", $0, cache.env[$0] ?? ""] }
            words += cache.commands.keys.sorted().filter { isWord($0) && isWord(cache.commands[$0] ?? "") }.flatMap { ["command", $0, cache.commands[$0] ?? ""] }
        }
        return "set --" + words.map { " '\($0)'" }.joined()
    }

    static func command(_ caches: [Cache]) -> String {
        arguments(caches) + "\n" + script
    }

    private static func isWord(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value < 0x7f && $0 != "'" && $0 != "\\" }
    }

    static func isEntry(_ text: String) -> Bool {
        let halves = text.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let parts = halves[0].split(separator: "/", omittingEmptySubsequences: false)
        let minimum = halves.count == 1 || (!halves[1].isEmpty && halves[1].allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") })
        return minimum && parts.count == 3 && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0)) }
        }
    }

    // GitHub's Ruby builds load Homebrew libraries by absolute path, and which ones differs from build to build. Base
    // macOS may lack otool, so grep reads the paths out of the files. The builder and the job guest share this text.
    static let rubyFormulas = #"""
RUBY_LIBS='/opt/homebrew/opt/[A-Za-z0-9@._+-]*/[A-Za-z0-9@._+/-]*\.dylib'
# The Homebrew formulas the Ruby build in $1 loads, or with a second argument those missing under $R. A path that
# is only text in a file, not a load command, counts as needed all the same.
ruby_formulas() {
  {
    grep -aoh "$RUBY_LIBS" "$1/bin/ruby" "$1/lib/"*.dylib
    find "$1/lib/ruby" -name '*.bundle' -type f -exec grep -aoh "$RUBY_LIBS" {} +
  } 2> /dev/null | sort -u | while IFS= read -r lib; do
    [ -n "${2:-}" ] && [ -e "$R$lib" ] && continue
    f=${lib#/opt/homebrew/opt/}
    printf '%s\n' "${f%%/*}"
  done | sort -u | tr '\n' ' ' | sed 's/ $//'
}
# "a b c" as "a, b and c".
listed() { printf '%s' "$1" | sed 's| |, |g; s|\(.*\), |\1 and |'; }
"""#

    // What Tart's guest agent does at boot when only one disk holds APFS, which a cache disk prevents: find the disk of
    // the APFS physical store of /, repair its partition map and grow the container into the space after it. It needs
    // say, limit, DISKUTIL, PLUTIL and SUDO, notes what stops it in grow_note, and never fails. The builder and the job
    // guest share this text.
    static let growRoot = #"""
grow_root() {
  grow_note=
  store=
  for mp in / /System/Volumes/Data; do
    store=$(limit 30 "$DISKUTIL" info -plist "$mp" 2> /dev/null | "$PLUTIL" -extract APFSPhysicalStores.0.APFSPhysicalStore raw - 2> /dev/null)
    [ -n "$store" ] && break
  done
  if [ -z "$store" ]; then
    grow_note="the APFS physical store of / cannot be found"
    say "disk note $grow_note"
    return 0
  fi
  disk=${store%s*}
  list=$(limit 30 "$DISKUTIL" list -plist "$disk" 2> /dev/null)
  get() { printf '%s' "$list" | "$PLUTIL" -extract "$1" raw - 2> /dev/null; }
  size=$(get AllDisksAndPartitions.0.Size)
  n=$(get AllDisksAndPartitions.0.Partitions)
  used=0
  i=0
  while [ "$i" -lt "${n:-0}" ]; do
    used=$((used + $(get "AllDisksAndPartitions.0.Partitions.$i.Size")))
    i=$((i + 1))
  done
  if [ $((${size:-0} - used)) -le 40960 ]; then
    say "disk unchanged"
    return 0
  fi
  last=$(get "AllDisksAndPartitions.0.Partitions.$((n - 1)).DeviceIdentifier")
  if [ "$last" != "$store" ]; then
    grow_note="$last ($(get "AllDisksAndPartitions.0.Partitions.$((n - 1)).Content")) follows the APFS container $store, so it cannot grow"
    say "disk note $grow_note"
    return 0
  fi
  if ! "$SUDO" -n true > /dev/null 2>&1; then
    grow_note="sudo -n does not work"
    say "disk note $grow_note"
    return 0
  fi
  before=$(get "AllDisksAndPartitions.0.Partitions.$((n - 1)).Size")
  yes | limit 120 "$SUDO" -n "$DISKUTIL" repairDisk "$disk" > /dev/null 2>&1
  if ! limit 300 "$SUDO" -n "$DISKUTIL" apfs resizeContainer "$store" 0 > /dev/null 2>&1; then
    grow_note="diskutil apfs resizeContainer $store 0 failed"
    say "disk note $grow_note"
    return 0
  fi
  list=$(limit 30 "$DISKUTIL" list -plist "$disk" 2> /dev/null)
  say "disk grew $store from=$before to=$(get "AllDisksAndPartitions.0.Partitions.$((n - 1)).Size")"
}
"""#

    // Run before the link step whenever a cache disk is attached, since then Tart's agent leaves the guest's disk as the
    // image had it.
    static let growScript = #"""
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
SUDO=${SAND_TC_SUDO:-sudo}
DISKUTIL=${SAND_TC_DISKUTIL:-diskutil}
SW_VERS=${SAND_TC_SW_VERS:-sw_vers}
PLUTIL=${SAND_TC_PLUTIL:-plutil}
say() { printf 'SAND_TC %s\n' "$*"; }
limit() { /usr/bin/perl -e '$s = shift @ARGV; alarm $s; exec @ARGV or exit 127' "$@"; }
\#(growRoot)
grow_root
exit 0
"""#

    enum Grow: Equatable, Sendable {
        case grew(store: String, from: Int64?, to: Int64?)
        case unchanged
        case note(String)

        init?(stdout: String) {
            for line in stdout.split(whereSeparator: \.isNewline) {
                guard let rest = Substring(line).strip("SAND_TC disk ") else {
                    continue
                }
                if rest == "unchanged" {
                    self = .unchanged
                } else if let note = Substring(rest).strip("note ") {
                    self = .note(note)
                } else if let grew = Substring(rest).strip("grew ") {
                    let fields = grew.split(separator: " ")
                    func bytes(_ name: String) -> Int64? {
                        fields.first { $0.hasPrefix("\(name)=") }.flatMap { Int64($0.dropFirst(name.count + 1)) }
                    }
                    self = .grew(store: fields.first.map(String.init) ?? "", from: bytes("from"), to: bytes("to"))
                } else {
                    continue
                }
                return
            }
            return nil
        }

        // What the image's facts keep: ok, or what stops the growth.
        var fact: String {
            if case .note(let note) = self {
                return note
            }
            return "ok"
        }

        // A note that says what the image is, as against one a slow or failing diskutil gave on one boot, which the next
        // boot may not repeat.
        static func describesImage(_ fact: String) -> Bool {
            fact == "sudo -n does not work" || fact.contains(" follows the APFS container ")
        }
    }

    // Paths are judged after following links, the way a job would reach them. The builder's end-of-build checks and the
    // job guest share this text, so both judge a path the same way.
    static let resolve = #"""
# Paths are judged after following links, the way a job would reach them: a folder through cd -P, a file through
# its folder and then its own link, followed at most 8 times. Prints the real path and returns 0; for a path that
# does not exist, prints its longest existing leading folder's real path with the rest as written and returns 2;
# returns 1 when the links go round too often.
real_dir() { (cd -P "$1" 2> /dev/null && pwd -P); }
resolve() {
  p=$1
  hops=0
  while present "$p"; do
    if [ -d "$p" ]; then
      real_dir "$p"
      return
    fi
    d=$(real_dir "$(dirname "$p")") || return 1
    p=$d/$(basename "$p")
    if [ ! -L "$p" ]; then
      printf '%s\n' "$p"
      return 0
    fi
    hops=$((hops + 1))
    [ "$hops" -le 8 ] || return 1
    t=$(readlink "$p") || return 1
    case $t in /*) p=$t ;; *) p=$d/$t ;; esac
  done
  rest=
  while [ ! -d "$p" ]; do
    rest=/$(basename "$p")$rest
    p=$(dirname "$p")
  done
  printf '%s%s\n' "$(real_dir "$p")" "$rest"
  return 2
}
"""#

    static let script = #"""
set -u
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
R=${SAND_TC_ROOT:-}
SUDO=${SAND_TC_SUDO:-sudo}
DISKUTIL=${SAND_TC_DISKUTIL:-diskutil}
SW_VERS=${SAND_TC_SW_VERS:-sw_vers}
WAIT=${SAND_TC_WAIT:-30}
LOGIN_SHELL=${SAND_TC_LOGIN_SHELL:-/bin/bash}
: "${HOME:?}"
SENTINEL='# sand: tool cache disk'
ENV_SENTINEL='# sand: tool cache env'
BIN=$HOME/.sand/tool-cache-bin
NL='
'

say() { printf 'SAND_TC %s\n' "$*"; }
note() { say "note $*"; }
stop() { code=$1; shift; printf '%s\n' "$*" >&2; exit "$code"; }
present() { [ -e "$1" ] || [ -L "$1" ]; }
\#(rubyFormulas)
# diskutil can wait on a dialog nobody sees, so it gets an alarm.
limit() { /usr/bin/perl -e '$s = shift @ARGV; alarm $s; exec @ARGV or exit 127' "$@"; }

# The caches sand attached, in the VM's order, and one line in spec per value each gives: the tool-cache entries its
# lock file records, or "all" for an image sand did not build, the Python frameworks sand's own step installed, its
# env and its commands. sand checked every value on the Mac to characters without spaces or quotes.
caches=
spec=
c=
while [ $# -gt 0 ]; do
  case $1 in
    cache) [ $# -ge 2 ] || break; c=$2; caches="$caches $2"; shift 2 ;;
    all) spec="$spec$c all$NL"; shift ;;
    entry | framework) [ $# -ge 2 ] || break; spec="$spec$c $1 $2$NL"; shift 2 ;;
    env | command) [ $# -ge 3 ] || break; spec="$spec$c $1 $2 $3$NL"; shift 3 ;;
    *) shift ;;
  esac
done
values() { printf '%s' "$spec" | sed -n "s/^$1 $2 //p"; }
lists_all() { printf '%s' "$spec" | grep -qx "$1 all"; }
vol() { printf '%s/Volumes/SandToolCache-%s' "$R" "$1"; }
# An empty folder at the mount point is not the volume.
arrived() { a=$(vol "$1"); [ -f "$a/.sand-tool-cache" ] || [ -d "$a/hostedtoolcache" ] || [ -d "$a/actionarchivecache" ]; }
all_arrived() { for a in $caches; do arrived "$a" || return 1; done; return 0; }

waited=0
while ! all_arrived && [ "$waited" -lt "$WAIT" ]; do
  sleep 1
  waited=$((waited + 1))
done

available=
for c in $caches; do
  V=$(vol "$c")
  how=by-itself
  out=
  if ! arrived "$c"; then
    how=diskutil
    if ! out=$(limit 60 "$DISKUTIL" mount "SandToolCache-$c" 2>&1); then
      how=sudo-diskutil
      out=$(limit 60 "$SUDO" -n "$DISKUTIL" mount "SandToolCache-$c" 2>&1)
    fi
  fi
  if ! arrived "$c"; then
    last=$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | tr -d '\r')
    say "mount=$c failed: ${last:-SandToolCache-$c did not appear within ${WAIT}s}"
    say "cache $c unavailable not-mounted SandToolCache-$c did not appear within ${WAIT}s, and diskutil mount did not mount it"
    continue
  fi
  say "mount=$c ok"
  M=$V/.sand-tool-cache
  if [ ! -f "$M" ]; then
    say "cache $c unavailable no-marker $V has no .sand-tool-cache file"
    continue
  fi
  layout=$(head -n 1 "$M" 2> /dev/null | tr -cd '0-9')
  if [ -n "$layout" ] && [ "$layout" -gt 1 ]; then
    say "cache $c unavailable newer-layout the disk's layout version is $layout, and this sand reads version 1"
    continue
  fi
  marked=$(sed -n 's/^name=//p' "$M" 2> /dev/null | head -n 1 | tr -cd 'A-Za-z0-9-')
  if [ -n "$marked" ] && [ "$marked" != "$c" ]; then
    say "cache $c unavailable other-cache $marked"
    continue
  fi
  # Files on the volume belong to the user that built it; another user can read them but cannot install into them.
  builder=$(sed -n 's/^uid=//p' "$M" 2> /dev/null | head -n 1 | tr -cd '0-9')
  if [ -n "$builder" ] && [ "$builder" != "$(id -u)" ]; then
    note "tool cache $c was built by uid $builder and this job runs as uid $(id -u), so it can read the cached tools but not install into them, such as pip into Python's framework"
  fi
  available="$available $c"
  spec="$spec$c mounted $how$NL"
done

if [ -z "$available" ]; then
  say "linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0"
  exit 0
fi

envs=$("$LOGIN_SHELL" -lc 'printf "\nSAND_TC_ENV_TC=%s\nSAND_TC_ENV_AGENT=%s\nSAND_TC_ENV_AC=%s\nSAND_TC_ENV_PATH=%s\n" "${RUNNER_TOOL_CACHE:-}" "${AGENT_TOOLSDIRECTORY:-}" "${ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE:-}" "${PATH:-}"' < /dev/null 2> /dev/null)
named() { printf '%s\n' "$envs" | sed -n "s/^SAND_TC_ENV_$1=//p" | tail -n 1; }
named_tc=$(named TC)
named_agent=$(named AGENT)
named_ac=$(named AC)
login_path=$(named PATH)

if [ -d "$R/Users/runner" ]; then base=$R/Users/runner; else base=$HOME; fi
tc=${named_tc:-$named_agent}
append_tc=0
if [ -z "$tc" ]; then
  tc=$base/hostedtoolcache
  append_tc=1
fi
ac=$named_ac
append_ac=0
if [ -z "$ac" ]; then
  ac=$base/actionarchivecache
  append_ac=1
fi

# sudo only makes a folder that is not there: one the image already has stays its owner's.
made() {
  if [ ! -e "$1" ] && ! mkdir -p "$1" 2> /dev/null; then
    "$SUDO" -n mkdir -p "$1" > /dev/null 2>&1 && "$SUDO" -n chown "$(id -un)" "$1" > /dev/null 2>&1
  fi
  [ -d "$1" ] && [ -w "$1" ]
}
mk() { made "$1" || stop 6 "the folder $1 cannot be made or written to"; }
mk "$tc"
mk "$ac"

\#(ToolCacheGuest.resolve)
inside() { case $1 in "$VR" | "$VR"/*) return 0 ;; esac; return 1; }

# What each cache exports, decided before the login file is written: the first cache to set a variable or give a
# command wins, and a value under ${volume} that leads out of the volume is never exported.
exports=
exported=' '
given=
for c in $available; do
  V=$(vol "$c")
  VR=$(real_dir "$V")
  vars=0
  cmds=0
  while read -r name value; do
    [ -n "$name" ] || continue
    case $exported in *" $name "*) continue ;; esac
    case $value in
      '${volume}'*)
        path=$V${value#'${volume}'}
        real=$(resolve "$path")
        if [ $? -eq 1 ] || ! inside "$real"; then
          note "tool cache $c: $name leads outside the volume; it was not exported"
          continue
        fi
        value=$path
        ;;
    esac
    exports="${exports}export $name='$value'$NL"
    exported="$exported$name "
    vars=$((vars + 1))
  done << EOF
$(values "$c" env)
EOF
  while read -r cmd value; do
    [ -n "$cmd" ] || continue
    lower=$(printf '%s' "$cmd" | tr '[:upper:]' '[:lower:]')
    earlier=$(printf '%s' "$given" | awk -v n="$lower" '$1 == n { print $2; exit }')
    file=$(resolve "$V${value#'${volume}'}")
    found=$?
    if [ -n "$earlier" ]; then
      note "tool cache $c: command $cmd is already given by $earlier; this one was not added"
    elif [ "$found" -eq 2 ]; then
      note "tool cache $c: command $cmd is missing in this clone; it was not added"
    elif case $file in *[[:cntrl:]]*) true ;; *) false ;; esac; then
      note "tool cache $c: command $cmd leads to a file whose name holds a control character; it was not added"
    elif [ "$found" -ne 0 ] || ! inside "$file"; then
      note "tool cache $c: command $cmd leads outside the volume; it was not added"
    elif [ ! -f "$file" ] || [ ! -x "$file" ]; then
      note "tool cache $c: command $cmd is not an executable file in this clone; it was not added"
    else
      given="$given$lower $c $cmd $file$NL"
      cmds=$((cmds + 1))
    fi
  done << EOF
$(values "$c" command)
EOF
  spec="$spec$c exported $vars $cmds$NL"
done

login=$HOME/.bash_profile
for name in .bash_profile .bash_login .profile; do
  if [ -f "$HOME/$name" ]; then
    login=$HOME/$name
    break
  fi
done
appended=
if [ "$append_tc" = 1 ] || [ "$append_ac" = 1 ]; then
  if ! grep -qxF "$SENTINEL" "$login" 2> /dev/null; then
    {
      printf '\n%s\n' "$SENTINEL"
      if [ "$append_tc" = 1 ]; then
        printf "export RUNNER_TOOL_CACHE='%s'\nexport AGENT_TOOLSDIRECTORY='%s'\n" "$tc" "$tc"
      fi
      if [ "$append_ac" = 1 ]; then
        printf "export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='%s'\n" "$ac"
      fi
    } 2> /dev/null >> "$login" || stop 7 "cannot append the exports to $login"
    appended=$login
  fi
fi
# The commands folder goes at the end of PATH, and an empty PATH gains no empty entry, which would mean the current
# folder. The login file only ever names that folder, never a path a link leads to.
if [ -n "$exports$given" ] && ! grep -qxF "$ENV_SENTINEL" "$login" 2> /dev/null; then
  {
    printf '\n%s\n%s' "$ENV_SENTINEL" "$exports"
    [ -z "$given" ] || printf '%s\n' "export PATH=\"\${PATH:+\$PATH:}\"'$BIN'"
  } 2> /dev/null >> "$login" || stop 7 "cannot append the exports to $login"
  appended=$login
fi

t_tools=0
t_python=0
t_frameworks=0
t_actions=0
t_kept=0
t_shadowed=0
t_failed=0
link() {
  if ln -s "$1" "$2" 2> /dev/null; then
    return 0
  fi
  failed=$((failed + 1))
  return 1
}
# An entry that is already there wins: the image's own is kept, and one a cache listed earlier linked shadows this one.
taken() {
  case $(readlink "$1" 2> /dev/null) in
    "$V"/*) kept=$((kept + 1)) ;;
    "$R/Volumes/SandToolCache-"*) shadowed=$((shadowed + 1)) ;;
    *) kept=$((kept + 1)) ;;
  esac
}
entries_of() {
  if lists_all "$1"; then
    e=$(vol "$1")/hostedtoolcache
    for d in "$e"/*/*/*; do
      [ -d "$d" ] && printf '%s\n' "${d#"$e"/}"
    done
  else
    values "$1" usable
  fi
}
# An entry runs on this guest when its minimum macOS is not newer than the guest's, by major and minor. A guest whose
# version cannot be read links every entry, as before.
macos=$("$SW_VERS" -productVersion 2> /dev/null | head -n 1 | tr -cd '0-9.')
runs_here() {
  [ -n "$macos" ] || return 0
  need_major=${1%%.*}
  need_minor=0
  case $1 in *.*) need_minor=${1#*.}; need_minor=${need_minor%%.*} ;; esac
  have_major=${macos%%.*}
  have_minor=0
  case $macos in *.*) have_minor=${macos#*.}; have_minor=${have_minor%%.*} ;; esac
  [ "${have_major:-0}" -gt "${need_major:-0}" ] || { [ "${have_major:-0}" -eq "${need_major:-0}" ] && [ "${have_minor:-0}" -ge "${need_minor:-0}" ]; }
}
# The listed entries this guest can run go to spec as usable; the others are named in one note per cache.
sort_entries() {
  left=
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    entry=${e%%@*}
    need=
    case $e in *@*) need=${e#*@} ;; esac
    if [ -n "$need" ] && ! runs_here "$need"; then
      rest=${entry#*/}
      left="$left, ${entry%%/*} ${rest%%/*} (needs $need)"
      continue
    fi
    spec="$spec$1 usable $entry$NL"
  done << EOF
$(values "$1" entry)
EOF
  [ -z "$left" ] || note "tool cache $1 left out for macOS $macos: ${left#, }"
}
frameworks_of() {
  if lists_all "$1"; then
    for d in "$(vol "$1")/Library/Frameworks/$2/Versions"/*; do
      [ "${d##*/}" != Current ] && [ -d "$d" ] && printf '%s\n' "${d##*/}"
    done
  else
    values "$1" framework | awk -F / -v f="$2" '$1 == f { print $2 }'
  fi
}
holding() {
  n=0
  for o in $available; do
    [ -d "$(vol "$o")/$1" ] && n=$((n + 1))
  done
  echo "$n"
}

# Python's macOS builds are installer packages: the framework lives in /Library/Frameworks, and the tool cache entry
# only links into it. A framework version the guest already has wins, and so do the entries that use it; with several
# caches each version comes from the first that has it. Only Python.framework and PythonT.framework go onto the
# guest's system-wide framework path, and only the versions sand's own Python step installed.
framework_of() {
  for archdir in "$1"/*; do
    [ -d "$archdir" ] || continue
    target=$(readlink "$archdir/bin" 2> /dev/null) || continue
    case $target in
      /Library/Frameworks/*.framework/Versions/*)
        rest=${target#/Library/Frameworks/}
        v=${rest#*/Versions/}
        printf '%s/%s\n' "${rest%%/*}" "${v%%/*}"
        return 0
        ;;
    esac
  done
  return 0
}
fwg=$R/Library/Frameworks
pytc=$R/Users/runner/hostedtoolcache
owners=' '
made_fw=
python_checked=
python_ok() {
  if [ -z "$python_checked" ]; then
    python_checked=no
    if [ ! -d "$R/Users/runner" ]; then
      note "tool cache: python skipped: /Users/runner does not exist, and setup-python on macOS looks only in /Users/runner/hostedtoolcache"
    elif ! "$SUDO" -n /usr/bin/id -u > /dev/null 2>&1; then
      note "tool cache: python skipped: sudo -n does not work for this user, and linking a framework into /Library/Frameworks needs it"
    elif ! mkdir -p "$pytc/Python" 2> /dev/null; then
      note "tool cache: python skipped: cannot make $pytc/Python"
    else
      python_checked=yes
    fi
  fi
  [ "$python_checked" = yes ]
}
link_python() {
  fwv=$V/Library/Frameworks
  refused=0
  wanted=0
  for fw in Python.framework PythonT.framework; do
    allowed=$(frameworks_of "$c" "$fw")
    for vdir in "$fwv/$fw"/Versions/*; do
      [ "${vdir##*/}" != Current ] && [ -d "$vdir" ] || continue
      if printf '%s\n' "$allowed" | grep -qxF "${vdir##*/}"; then wanted=1; else refused=1; fi
    done
  done
  [ "$refused" = 0 ] || note "tool cache $c: Python framework skipped; only frameworks sand's own Python step installed are linked"
  pythons=$(entries_of "$c" | sed -n 's|^Python/\([^/]*\)/.*|\1|p' | sort -u)
  [ "$wanted" = 1 ] || [ -n "$pythons" ] || return 0
  python_ok || return 0
  for fw in Python.framework PythonT.framework; do
    allowed=$(frameworks_of "$c" "$fw")
    [ -n "$allowed" ] && [ -d "$fwv/$fw" ] || continue
    if ! present "$fwg/$fw"; then
      whole=1
      for vdir in "$fwv/$fw"/Versions/*; do
        [ "${vdir##*/}" != Current ] && [ -d "$vdir" ] || continue
        printf '%s\n' "$allowed" | grep -qxF "${vdir##*/}" || whole=0
      done
      for o in $available; do
        [ "$o" != "$c" ] && [ -d "$(vol "$o")/Library/Frameworks/$fw" ] && [ -n "$(frameworks_of "$o" "$fw")" ] && whole=0
      done
      if [ "$whole" = 1 ]; then
        if "$SUDO" -n mkdir -p "$fwg" > /dev/null 2>&1 && "$SUDO" -n ln -s "$fwv/$fw" "$fwg/$fw" > /dev/null 2>&1; then
          for v in $allowed; do
            [ -d "$fwv/$fw/Versions/$v" ] || continue
            owners="$owners$fw/$v=$c "
            frameworks=$((frameworks + 1))
          done
        else
          failed=$((failed + 1))
        fi
        continue
      fi
      if ! "$SUDO" -n mkdir -p "$fwg/$fw/Versions" > /dev/null 2>&1; then
        failed=$((failed + 1))
        continue
      fi
      made_fw="$made_fw $fw"
    fi
    for v in $allowed; do
      [ -d "$fwv/$fw/Versions/$v" ] || continue
      if present "$fwg/$fw/Versions/$v"; then
        case $(readlink "$fwg/$fw/Versions/$v" 2> /dev/null) in
          "$V"/*) owners="$owners$fw/$v=$c "; kept=$((kept + 1)) ;;
          "$R/Volumes/SandToolCache-"*) shadowed=$((shadowed + 1)) ;;
          *) owners="$owners$fw/$v=image "; kept=$((kept + 1)) ;;
        esac
      elif "$SUDO" -n ln -s "$fwv/$fw/Versions/$v" "$fwg/$fw/Versions/$v" > /dev/null 2>&1; then
        owners="$owners$fw/$v=$c "
        frameworks=$((frameworks + 1))
      else
        failed=$((failed + 1))
      fi
    done
  done
  for version in $pythons; do
    verdir=$V/hostedtoolcache/Python/$version
    [ -d "$verdir" ] || continue
    if present "$pytc/Python/$version"; then
      taken "$pytc/Python/$version"
      continue
    fi
    owner=$(framework_of "$verdir")
    if [ -n "$owner" ]; then
      case $(printf '%s' "$owners" | tr ' ' '\n' | awk -F = -v k="$owner" '$1 == k { print $2; exit }') in
        "$c") ;;
        image) kept=$((kept + 1)); continue ;;
        "") failed=$((failed + 1)); continue ;;
        *) shadowed=$((shadowed + 1)); continue ;;
      esac
    fi
    link "$verdir" "$pytc/Python/$version" && python=$((python + 1))
  done
}

# GitHub's Ruby builds have /Users/runner/hostedtoolcache/Ruby/<version>/arm64 compiled in, and ruby/setup-ruby on
# macOS looks only there, whatever folder the login shell names.
rtc=$R/Users/runner/hostedtoolcache/Ruby
ruby_checked=
link_ruby() {
  rubies=$(entries_of "$c" | sed -n 's|^Ruby/\([^/]*\)/.*|\1|p' | sort -u)
  [ -n "$rubies" ] || return 0
  if [ -z "$ruby_checked" ]; then
    ruby_checked=yes
    if ! made "$rtc"; then
      ruby_checked=no
      note "tool cache: ruby skipped: /Users/runner/hostedtoolcache/Ruby cannot be made or written to, and ruby/setup-ruby looks only there"
    fi
  fi
  [ "$ruby_checked" = yes ] || return 0
  for version in $rubies; do
    verdir=$V/hostedtoolcache/Ruby/$version
    [ -d "$verdir" ] || continue
    if present "$rtc/$version"; then
      taken "$rtc/$version"
      continue
    fi
    # Linked all the same: a download by setup-ruby would need the same libraries.
    missing=$(ruby_formulas "$verdir/arm64" missing)
    [ -z "$missing" ] || note "tool cache $c: ruby $version needs Homebrew $(listed "$missing"), which this guest does not have"
    link "$verdir" "$rtc/$version" && tools=$((tools + 1))
  done
}

# With one cache holding a repository, its whole folder is linked; with several, a real folder with a link per archive,
# the first listed winning.
link_actions() {
  for repodir in "$V"/actionarchivecache/*; do
    [ -d "$repodir" ] || continue
    repo=${repodir##*/}
    if ! present "$ac/$repo"; then
      if [ "$(holding "actionarchivecache/$repo")" -le 1 ]; then
        if link "$repodir" "$ac/$repo"; then
          for archive in "$repodir"/*.tar.gz; do
            [ -f "$archive" ] && actions=$((actions + 1))
          done
        fi
        continue
      fi
      mkdir "$ac/$repo" 2> /dev/null || { failed=$((failed + 1)); continue; }
    fi
    if [ -d "$ac/$repo" ] && [ ! -L "$ac/$repo" ]; then
      for archive in "$repodir"/*.tar.gz; do
        [ -f "$archive" ] || continue
        if present "$ac/$repo/${archive##*/}"; then
          taken "$ac/$repo/${archive##*/}"
        else
          link "$archive" "$ac/$repo/${archive##*/}" && actions=$((actions + 1))
        fi
      done
    else
      for archive in "$repodir"/*.tar.gz; do
        [ -f "$archive" ] && taken "$ac/$repo"
      done
    fi
  done
}

# A folder of the volume that is itself a link could lead out of the volume into this guest's own files, so nothing
# under it is linked.
is_linked() { case $linked in *" $1 "*) return 0 ;; esac; return 1; }
for c in $available; do
  V=$(vol "$c")
  lists_all "$c" || sort_entries "$c"
  tools=0
  python=0
  frameworks=0
  actions=0
  kept=0
  shadowed=0
  failed=0
  seen=' '
  linked=' '
  for d in hostedtoolcache Library Library/Frameworks actionarchivecache; do
    if [ -L "$V/$d" ]; then
      linked="$linked$d "
      note "tool cache $c: $d is a link, which could lead out of the volume; nothing under it was linked"
    fi
  done
  if ! is_linked hostedtoolcache; then
    while IFS= read -r e; do
      [ -n "$e" ] || continue
      tool=${e%%/*}
      rest=${e#*/}
      version=${rest%%/*}
      case $tool in Python | Ruby) continue ;; esac
      [ -d "$V/hostedtoolcache/$tool/$version/${rest#*/}" ] || continue
      case $seen in *" $tool/$version "*) continue ;; esac
      seen="$seen$tool/$version "
      if present "$tc/$tool/$version"; then
        taken "$tc/$tool/$version"
        continue
      fi
      mkdir -p "$tc/$tool" 2> /dev/null
      link "$V/hostedtoolcache/$tool/$version" "$tc/$tool/$version" && tools=$((tools + 1))
    done << EOF
$(entries_of "$c")
EOF
    is_linked Library || is_linked Library/Frameworks || link_python
    link_ruby
  fi
  is_linked actionarchivecache || link_actions
  counts=$(values "$c" exported)
  say "cache $c mounted=$(values "$c" mounted) waited=${waited}s tools=$tools python=$python frameworks=$frameworks actions=$actions kept=$kept shadowed=$shadowed failed=$failed env=${counts% *} commands=${counts#* }"
  t_tools=$((t_tools + tools))
  t_python=$((t_python + python))
  t_frameworks=$((t_frameworks + frameworks))
  t_actions=$((t_actions + actions))
  t_kept=$((t_kept + kept))
  t_shadowed=$((t_shadowed + shadowed))
  t_failed=$((t_failed + failed))
done

for fw in $made_fw; do
  newest=$(ls "$fwg/$fw/Versions" 2> /dev/null | grep -v '^Current$' | sort -t . -k 1,1n -k 2,2n | tail -n 1)
  [ -n "$newest" ] || continue
  "$SUDO" -n ln -sfh "$newest" "$fwg/$fw/Versions/Current" > /dev/null 2>&1
  for top in Headers Resources "${fw%.framework}"; do
    "$SUDO" -n ln -sfh "Versions/Current/$top" "$fwg/$fw/$top" > /dev/null 2>&1
  done
done

# The commands folder is emptied of its links at every boot, then gets one link per command, to the file it leads to.
if [ -d "$BIN" ] || [ -n "$given" ]; then
  mkdir -p "$BIN" 2> /dev/null
  for f in "$BIN"/* "$BIN"/.[!.]*; do
    [ -L "$f" ] && rm -f "$f"
  done
fi
set -f
while read -r lower c cmd file; do
  [ -n "$lower" ] || continue
  if ! ln -s "$file" "$BIN/$cmd" 2> /dev/null; then
    t_failed=$((t_failed + 1))
    note "tool cache $c: command $cmd could not be linked into $BIN"
    continue
  fi
  hidden=
  IFS=:
  for d in $login_path; do
    [ -n "$d" ] || continue
    [ "$d" = "$BIN" ] && break
    if [ -f "$d/$cmd" ] && [ -x "$d/$cmd" ]; then
      hidden=$d/$cmd
      break
    fi
  done
  unset IFS
  [ -z "$hidden" ] || note "tool cache $c: command $cmd is hidden by $hidden; jobs run that one unless they use a setup step"
done << EOF
$given
EOF
set +f

say "linked tools=$t_tools python=$t_python frameworks=$t_frameworks actions=$t_actions kept=$t_kept shadowed=$t_shadowed failed=$t_failed"
say "folder tools $tc"
say "folder actions $ac"
[ -z "$appended" ] || say "appended $appended"
exit 0
"""#

    struct Report: Equatable, Sendable {
        struct CacheLine: Equatable, Sendable {
            let name: String
            var fields: [String: String] = [:]

            func count(_ key: String) -> Int {
                fields[key].flatMap(Int.init) ?? 0
            }

            var linkedLine: String {
                ["tools", "python", "frameworks", "actions", "kept", "shadowed", "failed"].map { "\($0) \(count($0))" }.joined(separator: ", ")
            }
        }

        struct Unavailable: Equatable, Sendable {
            let name: String
            let code: String
            let detail: String
        }

        var caches: [CacheLine] = []
        var unavailable: [Unavailable] = []
        // ok, or why the volume did not mount, by cache name.
        var mounts: [String: String] = [:]
        var counts: [String: Int] = [:]
        var toolFolder: String?
        var actionFolder: String?
        var appended: String?
        var notes: [String] = []

        init(stdout: String) {
            for line in stdout.split(whereSeparator: \.isNewline) {
                guard let rest = Substring(line).strip("SAND_TC ") else {
                    continue
                }
                if let note = Substring(rest).strip("note ") {
                    notes.append(note)
                } else if let mount = Substring(rest).strip("mount=") {
                    let name = String(mount.prefix { $0 != " " })
                    let result = mount.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
                    mounts[name] = result == "ok" ? "ok" : (Substring(result).strip("failed: ") ?? result)
                } else if let cache = Substring(rest).strip("cache ") {
                    let words = cache.split(separator: " ", maxSplits: 3).map(String.init)
                    guard let name = words.first else {
                        continue
                    }
                    if words.count > 2, words[1] == "unavailable" {
                        unavailable.append(.init(name: name, code: words[2], detail: words.count > 3 ? words[3] : ""))
                        continue
                    }
                    var parsed = CacheLine(name: name)
                    for pair in cache.split(separator: " ").dropFirst() {
                        let parts = pair.split(separator: "=", maxSplits: 1)
                        if parts.count == 2 {
                            parsed.fields[String(parts[0])] = String(parts[1])
                        }
                    }
                    caches.append(parsed)
                } else if let linked = Substring(rest).strip("linked ") {
                    for pair in linked.split(separator: " ") {
                        let parts = pair.split(separator: "=", maxSplits: 1)
                        if parts.count == 2, let value = Int(parts[1]) {
                            counts[String(parts[0])] = value
                        }
                    }
                } else if let folder = Substring(rest).strip("folder tools ") {
                    toolFolder = folder
                } else if let folder = Substring(rest).strip("folder actions ") {
                    actionFolder = folder
                } else if let file = Substring(rest).strip("appended ") {
                    appended = file
                }
            }
        }

        func count(_ key: String) -> Int {
            counts[key] ?? 0
        }

        var linkedLine: String? {
            guard !counts.isEmpty else {
                return nil
            }
            return ["tools", "python", "frameworks", "actions", "kept", "shadowed", "failed"].map { "\($0) \(count($0))" }.joined(separator: ", ")
        }
    }

    static func unavailableReason(_ cache: Report.Unavailable) -> String {
        let volume = volumeName(for: cache.name)
        switch cache.code {
        case "not-mounted":
            return "the volume \(volume) is not mounted in the guest"
        case "no-marker":
            return "the volume \(volume) has no \(marker) file, so it is not a disk sand prepared"
        case "other-cache":
            return "the volume \(volume) holds the tool cache \(cache.detail)"
        case "newer-layout":
            return "the disk was made for a newer sand"
        default:
            return cache.detail.isEmpty ? "the guest step could not use it" : cache.detail
        }
    }

    static func reason(exitCode: Int32, stderr: String) -> String {
        let detail = stderr.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let reason: String
        switch Exit(rawValue: exitCode) {
        case .noFolder:
            reason = "the guest's tool cache or action archive folder cannot be made or written to"
        case .loginFile:
            reason = "the guest's bash login file cannot be written"
        case nil where exitCode == 255:
            reason = "SSH to the guest failed"
        case nil:
            reason = "the guest step ended with exit code \(exitCode)"
        }
        return detail.isEmpty ? reason : "\(reason) (\(detail))"
    }
}

extension Substring {
    func strip(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
