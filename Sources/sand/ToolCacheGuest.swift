import Foundation

// The guest half of the tool cache disk: one fixed script that sand runs over SSH once the VM answers and before
// preRun. Nothing from the config goes into it. Every outside effect comes from a variable with a default, so a
// test can point the script at a folder of its own: SAND_TC_ROOT prefixes every absolute path, and HOME, the sudo
// and diskutil commands, the wait for the volume and the login shell can be replaced.
enum ToolCacheGuest {
    static let volumeName = "SandToolCache"
    static let marker = ".sand-tool-cache"

    // Exit codes the warning turns into words. 1, 2, 126, 127 and 255 are bash's and ssh's own.
    enum Exit: Int32 {
        case notMounted = 3
        case noMarker = 4
        case newerLayout = 5
        case noFolder = 6
        case loginFile = 7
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

    static let script = #"""
set -u
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
R=${SAND_TC_ROOT:-}
SUDO=${SAND_TC_SUDO:-sudo}
DISKUTIL=${SAND_TC_DISKUTIL:-diskutil}
WAIT=${SAND_TC_WAIT:-30}
LOGIN_SHELL=${SAND_TC_LOGIN_SHELL:-/bin/bash}
: "${HOME:?}"
V=$R/Volumes/SandToolCache
MARKER=$V/.sand-tool-cache
SENTINEL='# sand: tool cache disk'

say() { printf 'SAND_TC %s\n' "$*"; }
stop() { code=$1; shift; printf '%s\n' "$*" >&2; exit "$code"; }
present() { [ -e "$1" ] || [ -L "$1" ]; }
\#(rubyFormulas)
# An empty folder at the mount point is not the volume.
arrived() { [ -f "$MARKER" ] || [ -d "$V/hostedtoolcache" ] || [ -d "$V/actionarchivecache" ]; }
# diskutil can wait on a dialog nobody sees, so it gets an alarm.
limit() { /usr/bin/perl -e '$s = shift @ARGV; alarm $s; exec @ARGV or exit 127' "$@"; }

waited=0
while ! arrived && [ "$waited" -lt "$WAIT" ]; do
  sleep 1
  waited=$((waited + 1))
done
mounted=by-itself
if ! arrived; then
  mounted=diskutil
  if ! limit 60 "$DISKUTIL" mount SandToolCache > /dev/null 2>&1; then
    mounted=sudo-diskutil
    limit 60 "$SUDO" -n "$DISKUTIL" mount SandToolCache > /dev/null 2>&1
  fi
fi
if [ ! -f "$MARKER" ]; then
  if arrived; then
    stop 4 "$V has no .sand-tool-cache file"
  fi
  stop 3 "SandToolCache did not appear within ${WAIT}s, and diskutil mount SandToolCache did not mount it"
fi
layout=$(head -n 1 "$MARKER" 2> /dev/null | tr -cd '0-9')
if [ -n "$layout" ] && [ "$layout" -gt 1 ]; then
  stop 5 "the disk's layout version is $layout, and this sand reads version 1"
fi
# Files on the volume belong to the user that built it; another user can read them but cannot install into them.
builder=$(sed -n 's/^uid=//p' "$MARKER" 2> /dev/null | head -n 1 | tr -cd '0-9')
if [ -n "$builder" ] && [ "$builder" != "$(id -u)" ]; then
  say "note the tool cache was built by uid $builder and this job runs as uid $(id -u), so it can read the cached tools but not install into them, such as pip into Python's framework"
fi

envs=$("$LOGIN_SHELL" -lc 'printf "\nSAND_TC_ENV_TC=%s\nSAND_TC_ENV_AGENT=%s\nSAND_TC_ENV_AC=%s\n" "${RUNNER_TOOL_CACHE:-}" "${AGENT_TOOLSDIRECTORY:-}" "${ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE:-}"' < /dev/null 2> /dev/null)
named() { printf '%s\n' "$envs" | sed -n "s/^SAND_TC_ENV_$1=//p" | tail -n 1; }
named_tc=$(named TC)
named_agent=$(named AGENT)
named_ac=$(named AC)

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

appended=
if [ "$append_tc" = 1 ] || [ "$append_ac" = 1 ]; then
  login=$HOME/.bash_profile
  for name in .bash_profile .bash_login .profile; do
    if [ -f "$HOME/$name" ]; then
      login=$HOME/$name
      break
    fi
  done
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

tools=0
python=0
frameworks=0
actions=0
kept=0
failed=0
link() {
  if ln -s "$1" "$2" 2> /dev/null; then
    return 0
  fi
  failed=$((failed + 1))
  return 1
}

for tooldir in "$V"/hostedtoolcache/*; do
  [ -d "$tooldir" ] || continue
  tool=${tooldir##*/}
  case $tool in Python | Ruby) continue ;; esac
  for verdir in "$tooldir"/*; do
    [ -d "$verdir" ] || continue
    version=${verdir##*/}
    if present "$tc/$tool/$version"; then
      kept=$((kept + 1))
      continue
    fi
    mkdir -p "$tc/$tool" 2> /dev/null
    link "$verdir" "$tc/$tool/$version" && tools=$((tools + 1))
  done
done

# Python's macOS builds are installer packages: the framework lives in /Library/Frameworks, and the tool cache
# entry only links into it. A framework version the guest already has wins, and so do the entries that use it.
# GitHub's builds install only Python.framework and PythonT.framework, and no other framework on a disk somebody
# prepared goes onto the guest's system-wide framework path.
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

link_python() {
  fwv=$V/Library/Frameworks
  fwg=$R/Library/Frameworks
  pytc=$R/Users/runner/hostedtoolcache
  kept_fw=' '
  linked_fw=' '
  for fw in "$fwv/Python.framework" "$fwv/PythonT.framework"; do
    [ -d "$fw" ] || continue
    name=${fw##*/}
    if ! present "$fwg/$name"; then
      if "$SUDO" -n mkdir -p "$fwg" > /dev/null 2>&1 && "$SUDO" -n ln -s "$fw" "$fwg/$name" > /dev/null 2>&1; then
        for vdir in "$fw"/Versions/*; do
          v=${vdir##*/}
          [ "$v" != Current ] && [ -d "$vdir" ] || continue
          linked_fw="$linked_fw$name/$v "
          frameworks=$((frameworks + 1))
        done
      else
        failed=$((failed + 1))
      fi
      continue
    fi
    for vdir in "$fw"/Versions/*; do
      v=${vdir##*/}
      [ "$v" != Current ] && [ -d "$vdir" ] || continue
      if present "$fwg/$name/Versions/$v"; then
        kept_fw="$kept_fw$name/$v "
        kept=$((kept + 1))
      elif "$SUDO" -n mkdir -p "$fwg/$name/Versions" > /dev/null 2>&1 && "$SUDO" -n ln -s "$vdir" "$fwg/$name/Versions/$v" > /dev/null 2>&1; then
        linked_fw="$linked_fw$name/$v "
        frameworks=$((frameworks + 1))
      else
        failed=$((failed + 1))
      fi
    done
  done
  if ! mkdir -p "$pytc/Python" 2> /dev/null; then
    say "note python skipped: cannot make $pytc/Python"
    return 0
  fi
  for verdir in "$V"/hostedtoolcache/Python/*; do
    [ -d "$verdir" ] || continue
    version=${verdir##*/}
    if present "$pytc/Python/$version"; then
      kept=$((kept + 1))
      continue
    fi
    owner=$(framework_of "$verdir")
    if [ -n "$owner" ]; then
      case $kept_fw in *" $owner "*) kept=$((kept + 1)); continue ;; esac
      case $linked_fw in *" $owner "*) ;; *) failed=$((failed + 1)); continue ;; esac
    fi
    link "$verdir" "$pytc/Python/$version" && python=$((python + 1))
  done
}

has_python=0
for entry in "$V/Library/Frameworks/Python.framework" "$V/Library/Frameworks/PythonT.framework" "$V/hostedtoolcache/Python"; do
  [ -d "$entry" ] && has_python=1
done
if [ "$has_python" = 1 ]; then
  if [ ! -d "$R/Users/runner" ]; then
    say "note python skipped: /Users/runner does not exist, and setup-python on macOS looks only in /Users/runner/hostedtoolcache"
  elif ! "$SUDO" -n /usr/bin/id -u > /dev/null 2>&1; then
    say "note python skipped: sudo -n does not work for this user, and linking a framework into /Library/Frameworks needs it"
  else
    link_python
  fi
fi

# GitHub's Ruby builds have /Users/runner/hostedtoolcache/Ruby/<version>/arm64 compiled in, and ruby/setup-ruby on
# macOS looks only there, whatever folder the login shell names.
link_ruby() {
  rtc=$R/Users/runner/hostedtoolcache/Ruby
  if ! made "$rtc"; then
    say "note ruby skipped: /Users/runner/hostedtoolcache/Ruby cannot be made or written to, and ruby/setup-ruby looks only there"
    return 0
  fi
  for verdir in "$V"/hostedtoolcache/Ruby/*; do
    [ -d "$verdir" ] || continue
    version=${verdir##*/}
    if present "$rtc/$version"; then
      kept=$((kept + 1))
      continue
    fi
    # Linked all the same: a download by setup-ruby would need the same libraries.
    missing=$(ruby_formulas "$verdir/arm64" missing)
    [ -z "$missing" ] || say "note ruby $version needs Homebrew $(listed "$missing"), which this guest does not have"
    link "$verdir" "$rtc/$version" && tools=$((tools + 1))
  done
}
[ -d "$V/hostedtoolcache/Ruby" ] && link_ruby

for repodir in "$V"/actionarchivecache/*; do
  [ -d "$repodir" ] || continue
  repo=${repodir##*/}
  if ! present "$ac/$repo"; then
    if link "$repodir" "$ac/$repo"; then
      for archive in "$repodir"/*.tar.gz; do
        [ -f "$archive" ] && actions=$((actions + 1))
      done
    fi
  elif [ -d "$ac/$repo" ] && [ ! -L "$ac/$repo" ]; then
    for archive in "$repodir"/*.tar.gz; do
      [ -f "$archive" ] || continue
      if present "$ac/$repo/${archive##*/}"; then
        kept=$((kept + 1))
      else
        link "$archive" "$ac/$repo/${archive##*/}" && actions=$((actions + 1))
      fi
    done
  else
    for archive in "$repodir"/*.tar.gz; do
      [ -f "$archive" ] && kept=$((kept + 1))
    done
  fi
done

say "volume mounted=$mounted waited=${waited}s"
say "linked tools=$tools python=$python frameworks=$frameworks actions=$actions kept=$kept failed=$failed"
say "folder tools $tc"
say "folder actions $ac"
[ -z "$appended" ] || say "appended $appended"
exit 0
"""#

    struct Report: Equatable {
        var mounted: String?
        var counts: [String: Int] = [:]
        var toolFolder: String?
        var actionFolder: String?
        var appended: String?
        var notes: [String] = []

        init(stdout: String) {
            for line in stdout.split(whereSeparator: \.isNewline) {
                guard line.hasPrefix("SAND_TC ") else {
                    continue
                }
                let rest = line.dropFirst("SAND_TC ".count)
                if let note = rest.strip("note ") {
                    notes.append(note)
                } else if let volume = rest.strip("volume ") {
                    mounted = volume
                } else if let linked = rest.strip("linked ") {
                    for pair in linked.split(separator: " ") {
                        let parts = pair.split(separator: "=", maxSplits: 1)
                        if parts.count == 2, let value = Int(parts[1]) {
                            counts[String(parts[0])] = value
                        }
                    }
                } else if let folder = rest.strip("folder tools ") {
                    toolFolder = folder
                } else if let folder = rest.strip("folder actions ") {
                    actionFolder = folder
                } else if let file = rest.strip("appended ") {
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
            return ["tools", "python", "frameworks", "actions", "kept", "failed"].map { "\($0) \(count($0))" }.joined(separator: ", ")
        }
    }

    static func reason(exitCode: Int32, stderr: String) -> String {
        let detail = stderr.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let reason: String
        switch Exit(rawValue: exitCode) {
        case .notMounted:
            reason = "the volume \(volumeName) is not mounted in the guest"
        case .noMarker:
            reason = "the volume \(volumeName) has no \(marker) file, so it is not a disk sand prepared"
        case .newerLayout:
            reason = "the disk was made for a newer sand"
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

private extension Substring {
    func strip(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
