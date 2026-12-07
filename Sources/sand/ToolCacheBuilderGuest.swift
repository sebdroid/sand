import Foundation

// The guest half of a tool cache build: one fixed script per step and builder system, started detached so that a lost
// connection or a stop of sand does not end it in the middle of writing. The two systems share one body and differ only
// in the blocks below. Nothing from the config goes into it; what to install and run comes from the read-only share sand
// made (plan.tsv, actions.tsv, checks.list, the steps' steps.json and, for a sealing builder, candidates), which the
// prepare step copies onto the builder's own disk for every later step. Every outside effect comes from a variable with
// a default, so a test can point the script at a folder of its own: SAND_TCB_ROOT prefixes every absolute path, and
// sudo, mount, df, stat, the platform's disk and network commands and the waits can be replaced.
enum ToolCacheBuilderGuest {
    static let shareName = "sand-tool-cache-build"
    // In the share: the SHA-256 of each of its files and of each file the archive step lays out, and that step's lines.
    static let filesList = "files.sha256"
    static let archivesList = "archives.sha256"
    static let actionsList = "actions.tsv"
    // A random value sand checks the guest's view of the share against after a resume.
    static let shareCheck = "share-check"
    // The commands and ${volume} env values the end-of-build checks resolve, each relative to the volume.
    static let checksList = "checks.list"
    // In a sealing builder's share: the paths the steps asked for, which the checks resolve too.
    static let candidatesList = "candidates"

    enum Step: String, Sendable {
        case prepare
        case cleanup
        case tool
        case python
        case steps
        case actions
        case checks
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
        case copy = 14
        case unverified = 15
        case link = 16
        case token = 17
        case steps = 18
        case scan = 19
        case volumes = 20
        case leftLink = 21
        case refused = 22
        case format = 23
    }

    // What a Linux builder proves the attached disk by, from sand's record of the build: the UUID its volume gets, the
    // random value sand wrote after diskMarkPrefix at its start, and its exact size.
    struct Disk: Sendable, Equatable {
        let uuid: String
        let mark: String
        let bytes: Int64
    }

    // The cache's name is checked by the config validator to letters, digits and -. pickup marks a prepare step on a
    // half-built image, seal one in the builder that seals an image the steps and the script filled, with filesSum the
    // SHA-256 of the files.sha256 sand wrote for it, and lines are the plan lines the cleanup step clears before they
    // install again. python names
    // the versions sand's own Python step installed, whose entries the checks judge by their own rule: the plan in the
    // builder's copy of the share is written by the same user the steps run as.
    static func command(
        _ step: Step, name: String, guest: GuestOS = .macos, disk: Disk? = nil, line: Int? = nil, lines: [Int] = [], pickup: Bool = false, seal: Bool = false,
        filesSum: String? = nil, lists: ListSums? = nil, scan: Bool = false, python: [String] = []
    ) -> String {
        var command = "SAND_TCB_STEP=\(step.rawValue)\nSAND_TCB_NAME=\(name)\n"
        if scan {
            command += "SAND_TCB_SCAN=1\n"
        }
        let versions = python.filter { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0)) } }
        if !versions.isEmpty {
            command += "SAND_TCB_PYTHON='\(versions.joined(separator: " "))'\n"
        }
        if let lists {
            command += "SAND_TCB_ACTIONS_SHA=\(lists.actions)\nSAND_TCB_ARCHIVES_SHA=\(lists.archives)\n"
        }
        if let line {
            command += "SAND_TCB_LINE=\(line)\n"
        }
        if !lines.isEmpty {
            command += "SAND_TCB_LINES='\(lines.map(String.init).joined(separator: " "))'\n"
        }
        if pickup {
            command += "SAND_TCB_PICKUP=1\n"
        }
        if seal {
            command += "SAND_TCB_SEAL=1\n"
        }
        if let filesSum, !filesSum.isEmpty, filesSum.allSatisfy(\.isHexDigit) {
            command += "SAND_TCB_FILES_SHA=\(filesSum)\n"
        }
        if let disk, let uuid = UUID(uuidString: disk.uuid), !disk.mark.isEmpty, disk.mark.allSatisfy(\.isHexDigit), disk.bytes > 0 {
            command += "SAND_TCB_UUID=\(uuid.uuidString.lowercased())\nSAND_TCB_DISK_MARK=\(disk.mark.lowercased())\nSAND_TCB_DISK_BYTES=\(disk.bytes)\n"
        }
        return command + script(guest)
    }

    // The SHA-256 of the two lists the archive step reads. The script runs after prepare checked the copy, as the same
    // user, so the archive step checks them again against sums that come from sand in the step's own text. files is
    // that of files.sha256, which ties a sealing builder's copy of the share to what sand wrote.
    struct ListSums: Sendable, Equatable {
        let actions: String
        let archives: String
        var files = ""
    }

    // How long each of diskutil verifyVolume's two tries may take on a half-built image.
    static let verifyWait: TimeInterval = 900

    // MARK: Detached steps

    // On the builder's own disk, never on the cache volume: run.sh, and per step its text, pid, output and exit status.
    static let stepFolder = "$HOME/.sand-tcb"

    static let runScript = """
        d=$(dirname "$0"); n=$1
        /bin/sh "$d/$n.sh" > "$d/$n.out" 2> "$d/$n.err"
        echo $? > "$d/$n.rc.tmp" && mv "$d/$n.rc.tmp" "$d/$n.rc"

        """

    // The step text goes in as base64, whose alphabet holds no quote. set -m starts the background job in a process
    // group of its own, whose id is the job's pid; exit 31 says the step runs, but without one. A start sent again after
    // SSH failed finds the step it already started and starts nothing.
    static func startScript(id: String, text: String) -> String {
        """
        d="\(stepFolder)"; n='\(id)'
        if [ -f "$d/$n.rc" ] && [ -f "$d/$n.pid" ]; then cat "$d/$n.pid"; exit 0; fi
        if [ -f "$d/$n.pid" ] && kill -0 "$(cat "$d/$n.pid")" 2> /dev/null; then
        p=$(cat "$d/$n.pid")
        else
        mkdir -p "$d" && printf '%s' '\(base64(runScript))' | base64 -d > "$d/run.sh" || exit 30
        printf '%s' '\(base64(text))' | base64 -d > "$d/$n.sh" && rm -f "$d/$n.rc" || exit 30
        set -m
        nohup /bin/sh "$d/run.sh" "$n" < /dev/null > /dev/null 2>&1 &
        p=$!
        echo "$p" > "$d/$n.pid"
        fi
        echo "$p"
        [ "$(ps -o pgid= -p "$p" | tr -d ' ')" = "$p" ] || exit 31
        """
    }

    // rc is looked for again after kill -0, since a step can leave it and exit between the two tests.
    static func pollScript(id: String) -> String {
        """
        d="\(stepFolder)"; n='\(id)'
        if [ -f "$d/$n.rc" ]; then echo "done $(cat "$d/$n.rc")"; elif kill -0 "$(cat "$d/$n.pid")" 2> /dev/null; then echo running; elif [ -f "$d/$n.rc" ]; then echo "done $(cat "$d/$n.rc")"; else echo lost; fi
        """
    }

    // Ends what a step left running in its process group, so nothing it started writes on after it ended.
    static func stopGroupScript(pid: Int32) -> String {
        """
        p=\(pid)
        kill -TERM -- "-$p" 2> /dev/null || exit 0
        i=0
        while kill -s 0 -- "-$p" 2> /dev/null && [ "$i" -lt 10 ]; do sleep 0.5; i=$((i + 1)); done
        kill -KILL -- "-$p" 2> /dev/null
        exit 0
        """
    }

    // The ends of what the step printed: the report lines are short, and a reason is the last line of stderr.
    static func outputScript(id: String) -> String {
        "d=\"\(stepFolder)\"; n='\(id)'; tail -c 900000 \"$d/$n.out\""
    }

    static func errorScript(id: String) -> String {
        "d=\"\(stepFolder)\"; n='\(id)'; tail -c 65536 \"$d/$n.err\""
    }

    // A secret read from SSH standard input into a 0600 file on the builder's own disk, never on the volume.
    static func secretScript(_ name: String) -> String {
        "umask 077; d=\"\(stepFolder)\"; mkdir -p \"$d\" && cat > \"$d/\(name).tmp\" && mv \"$d/\(name).tmp\" \"$d/\(name)\""
    }

    static let tokenFile = "token"
    static let scanFile = "scan"

    static let startWriteExit: Int32 = 30
    static let noGroupExit: Int32 = 31

    private static func base64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    static let workFolder = "\(stepFolder)/work"

    // The configured script runs with the cache's env, then what the steps added to PATH and the environment, as the
    // steps saw them, then the volume's folders, which nothing replaces.
    static func userScript(_ text: String, name: String, platform: ToolCachePlatform = .macOS, env: [String: String] = [:], steps: Bool = false) -> String {
        let volume = platform.mountPoint(for: name)
        let toolFolder = platform.buildToolFolder(for: name)
        var lines = env.keys.sorted().filter(isShellName).map { key in
            let value = env[key] ?? ""
            let expanded = value.hasPrefix(ToolCacheEnvNames.volume) ? volume + value.dropFirst(ToolCacheEnvNames.volume.count) : value
            return "export \(key)=\(shellQuoted(expanded))"
        }
        if steps {
            let file = "\(workFolder)/\(ToolCacheStepsDriver.scriptEnvName)"
            lines.append("[ -f \"\(file)\" ] || { echo \"the steps left no \(file) for the script\" >&2; exit 1; }")
            lines.append(". \"\(file)\"")
        }
        lines += [
            "export SAND_TOOL_CACHE_VOLUME=\(shellQuoted(volume))",
            "export SAND_TOOL_CACHE_PLATFORM=\(shellQuoted(platform.stem))",
            "export RUNNER_TOOL_CACHE=\(shellQuoted(toolFolder))",
            "export AGENT_TOOLSDIRECTORY=\(shellQuoted(toolFolder))",
            "export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE=\(shellQuoted(volume + "/actionarchivecache"))",
        ]
        return lines.joined(separator: "\n") + "\n" + text
    }

    private static func isShellName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && CharacterSet.letters.contains(first)) else {
            return false
        }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // What differs between the builders' systems, each block shell text that the shared body places where it needs it.
    struct Blocks: Sendable {
        // The platform's commands, waits and paths. The body reads V, where the volume is mounted; TMP, the builder's
        // own temporary folder; INSTALL_TC, the RUNNER_TOOL_CACHE the tools install into; SHARED and SHARE_AT, where
        // the share is on the Mac's side of $R and in the guest.
        let setup: String
        // mounted, true while the volume is mounted at $V, and what the platform's steps call.
        let helpers: String
        // Mounts the share at $SHARED when the guest has not, and moves SHARED and SHARE_AT to where it did.
        let share: String
        // prepare: the volume ready at $V and given to the user, then the guest reported.
        let prepare: String
        // What runs before a setup.sh install.
        let beforeSetup: String
        // Checks the Ruby build unpacked in $dest, and calls skip_ruby with the reason for one this builder cannot use.
        let ruby: String
        // The python step.
        let python: String
        // The end of finish: the volume unmounted, and anything the Mac checks of it reported.
        let unmount: String
    }

    static func script(_ guest: GuestOS) -> String {
        body(guest == .linux ? linuxBlocks : macOSBlocks)
    }

    static let macOSBlocks = Blocks(
        setup: #"""
VOLUME_NAME=SandToolCache-$NAME
DISKUTIL=${SAND_TCB_DISKUTIL:-diskutil}
MDUTIL=${SAND_TCB_MDUTIL:-mdutil}
PLUTIL=${SAND_TCB_PLUTIL:-plutil}
MOUNT_VIRTIOFS=${SAND_TCB_MOUNT_VIRTIOFS:-mount_virtiofs}
ROUTE=${SAND_TCB_ROUTE:-route}
VOLUME_WAIT=${SAND_TCB_VOLUME_WAIT:-180}
VERIFY_WAIT=${SAND_TCB_VERIFY_WAIT:-\#(Int(verifyWait))}
SHARED="$R/Volumes/My Shared Files"
SHARE_AT="/Volumes/My Shared Files"
V=$R/Volumes/$VOLUME_NAME
TMP=$R/private/tmp
INSTALL_TC=$V/hostedtoolcache
FW=$R/Library/Frameworks
RUNNER_TC=$R/Users/runner/hostedtoolcache
"""#,
        helpers: #"""
# diskutil can wait on a dialog nobody sees, so it gets an alarm.
limit() { /usr/bin/perl -e '$s = shift @ARGV; alarm $s; exec @ARGV or exit 127' "$@"; }
mounted() { "$MOUNT" | grep -qF " on $V (apfs"; }
\#(ToolCacheGuest.rubyFormulas)

\#(ToolCacheGuest.growRoot)

# A second volume in the image's container would reach every job guest without the token scan, and could mount over
# the share's folder in a sealing builder, so a cache image holds its own volume alone.
only_volume() {
  c=$(limit 30 "$DISKUTIL" info -plist "$VOLUME_NAME" 2> /dev/null | "$PLUTIL" -extract APFSContainerReference raw - 2> /dev/null)
  [ -n "$c" ] || stop 20 "the APFS container of $VOLUME_NAME cannot be found"
  n=$(limit 30 "$DISKUTIL" apfs list -plist "$c" 2> /dev/null | "$PLUTIL" -extract Containers.0.Volumes raw - 2> /dev/null)
  [ "$n" = 1 ] || stop 20 "the APFS container $c of $VOLUME_NAME holds ${n:-an unknown number of} volumes, and a cache image holds its own alone"
}
"""#,
        share: #"""
  if [ ! -d "$SHARED" ]; then
    SHARED=$HOME/.sand-tcb/share
    SHARE_AT=$SHARED
    mkdir -p "$SHARED" || stop 7 "cannot make $SHARED"
    if [ ! -f "$SHARED/sand-tool-cache-build/files.sha256" ]; then
      "$MOUNT_VIRTIOFS" -r com.apple.virtio-fs.automount "$SHARED" > /dev/null 2>&1 \
        || "$SUDO" -n "$MOUNT_VIRTIOFS" -r com.apple.virtio-fs.automount "$SHARED" > /dev/null 2>&1
    fi
  fi
"""#,
        prepare: #"""
prepare() {
  "$SUDO" -n true > /dev/null 2>&1 || stop 13 "sudo -n does not work for $(id -un)"
  mkdir -p "$STATE" || stop 6 "cannot make $STATE"
  copy_share
  waited=0
  while ! mounted && [ "$waited" -lt "$VOLUME_WAIT" ]; do sleep 1; waited=$((waited + 1)); done
  how=by-itself
  if ! mounted; then
    how=diskutil
    if ! limit 60 "$DISKUTIL" mount "$VOLUME_NAME" > /dev/null 2>&1; then
      how=sudo-diskutil
      limit 60 "$SUDO" -n "$DISKUTIL" mount "$VOLUME_NAME" > /dev/null 2>&1
    fi
  fi
  mounted || stop 3 "$VOLUME_NAME did not mount within ${VOLUME_WAIT}s, and diskutil mount $VOLUME_NAME did not mount it"
  [ "${SAND_TCB_SEAL:-}" = 1 ] && only_volume
  if [ "${SAND_TCB_PICKUP:-}" = 1 ]; then
    if ! out=$(limit "$VERIFY_WAIT" "$DISKUTIL" verifyVolume "$VOLUME_NAME" 2>&1) \
      && ! out=$(limit "$VERIFY_WAIT" "$SUDO" -n "$DISKUTIL" verifyVolume "$VOLUME_NAME" 2>&1); then
      stop 15 "$VOLUME_NAME did not pass diskutil verifyVolume: $(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1)"
    fi
  elif [ "${SAND_TCB_SEAL:-}" != 1 ] && { present "$V/.sand-tool-cache" || present "$TC"; }; then
    stop 4 "$VOLUME_NAME already holds a tool cache, so it is not the empty image sand made"
  fi
  "$SUDO" -n chown "$(id -u):$(id -g)" "$V" > /dev/null 2>&1
  [ "$("$STAT" -f %u "$V")" = "$(id -u)" ] || stop 5 "chown of $V to $(id -un) did not take"
  # .Spotlight-V100 holds the off setting, so it stays. .fseventsd belongs to root. A link a step left under one of
  # the names written here goes first, so nothing is written through it.
  for f in "$V/.metadata_never_index" "$V/.fseventsd" "$V/.fseventsd/no_log"; do
    [ -L "$f" ] || continue
    rm -f "$f" 2> /dev/null || "$SUDO" -n rm -f "$f" > /dev/null 2>&1
    [ -L "$f" ] && stop 21 "cannot remove the link a step left at ${f#"$V"/}"
  done
  "$SUDO" -n "$MDUTIL" -i off "$V" > /dev/null 2>&1
  spotlight=$("$MDUTIL" -s "$V" 2>&1 | tail -n 1 | tr -s ' \t' ' ' | sed 's/^ //')
  touch "$V/.metadata_never_index" 2> /dev/null
  "$SUDO" -n mkdir -p "$V/.fseventsd" > /dev/null 2>&1 && "$SUDO" -n touch "$V/.fseventsd/no_log" > /dev/null 2>&1
  free=$(free_kb /)
  if [ "${free:-0}" -lt "$MIN_FREE_KB" ]; then
    grow_root
    free=$(free_kb /)
    [ "${free:-0}" -lt "$MIN_FREE_KB" ] && stop 6 "the builder's own disk has $((${free:-0} / 1024)) MB free, and the build needs $((MIN_FREE_KB / 1024)) MB${grow_note:+; it cannot grow: $grow_note}"
  fi
  say "volume mounted=$how waited=${waited}s"
  say "user $(id -un) uid=$(id -u) gid=$(id -g)"
  say "macos $(sw_vers -productVersion 2> /dev/null || echo unknown)"
  say "spotlight ${spotlight:-unknown}"
  say "free root_kb=${free:-0} volume_kb=$(free_kb "$V")"
  say "share $SHARE_AT"
  say "interface $("$ROUTE" -n get default 2> /dev/null | awk '/interface:/ { print $2; exit }')"
}
"""#,
        beforeSetup: #"""
      # The pkg installs into /Library/Frameworks. The builder's own framework goes aside first, so every version
      # the build installs lands in an empty framework and is copied to the volume whole.
      if [ "$folder" = Python ] && [ ! -e "$STATE/python-aside" ]; then
        if present "$FW/Python.framework"; then
          "$SUDO" -n mv "$FW/Python.framework" "$FW/Python.framework.sand-aside" > /dev/null 2>&1 || stop 8 "$title $version: cannot move the builder's own Python.framework aside"
        fi
        touch "$STATE/python-aside"
      fi
"""#,
        ruby: #"""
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
          skip="does not load its extensions from /Users/runner/hostedtoolcache: $out"
        elif [ "$out" != "$version" ]; then
          skip="printed $out as its version"
        elif ! out=$("$link/arm64/bin/gem" --version 2>&1); then
          skip="gem --version does not run: $out"
        fi
        rm -f "$link"
      fi
      if [ -n "$skip" ]; then
        skip_ruby "$skip"
        return 0
      fi
      touch "$dest/arm64.complete"
      say "needs Ruby $version $needs"
"""#,
        python: #"""
python() {
  vf=$V/Library/Frameworks/Python.framework
  "$SUDO" -n rm -rf "$vf" > /dev/null 2>&1
  built=$(ls "$FW/Python.framework/Versions" 2> /dev/null | grep -v '^Current$' | sort -t . -k 1,1n -k 2,2n)
  [ -n "$built" ] || stop 9 "the Python installs left no framework in /Library/Frameworks"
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
    check_python "$v" "$R$target/python3" "the volume"
  done
}
"""#,
        unmount: #"""
  if ! limit 60 "$DISKUTIL" unmount "$VOLUME_NAME" > /dev/null 2>&1; then
    limit 60 "$SUDO" -n "$DISKUTIL" unmount "$VOLUME_NAME" > /dev/null 2>&1
  fi
  mounted && stop 12 "$VOLUME_NAME would not unmount"
"""#
    )

    static func body(_ platform: Blocks) -> String {
        #"""
set -u
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
STEP=${SAND_TCB_STEP:?}
NAME=${SAND_TCB_NAME:?}
R=${SAND_TCB_ROOT:-}
SUDO=${SAND_TCB_SUDO:-sudo}
MOUNT=${SAND_TCB_MOUNT:-mount}
DF=${SAND_TCB_DF:-df}
STAT=${SAND_TCB_STAT:-stat}
SHARE_WAIT=${SAND_TCB_SHARE_WAIT:-30}
MIN_FREE_KB=${SAND_TCB_MIN_FREE_KB:-3906250}
IN=$HOME/.sand-tcb/in
TOKEN=$HOME/.sand-tcb/token
SCAN=$HOME/.sand-tcb/scan
TAB=$(printf '\t')
\#(platform.setup)
TC=$V/hostedtoolcache
STATE=$TMP/sand-tcb

say() { printf 'SAND_TCB %s\n' "$*"; }
stop() { code=$1; shift; printf '%s\n' "$*" >&2; exit "$code"; }
free_kb() { "$DF" -Pk "$1" 2> /dev/null | awk 'NR == 2 { print $4 }'; }
used_kb() { "$DF" -Pk "$1" 2> /dev/null | awk 'NR == 2 { print $3 }'; }
present() { [ -e "$1" ] || [ -L "$1" ]; }
last_line() { printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tail -n 1; }
# sudo only makes a folder that is not there, as in the job guest step.
mk() {
  if [ ! -e "$1" ] && ! mkdir -p "$1" 2> /dev/null; then
    "$SUDO" -n mkdir -p "$1" > /dev/null 2>&1 && "$SUDO" -n chown "$(id -un)" "$1" > /dev/null 2>&1
  fi
  [ -d "$1" ] && [ -w "$1" ]
}
\#(platform.helpers)

\#(ToolCacheGuest.resolve)
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# The share is mounted where the automount puts it, or by the step itself when that folder is missing, then copied
# whole onto the builder's own disk and checked, so that no later step reads the share.
copy_share() {
\#(platform.share)
  S=$SHARED/sand-tool-cache-build
  waited=0
  while [ ! -f "$S/files.sha256" ] && [ "$waited" -lt "$SHARE_WAIT" ]; do sleep 1; waited=$((waited + 1)); done
  [ -f "$S/files.sha256" ] || stop 7 "the share sand-tool-cache-build did not appear within ${SHARE_WAIT}s"
  rm -rf "$IN" && mkdir -p "$IN" && cp -R "$S/." "$IN/" || stop 14 "cannot copy the share onto the builder's own disk"
  # In a sealing builder the volume the steps filled could hold a folder that mounts where the share would.
  if [ -n "${SAND_TCB_FILES_SHA:-}" ] && [ "$(shasum -a 256 "$IN/files.sha256" | cut -d ' ' -f 1)" != "$SAND_TCB_FILES_SHA" ]; then
    stop 14 "the copy of the share does not match what sand wrote: its files.sha256 is not the one sand wrote"
  fi
  out=$(cd "$IN" && shasum -a 256 -c files.sha256 2>&1) \
    || stop 14 "the copy of the share does not match what sand wrote: $(printf '%s\n' "$out" | grep -v ': OK$' | head -n 1)"
}

\#(platform.prepare)

plan_line() {
  line=$(sed -n "$1p" "$IN/plan.tsv")
  IFS=$TAB read -r kind folder version file title << EOF
$line
EOF
}

# Before a version installs again on a half-built image, after a fresh builder picked the build up: what an earlier
# builder left of it may be cut short, and a Python version needs its framework on this builder's own disk.
cleanup() {
  for n in ${SAND_TCB_LINES:-}; do
    plan_line "$n"
    [ -n "${version:-}" ] || stop 8 "plan.tsv has no line $n"
    entry=$TC/$folder/$version
    if present "$entry/arm64" || present "$entry/arm64.complete"; then
      rm -rf "$entry/arm64" "$entry/arm64.complete" 2> /dev/null || "$SUDO" -n rm -rf "$entry/arm64" "$entry/arm64.complete" > /dev/null 2>&1
      present "$entry/arm64" && stop 8 "$title $version: cannot remove what an earlier builder left of it"
      rmdir "$entry" 2> /dev/null
      say "cleaned $folder/$version/arm64"
    fi
  done
}

skip_ruby() {
  rm -rf "$dest"
  rmdir "$INSTALL_TC/Ruby" 2> /dev/null
  say "skipped Ruby $version $(printf '%s\n' "$1" | head -n 1)"
}

# The library the loader names when a program does not start for want of it. Such a build would not start in a job VM
# of the same image either, so it is left out and the build goes on.
missing_library() {
  printf '%s\n' "$1" | sed -n 's/.*[: ]\(lib[^ :]*\.so[^ :]*\): cannot open shared object file.*/\1/p' | head -n 1
}

skip_setup() {
  left=${TC:?}/${folder:?}/${version:?}
  rm -rf "$left" 2> /dev/null || "$SUDO" -n rm -rf "$left" > /dev/null 2>&1
  rmdir "$TC/$folder" 2> /dev/null
  say "skipped $title $version needs $1, which this builder does not have"
}

tool() {
  plan_line "${SAND_TCB_LINE:?}"
  [ -n "${file:-}" ] || stop 8 "plan.tsv has no line ${SAND_TCB_LINE}"
  mkdir -p "$STATE" 2> /dev/null
  started=$(date +%s)
  case $kind in
    setup)
\#(platform.beforeSetup)
      w=$(mktemp -d "$TMP/sand-tcb.XXXXXX") || stop 8 "$title $version: cannot make a folder to unpack in"
      if ! tar -xzf "$IN/$file" -C "$w" 2> "$STATE/setup.log"; then
        rm -rf "$w"
        stop 8 "$title $version: cannot unpack $file: $(tail -n 1 "$STATE/setup.log")"
      fi
      if ! (cd "$w" && env RUNNER_TOOL_CACHE="$INSTALL_TC" AGENT_TOOLSDIRECTORY="$INSTALL_TC" bash ./setup.sh) > "$STATE/setup.log" 2>&1; then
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
          if [ "$out" != "v$version" ]; then
            lib=$(missing_library "$out")
            [ -n "$lib" ] || stop 8 "$title $version: node --version printed $out"
            skip_setup "$lib"
            return 0
          fi
          ;;
        go)
          out=$("$TC/go/$version/arm64/bin/go" version 2>&1)
          case $out in
            *"go$version"*) ;;
            *)
              lib=$(missing_library "$out")
              [ -n "$lib" ] || stop 8 "$title $version: go version printed $out"
              skip_setup "$lib"
              return 0
              ;;
          esac
          ;;
      esac
      ;;
    ruby)
      dest=$INSTALL_TC/Ruby/$version
      mkdir -p "$dest" && tar -xzf "$IN/$file" -C "$dest" 2> /dev/null || stop 8 "$title $version: cannot unpack $file"
\#(platform.ruby)
      ;;
    *)
      stop 8 "plan.tsv line ${SAND_TCB_LINE} is not a tool"
      ;;
  esac
  say "installed $title $version $(($(date +%s) - started))"
}

# Each Python version runs from where jobs find it: $1 is the version, $2 its python3, $3 where that is.
check_python() {
  out=$("$2" -c 'import ssl, sqlite3, ctypes, venv; print(ssl.OPENSSL_VERSION)' 2>&1) || stop 9 "Python $1 does not run from $3: $(printf '%s' "$out" | tail -n 1)"
  pip=$("$2" -m pip --version 2>&1) || stop 9 "Python $1: pip does not run from $3: $(printf '%s' "$pip" | tail -n 1)"
  certifi=$("$2" -c 'import certifi; print(certifi.__version__)' 2> /dev/null) || certifi=unknown
  say "python $1 pip=$(printf '%s' "$pip" | awk '{ print $2 }') certifi=$certifi $out"
}

\#(platform.python)

# sand is the only writer of the archive folder: the runner trusts an archive there by its name alone, and steps and
# scripts can write anywhere on the volume, so the folder is laid out again last and every file in it is checked.
actions() {
  A=$V/actionarchivecache
  same_as_sand actions.tsv "${SAND_TCB_ACTIONS_SHA:-}"
  same_as_sand archives.sha256 "${SAND_TCB_ARCHIVES_SHA:-}"
  mkdir -p "$STATE" 2> /dev/null
  rm -rf "$A" 2> /dev/null || "$SUDO" -n rm -rf "$A" > /dev/null 2>&1
  present "$A" && stop 10 "cannot empty $A"
  mkdir -p "$A" || stop 10 "cannot make $A"
  while IFS=$TAB read -r kind a b c; do
    case $kind in
      release)
        tar -xzf "$IN/$a" -C "$A" 2> /dev/null || stop 10 "cannot unpack $a"
        ;;
      remove)
        for d in "$A"/*; do
          n=${d##*/}
          [ "$(printf '%s' "$n" | tr '[:upper:]' '[:lower:]')" = "$a" ] && rm -rf "$d"
        done
        ;;
      add)
        mkdir -p "$A/$a" && cp "$IN/$c" "$A/$a/$b.tar.gz" || stop 10 "cannot copy $c"
        ;;
    esac
  done < "$IN/actions.tsv"
  (cd "$A" && find . ! -type d) | sed 's|^\./||' | LC_ALL=C sort > "$STATE/archives.found"
  cut -c 67- "$IN/archives.sha256" | LC_ALL=C sort > "$STATE/archives.expected"
  p=$(LC_ALL=C comm -13 "$STATE/archives.found" "$STATE/archives.expected" | head -n 1)
  [ -z "$p" ] || archives_differ "$p is missing"
  p=$(LC_ALL=C comm -23 "$STATE/archives.found" "$STATE/archives.expected" | head -n 1)
  [ -z "$p" ] || archives_differ "$p is not one sand fetched"
  while IFS= read -r entry; do
    sum=${entry%%  *}
    p=${entry#*  }
    { [ -f "$A/$p" ] && [ ! -L "$A/$p" ]; } || archives_differ "$p is not a regular file"
    [ "$(shasum -a 256 "$A/$p" | cut -d ' ' -f 1)" = "$sum" ] || archives_differ "$p has another SHA-256 than the one sand fetched"
  done < "$IN/archives.sha256"
  say "actions repositories=$(find "$A" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ') archives=$(wc -l < "$STATE/archives.expected" | tr -d ' ')"
}

same_as_sand() {
  { [ -n "$2" ] && [ "$(shasum -a 256 "$IN/$1" 2> /dev/null | cut -d ' ' -f 1)" = "$2" ]; } \
    || stop 10 "the builder's copy of $1 is not the one sand wrote, so the archive step does not use it"
}

archives_differ() {
  stop 10 "the volume's action archives do not match what sand fetched: $1"
}

# The setup actions, run by the driver with the runner's own Node from the share. The token file sand wrote over SSH
# standard input goes when the driver ends, whatever happened.
steps() {
  D=$IN/steps
  W=$HOME/.sand-tcb/work
  node=$(sed -n 1p "$D/node.txt" 2> /dev/null)
  if [ -z "$node" ] || [ ! -f "$D/node/$node/node" ]; then
    rm -f "$TOKEN"
    stop 18 "the share holds no Node for the steps"
  fi
  chmod 755 "$D"/node/*/node 2> /dev/null
  if ! { rm -rf "$W" && mkdir -p "$W"; }; then
    rm -f "$TOKEN"
    stop 18 "cannot make $W"
  fi
  "$D/node/$node/node" "$D/driver.js" "$IN" "$W" "$TOKEN" "$V"
  rc=$?
  rm -f "$TOKEN"
  [ "$rc" -eq 0 ] || exit 18
}

# Before the marker. No tool-cache entry may be a link, nor the folders that hold them: a link could lead out of the
# volume into the guest's own files, and guests link entries by name without opening them. The one exception is a link
# in an entry of a Python version sand's own step installed, into the framework that step copied. Every path sand or a
# step named is resolved after following links, never run: candidates holds the paths the steps asked for, as sand
# read them from the steps' report. And the volume must hold no copy of the token, plain or in base64.
sand_python() { case " ${SAND_TCB_PYTHON:-} " in *" $1 "*) return 0 ;; esac; return 1; }
into_framework() {
  case $1 in
    *..*) return 1 ;;
    /Library/Frameworks/Python.framework/Versions/* | /Library/Frameworks/PythonT.framework/Versions/*) return 0 ;;
  esac
  return 1
}
checks() {
  trap 'rm -f "$SCAN"' EXIT
  VR=$(real_dir "$V")
  for d in "$TC" "$V/Library" "$V/Library/Frameworks" "$V/Library/Frameworks/"*.framework "$V/Library/Frameworks/"*.framework/Versions; do
    [ -L "$d" ] && stop 16 "${d#"$V"/} is a link (to $(readlink "$d"))"
  done
  for t in "$TC"/* "$TC"/*/* "$TC"/*/*/*; do
    [ -L "$t" ] || continue
    e=${t#"$TC"/}
    case $e in
      Python/*/*)
        v=${e#Python/}
        sand_python "${v%%/*}" && into_framework "$(readlink "$t")" && continue
        ;;
    esac
    stop 16 "hostedtoolcache/$e is a link (to $(readlink "$t"))"
  done
  for c in "$TC"/*/*/*.complete; do
    a=${c%.complete}
    [ -f "$c" ] && [ -d "$a" ] && say "entry ${a#"$TC"/}"
  done
  for list in "$IN/checks.list" "$IN/candidates"; do
    [ -f "$list" ] || continue
    while read -r id encoded listing; do
      [ -n "$id" ] || continue
      p=$(printf '%s' "$encoded" | base64 -d 2> /dev/null) || continue
      [ "$list" = "$IN/checks.list" ] && p=$V$p
      r=$(resolve "$p")
      rc=$?
      exists=0
      [ "$rc" -eq 0 ] && exists=1
      inside=0
      if [ "$rc" -ne 1 ]; then
        case $r in "$VR" | "$VR"/*) inside=1 ;; esac
      fi
      say "checked $id $exists $inside $(b64 "$r")"
      [ "$listing" = 1 ] && [ "$exists" = 1 ] && [ "$inside" = 1 ] && [ -d "$r" ] || continue
      names=
      total=0
      for f in "$r"/* "$r"/.[!.]*; do
        present "$f" || continue
        fr=$(resolve "$f") || continue
        case $fr in "$VR"/*) ;; *) continue ;; esac
        [ -f "$fr" ] && [ -x "$fr" ] || continue
        total=$((total + 1))
        [ "$total" -le 50 ] && names="$names $(b64 "${f##*/}")"
      done
      say "exec $id $total$names"
    done < "$list"
  done
  # The scan reads as root, so no file a step made unreadable is left out, skips devices and FIFOs, which would block
  # it, and fails on any file it could not read.
  if [ "${SAND_TCB_SCAN:-}" = 1 ]; then
    [ -s "$SCAN" ] || stop 17 "the token scan got no patterns"
    mkdir -p "$STATE" 2> /dev/null
    "$SUDO" -n grep -rlF -D skip -f "$SCAN" "$V" > "$STATE/scan.out" 2> "$STATE/scan.err"
    rc=$?
    found=$(head -n 1 "$STATE/scan.out")
    rm -f "$STATE/scan.out"
    [ -z "$found" ] || stop 17 "\${volume}${found#"$V"}"
    [ "$rc" -le 1 ] || stop 19 "$(grep -v '^[[:space:]]*$' "$STATE/scan.err" | tail -n 1)"
  fi
}

finish() {
  for d in hostedtoolcache Library actionarchivecache; do
    say "size $d $(du -sk "$V/$d" 2> /dev/null | awk '{ print $1 }')"
  done
  say "foreign $(find "$V/hostedtoolcache" "$V/Library" "$V/actionarchivecache" ! -user "$(id -u)" 2> /dev/null | wc -l | tr -d ' ')"
  # The marker goes last: a volume without it is never taken for a finished one. Line 1 is the layout version. What a
  # step left under its names goes first, so the marker is written into a file of its own, never through a link.
  rm -rf "$V/.sand-tool-cache.tmp" "$V/.sand-tool-cache" 2> /dev/null \
    || "$SUDO" -n rm -rf "$V/.sand-tool-cache.tmp" "$V/.sand-tool-cache" > /dev/null 2>&1
  { present "$V/.sand-tool-cache.tmp" || present "$V/.sand-tool-cache"; } && stop 12 "cannot remove what a step left in place of the marker"
  printf '1\nuid=%s\nname=%s\nbuilt=%s\n' "$(id -u)" "$NAME" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$V/.sand-tool-cache.tmp" \
    && mv "$V/.sand-tool-cache.tmp" "$V/.sand-tool-cache" || stop 12 "cannot write the marker"
  sync
  say "used $(used_kb "$V")"
\#(platform.unmount)
  say "unmounted"
}

case $STEP in
  prepare) prepare ;;
  cleanup) cleanup ;;
  tool) tool ;;
  python) python ;;
  steps) steps ;;
  actions) actions ;;
  checks) checks ;;
  finish) finish ;;
  *) stop 2 "unknown step $STEP" ;;
esac
exit 0
"""#
    }

    struct Report: Equatable, Sendable {
        var lines: [String: [String]] = [:]

        init(stdout: String) {
            for line in stdout.split(whereSeparator: \.isNewline) where line.hasPrefix(Self.prefix) {
                let rest = line.dropFirst(Self.prefix.count)
                let key = rest.prefix { $0 != " " }
                let value = rest.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                lines[String(key), default: []].append(value)
            }
        }

        static let prefix = "SAND_TCB "

        // Only the lines a Report reads, each with its newline.
        static func lines(of stdout: String) -> String {
            stdout.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }.map { $0 + "\n" }.joined()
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

    static func reason(exitCode: Int32, stderr: String, guest: GuestOS = .macos) -> String {
        let detail = stderr.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let reason: String
        switch Exit(rawValue: exitCode) {
        case .notMounted:
            reason = "the cache's volume did not mount in the builder"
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
            reason = guest == .linux
                ? "sudo -n does not work in the builder, which needs it to format and mount the disk and give the volume to its user"
                : "sudo -n does not work in the builder, which needs it to install Python and give the volume to its user"
        case .copy:
            reason = "the builder could not copy the share onto its own disk"
        case .unverified:
            reason = guest == .linux ? "the image did not pass e2fsck -fn" : "the half-built image did not pass diskutil verifyVolume"
        case .link:
            reason = "a tool-cache entry is a link"
        case .token:
            reason = "the volume holds the token"
        case .steps:
            reason = "a setup step failed"
        case .scan:
            reason = "the token scan could not read the whole volume"
        case .volumes:
            reason = "the image holds a volume besides the cache's own"
        case .leftLink:
            reason = "a step left a link where sand writes on the volume"
        case .refused:
            reason = "the attached disk is not provably the image sand made for this build, so the builder wrote nothing to it"
        case .format:
            reason = "formatting the attached disk failed or did not make the volume sand asked for"
        case nil where exitCode == 255:
            reason = "SSH to the builder failed"
        case nil:
            reason = "the builder step ended with exit code \(exitCode)"
        }
        return detail.isEmpty ? reason : "\(reason) (\(StepText.escaped(detail)))"
    }
}
