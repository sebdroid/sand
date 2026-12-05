import Foundation

// The guest half of a tool cache build: one fixed script, run over SSH once per step. Nothing from the config goes
// into it; what to install comes from plan.tsv and actions.tsv in the read-only share sand made. Every outside effect
// comes from a variable with a default, so a test can point the script at a folder of its own: SAND_TCB_ROOT
// prefixes every absolute path, and sudo, diskutil, mdutil, plutil, mount, df, stat and the waits can be replaced.
enum ToolCacheBuilderGuest {
    static let shareName = "sand-tool-cache-build"
    static let volume = "/Volumes/\(ToolCacheGuest.volumeName)"

    enum Step: String, Sendable {
        case prepare
        case tool
        case python
        case actions
        case finish
    }

    enum Exit: Int32 {
        case notMounted = 3
        case notEmpty = 4
        case notOwned = 5
        case noSpace = 6
        case noShare = 7
        case install = 8
        case python = 9
        case actions = 10
        case unmount = 12
        case noSudo = 13
    }

    static func command(_ step: Step, line: Int? = nil) -> String {
        var command = "SAND_TCB_STEP=\(step.rawValue)\n"
        if let line {
            command += "SAND_TCB_LINE=\(line)\n"
        }
        return command + script
    }

    // The configured script runs on its own, with the volume's folders in its environment.
    static func userScript(_ text: String) -> String {
        """
        export SAND_TOOL_CACHE_VOLUME='\(volume)'
        export RUNNER_TOOL_CACHE='\(volume)/hostedtoolcache'
        export AGENT_TOOLSDIRECTORY='\(volume)/hostedtoolcache'
        export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='\(volume)/actionarchivecache'
        \(text)
        """
    }

    static let script = #"""
set -u
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
STEP=${SAND_TCB_STEP:?}
R=${SAND_TCB_ROOT:-}
SUDO=${SAND_TCB_SUDO:-sudo}
DISKUTIL=${SAND_TCB_DISKUTIL:-diskutil}
MDUTIL=${SAND_TCB_MDUTIL:-mdutil}
PLUTIL=${SAND_TCB_PLUTIL:-plutil}
MOUNT=${SAND_TCB_MOUNT:-mount}
DF=${SAND_TCB_DF:-df}
STAT=${SAND_TCB_STAT:-stat}
SHARE_WAIT=${SAND_TCB_SHARE_WAIT:-30}
VOLUME_WAIT=${SAND_TCB_VOLUME_WAIT:-180}
MIN_FREE_KB=${SAND_TCB_MIN_FREE_KB:-3906250}
S="$R/Volumes/My Shared Files/sand-tool-cache-build"
V=$R/Volumes/SandToolCache
TC=$V/hostedtoolcache
FW=$R/Library/Frameworks
RUNNER_TC=$R/Users/runner/hostedtoolcache
STATE=$R/private/tmp/sand-tcb
TAB=$(printf '\t')

say() { printf 'SAND_TCB %s\n' "$*"; }
stop() { code=$1; shift; printf '%s\n' "$*" >&2; exit "$code"; }
# diskutil can wait on a dialog nobody sees, so it gets an alarm.
limit() { /usr/bin/perl -e '$s = shift @ARGV; alarm $s; exec @ARGV or exit 127' "$@"; }
mounted() { "$MOUNT" | grep -qF " on $V (apfs"; }
free_kb() { "$DF" -k "$1" 2> /dev/null | awk 'NR == 2 { print $4 }'; }
present() { [ -e "$1" ] || [ -L "$1" ]; }
# sudo only makes a folder that is not there, as in the job guest step.
mk() {
  if [ ! -e "$1" ] && ! mkdir -p "$1" 2> /dev/null; then
    "$SUDO" -n mkdir -p "$1" > /dev/null 2>&1 && "$SUDO" -n chown "$(id -un)" "$1" > /dev/null 2>&1
  fi
  [ -d "$1" ] && [ -w "$1" ]
}
\#(ToolCacheGuest.rubyFormulas)

# What tart-guest-agent would have done had the second APFS disk not stopped it: repair the GPT of the disk that
# holds /, then grow its APFS container, which must be the last partition.
grow() {
  store=$("$DISKUTIL" info -plist / 2> /dev/null | "$PLUTIL" -extract APFSPhysicalStores.0.APFSPhysicalStore raw - 2> /dev/null)
  [ -n "$store" ] || stop 6 "the builder's own disk is short of space, and its APFS physical store cannot be found"
  disk=${store%s*}
  count=$("$DISKUTIL" list -plist "$disk" 2> /dev/null | "$PLUTIL" -extract AllDisksAndPartitions.0.Partitions raw - 2> /dev/null)
  last=$("$DISKUTIL" list -plist "$disk" 2> /dev/null | "$PLUTIL" -extract "AllDisksAndPartitions.0.Partitions.$((${count:-1} - 1)).DeviceIdentifier" raw - 2> /dev/null)
  [ "$last" = "$store" ] || stop 6 "the builder's own disk is short of space and cannot grow: $last follows its APFS container $store"
  yes | limit 120 "$SUDO" -n "$DISKUTIL" repairDisk "$disk" > /dev/null 2>&1
  limit 300 "$SUDO" -n "$DISKUTIL" apfs resizeContainer "$store" 0 > /dev/null 2>&1 || stop 6 "the builder's own disk is short of space, and diskutil apfs resizeContainer $store 0 failed"
  say "grew $store"
}

prepare() {
  "$SUDO" -n true > /dev/null 2>&1 || stop 13 "sudo -n does not work for $(id -un)"
  waited=0
  while [ ! -f "$S/plan.tsv" ] && [ "$waited" -lt "$SHARE_WAIT" ]; do sleep 1; waited=$((waited + 1)); done
  [ -f "$S/plan.tsv" ] || stop 7 "the share sand-tool-cache-build did not appear within ${SHARE_WAIT}s"
  waited=0
  while ! mounted && [ "$waited" -lt "$VOLUME_WAIT" ]; do sleep 1; waited=$((waited + 1)); done
  how=by-itself
  if ! mounted; then
    how=diskutil
    if ! limit 60 "$DISKUTIL" mount SandToolCache > /dev/null 2>&1; then
      how=sudo-diskutil
      limit 60 "$SUDO" -n "$DISKUTIL" mount SandToolCache > /dev/null 2>&1
    fi
  fi
  mounted || stop 3 "SandToolCache did not mount within ${VOLUME_WAIT}s, and diskutil mount SandToolCache did not mount it"
  if present "$V/.sand-tool-cache" || present "$TC"; then
    stop 4 "SandToolCache already holds a tool cache, so it is not the empty image sand made"
  fi
  "$SUDO" -n chown "$(id -u):$(id -g)" "$V" > /dev/null 2>&1
  [ "$("$STAT" -f %u "$V")" = "$(id -u)" ] || stop 5 "chown of $V to $(id -un) did not take"
  # .Spotlight-V100 holds the off setting, so it stays. .fseventsd belongs to root.
  "$SUDO" -n "$MDUTIL" -i off "$V" > /dev/null 2>&1
  spotlight=$("$MDUTIL" -s "$V" 2>&1 | tail -n 1 | tr -s ' \t' ' ' | sed 's/^ //')
  touch "$V/.metadata_never_index" 2> /dev/null
  "$SUDO" -n mkdir -p "$V/.fseventsd" > /dev/null 2>&1 && "$SUDO" -n touch "$V/.fseventsd/no_log" > /dev/null 2>&1
  free=$(free_kb /)
  if [ "${free:-0}" -lt "$MIN_FREE_KB" ]; then
    grow
    free=$(free_kb /)
    [ "${free:-0}" -lt "$MIN_FREE_KB" ] && stop 6 "the builder's own disk has $((${free:-0} / 1024)) MB free, and the build needs $((MIN_FREE_KB / 1024)) MB"
  fi
  mkdir -p "$STATE" || stop 6 "cannot make $STATE"
  say "volume mounted=$how waited=${waited}s"
  say "user $(id -un) uid=$(id -u) gid=$(id -g)"
  say "macos $(sw_vers -productVersion 2> /dev/null || echo unknown)"
  say "spotlight ${spotlight:-unknown}"
  say "free root_kb=${free:-0} volume_kb=$(free_kb "$V")"
}

tool() {
  line=$(sed -n "${SAND_TCB_LINE:?}p" "$S/plan.tsv")
  IFS=$TAB read -r kind folder version file title << EOF
$line
EOF
  [ -n "${file:-}" ] || stop 8 "plan.tsv has no line ${SAND_TCB_LINE}"
  mkdir -p "$STATE" 2> /dev/null
  started=$(date +%s)
  case $kind in
    setup)
      # The pkg installs into /Library/Frameworks. The builder's own framework goes aside first, so every version
      # the build installs lands in an empty framework and is copied to the volume whole.
      if [ "$folder" = Python ] && [ ! -e "$STATE/python-aside" ]; then
        if present "$FW/Python.framework"; then
          "$SUDO" -n mv "$FW/Python.framework" "$FW/Python.framework.sand-aside" > /dev/null 2>&1 || stop 8 "$title $version: cannot move the builder's own Python.framework aside"
        fi
        touch "$STATE/python-aside"
      fi
      w=$(mktemp -d "$R/private/tmp/sand-tcb.XXXXXX") || stop 8 "$title $version: cannot make a folder to unpack in"
      if ! tar -xzf "$S/$file" -C "$w" 2> "$STATE/setup.log"; then
        rm -rf "$w"
        stop 8 "$title $version: cannot unpack $file: $(tail -n 1 "$STATE/setup.log")"
      fi
      if ! (cd "$w" && env RUNNER_TOOL_CACHE="$TC" AGENT_TOOLSDIRECTORY="$TC" bash ./setup.sh) > "$STATE/setup.log" 2>&1; then
        last=$(tail -n 1 "$STATE/setup.log")
        rm -rf "$w"
        hint=
        [ "$folder" = Python ] && hint="; Python's setup.sh installs pip and certifi from PyPI, so the builder needs HTTPS to pypi.org and files.pythonhosted.org"
        stop 8 "$title $version: setup.sh failed: $last$hint"
      fi
      rm -rf "$w"
      [ -f "$TC/$folder/$version/arm64.complete" ] || stop 8 "$title $version: setup.sh left no $folder/$version/arm64.complete"
      case $folder in
        node)
          out=$("$TC/node/$version/arm64/bin/node" --version 2>&1)
          [ "$out" = "v$version" ] || stop 8 "$title $version: node --version printed $out"
          ;;
        go)
          out=$("$TC/go/$version/arm64/bin/go" version 2>&1)
          case $out in *"go$version"*) ;; *) stop 8 "$title $version: go version printed $out" ;; esac
          ;;
      esac
      ;;
    ruby)
      dest=$TC/Ruby/$version
      mkdir -p "$dest" && tar -xzf "$S/$file" -C "$dest" 2> /dev/null || stop 8 "$title $version: cannot unpack $file"
      [ -x "$dest/arm64/bin/ruby" ] || stop 8 "$title $version: $file has no arm64/bin/ruby"
      # GitHub's Ruby builds have /Users/runner/hostedtoolcache/Ruby/<version>/arm64 compiled in, so they run
      # through a link there.
      needs=$(ruby_formulas "$dest/arm64")
      missing=$(ruby_formulas "$dest/arm64" missing)
      link=$RUNNER_TC/Ruby/$version
      skip=
      if [ -n "$missing" ]; then
        skip="needs Homebrew $(listed "$missing"), which this builder does not have"
      elif ! mk "$RUNNER_TC/Ruby"; then
        skip="cannot make /Users/runner/hostedtoolcache/Ruby, even with sudo -n, and GitHub's Ruby builds run only from there"
      else
        if present "$link"; then
          "$SUDO" -n mv "$link" "$link.sand-aside" > /dev/null 2>&1 || stop 8 "$title $version: cannot move $link aside"
        fi
        ln -s "$dest" "$link" || stop 8 "$title $version: cannot link $link"
        if ! out=$("$link/arm64/bin/ruby" -ropenssl -rpsych -rzlib -e 'print RUBY_VERSION' 2>&1); then
          skip="does not run from /Users/runner/hostedtoolcache with openssl, psych and zlib: $out"
        elif [ "$out" != "$version" ]; then
          skip="printed $out as its version"
        elif ! out=$("$link/arm64/bin/gem" --version 2>&1); then
          skip="gem --version does not run: $out"
        fi
        rm -f "$link"
      fi
      if [ -n "$skip" ]; then
        rm -rf "$dest"
        rmdir "$TC/Ruby" 2> /dev/null
        say "skipped Ruby $version $(printf '%s\n' "$skip" | head -n 1)"
        return 0
      fi
      touch "$dest/arm64.complete"
      say "needs Ruby $version $needs"
      ;;
    *)
      stop 8 "plan.tsv line ${SAND_TCB_LINE} is not a tool"
      ;;
  esac
  say "installed $title $version $(($(date +%s) - started))"
}

python() {
  built=$(ls "$FW/Python.framework/Versions" 2> /dev/null | grep -v '^Current$' | sort -t . -k 1,1n -k 2,2n)
  [ -n "$built" ] || stop 9 "the Python installs left no framework in /Library/Frameworks"
  vf=$V/Library/Frameworks/Python.framework
  "$SUDO" -n mkdir -p "$vf/Versions" > /dev/null 2>&1 || stop 9 "cannot make $vf"
  newest=
  for v in $built; do
    "$SUDO" -n ditto "$FW/Python.framework/Versions/$v" "$vf/Versions/$v" > /dev/null 2>&1 || stop 9 "Python $v: ditto to the volume failed"
    newest=$v
  done
  "$SUDO" -n ln -sfh "$newest" "$vf/Versions/Current" > /dev/null 2>&1 || stop 9 "cannot link Versions/Current"
  for top in Headers Python Resources; do
    "$SUDO" -n ln -sfh "Versions/Current/$top" "$vf/$top" > /dev/null 2>&1
  done
  "$SUDO" -n chown -R "$(id -u):$(id -g)" "$V/Library" > /dev/null 2>&1 || stop 9 "cannot give $V/Library to $(id -un)"
  # The check runs in a job guest's layout: /Library/Frameworks/Python.framework is a link to the volume's copy.
  "$SUDO" -n mv "$FW/Python.framework" "$FW/Python.framework.sand-built" > /dev/null 2>&1 \
    && "$SUDO" -n ln -s "$vf" "$FW/Python.framework" > /dev/null 2>&1 || stop 9 "cannot link the volume's framework into /Library/Frameworks"
  for entry in "$TC"/Python/*; do
    [ -d "$entry" ] || continue
    v=${entry##*/}
    target=$(readlink "$entry/arm64/bin") || stop 9 "Python $v: its tool cache entry has no bin link"
    py=$R$target/python3
    out=$("$py" -c 'import ssl, sqlite3, ctypes, venv; print(ssl.OPENSSL_VERSION)' 2>&1) || stop 9 "Python $v does not run from the volume: $(printf '%s' "$out" | tail -n 1)"
    pip=$("$py" -m pip --version 2>&1) || stop 9 "Python $v: pip does not run from the volume: $(printf '%s' "$pip" | tail -n 1)"
    certifi=$("$py" -c 'import certifi; print(certifi.__version__)' 2> /dev/null) || certifi=unknown
    say "python $v pip=$(printf '%s' "$pip" | awk '{ print $2 }') certifi=$certifi $out"
  done
}

actions() {
  A=$V/actionarchivecache
  mkdir -p "$A" || stop 10 "cannot make $A"
  expected=0
  while IFS=$TAB read -r kind a b c; do
    case $kind in
      release)
        tar -xzf "$S/$a" -C "$A" 2> /dev/null || stop 10 "cannot unpack $a"
        ;;
      remove)
        for d in "$A"/*; do
          n=${d##*/}
          [ "$(printf '%s' "$n" | tr '[:upper:]' '[:lower:]')" = "$a" ] && rm -rf "$d"
        done
        ;;
      add)
        mkdir -p "$A/$a" && cp "$S/$c" "$A/$a/$b.tar.gz" || stop 10 "cannot copy $c"
        ;;
      expect)
        expected=$a
        ;;
    esac
  done < "$S/actions.tsv"
  count=$(find "$A" -name '*.tar.gz' -type f | wc -l | tr -d ' ')
  [ "$count" -ge "$expected" ] || stop 10 "the volume holds $count action archives, and sand expected $expected"
  say "actions repositories=$(find "$A" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ') archives=$count"
}

finish() {
  for d in hostedtoolcache Library actionarchivecache; do
    say "size $d $(du -sk "$V/$d" 2> /dev/null | awk '{ print $1 }')"
  done
  say "foreign $(find "$V/hostedtoolcache" "$V/Library" "$V/actionarchivecache" ! -user "$(id -u)" 2> /dev/null | wc -l | tr -d ' ')"
  # The marker goes last: a volume without it is never taken for a finished one. Line 1 is the layout version.
  printf '1\nuid=%s\nbuilt=%s\n' "$(id -u)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$V/.sand-tool-cache.tmp" \
    && mv "$V/.sand-tool-cache.tmp" "$V/.sand-tool-cache" || stop 12 "cannot write the marker"
  sync
  if ! limit 60 "$DISKUTIL" unmount SandToolCache > /dev/null 2>&1; then
    limit 60 "$SUDO" -n "$DISKUTIL" unmount SandToolCache > /dev/null 2>&1
  fi
  mounted && stop 12 "SandToolCache would not unmount"
  say "unmounted"
}

case $STEP in
  prepare) prepare ;;
  tool) tool ;;
  python) python ;;
  actions) actions ;;
  finish) finish ;;
  *) stop 2 "unknown step $STEP" ;;
esac
exit 0
"""#

    struct Report: Equatable, Sendable {
        var lines: [String: [String]] = [:]

        init(stdout: String) {
            for line in stdout.split(whereSeparator: \.isNewline) where line.hasPrefix("SAND_TCB ") {
                let rest = line.dropFirst("SAND_TCB ".count)
                let key = rest.prefix { $0 != " " }
                let value = rest.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                lines[String(key), default: []].append(value)
            }
        }

        func first(_ key: String) -> String? {
            lines[key]?.first
        }

        func all(_ key: String) -> [String] {
            lines[key] ?? []
        }

        // key=value pairs of the first line with that key.
        func field(_ key: String, _ name: String) -> String? {
            first(key)?.split(separator: " ").first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
        }
    }

    static func reason(exitCode: Int32, stderr: String) -> String {
        let detail = stderr.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let reason: String
        switch Exit(rawValue: exitCode) {
        case .notMounted:
            reason = "the volume \(ToolCacheGuest.volumeName) did not mount in the builder"
        case .notEmpty:
            reason = "the volume is not the empty image sand made"
        case .notOwned:
            reason = "the volume could not be given to the builder's user"
        case .noSpace:
            reason = "the builder's own disk is short of space"
        case .noShare:
            reason = "the share with the downloads did not appear in the builder"
        case .install:
            reason = "an install failed"
        case .python:
            reason = "Python does not run from the volume"
        case .actions:
            reason = "the action archives could not be put on the volume"
        case .unmount:
            reason = "the volume would not unmount, so the image may not be complete"
        case .noSudo:
            reason = "sudo -n does not work in the builder, which needs it to install Python and give the volume to its user"
        case nil where exitCode == 255:
            reason = "SSH to the builder failed"
        case nil:
            reason = "the builder step ended with exit code \(exitCode)"
        }
        return detail.isEmpty ? reason : "\(reason) (\(detail))"
    }
}
