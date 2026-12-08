import Foundation
import Testing
@testable import sand

/// A builder guest inside one temporary folder, which is also its home, and the builder script run against it with
/// `env -i` under /bin/sh, as run.sh runs it. sudo, diskutil, mdutil, plutil, mount, df, stat and mount_virtiofs are
/// stubs that record their arguments; the volume counts as mounted while a file named `mounted` exists, and
/// `diskutil unmount` removes it. Every step but prepare reads the copy of the share prepare would have made.
private final class BuilderTree {
    struct Result {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        func has(_ line: String) -> Bool {
            stdout.split(separator: "\n").contains { $0 == line }
        }
    }

    enum Sudo {
        case works
        /// Runs the command, and lets mkdir make a folder under one only root could write to.
        case asRoot
        case refused
    }

    /// What GitHub's Ruby builds load from Homebrew, by the file of the build that loads it.
    static let gmp = "/opt/homebrew/opt/gmp/lib/libgmp.10.dylib"
    static let libyaml = "/opt/homebrew/opt/libyaml/lib/libyaml-0.2.dylib"
    static let openSSL4 = ["/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib", "/opt/homebrew/opt/openssl@4/lib/libcrypto.4.dylib"]
    static let openSSL3 = ["/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib", "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"]
    static let readline = "/opt/homebrew/opt/readline/lib/libreadline.8.dylib"
    /// 3.3 and newer: gmp from ruby and libruby, OpenSSL 4 and libyaml from their extensions.
    static let currentBuild = [
        "bin/ruby": [gmp],
        "lib/libruby.3.4.dylib": [gmp, "/Users/runner/hostedtoolcache/Ruby/3.4.7/arm64/lib/libruby.3.4.dylib"],
        "lib/ruby/3.4.0/arm64-darwin24/openssl.bundle": openSSL4,
        "lib/ruby/3.4.0/arm64-darwin24/psych.bundle": [libyaml],
        "lib/ruby/3.4.0/arm64-darwin24/zlib.bundle": ["/usr/lib/libz.1.dylib"],
    ]
    /// 3.2: no gmp, though its configure flags name it, OpenSSL 3, and readline.
    static let olderBuild = [
        "bin/ruby": [],
        "lib/libruby.3.2.dylib": ["--with-gmp-dir=/opt/homebrew/opt/gmp", "-L/opt/homebrew/Cellar/gmp/6.3.0/lib"],
        "lib/ruby/3.2.0/arm64-darwin23/openssl.bundle": openSSL3,
        "lib/ruby/3.2.0/arm64-darwin23/psych.bundle": [libyaml],
        "lib/ruby/3.2.0/arm64-darwin23/readline.bundle": [readline],
    ]

    let root: URL
    var share: URL { root.appendingPathComponent("Volumes/My Shared Files/sand-tool-cache-build") }
    var copy: URL { root.appendingPathComponent(".sand-tcb/in") }
    var volume: URL { root.appendingPathComponent("Volumes/SandToolCache-legacy") }
    var toolCache: URL { volume.appendingPathComponent("hostedtoolcache") }
    var frameworks: URL { root.appendingPathComponent("Library/Frameworks") }
    var runnerToolCache: URL { root.appendingPathComponent("Users/runner/hostedtoolcache") }
    private var stubs: URL { root.appendingPathComponent("stubs") }
    private var calls: URL { root.appendingPathComponent("calls.log") }
    var mountedFlag: URL { root.appendingPathComponent("mounted") }
    var freeFile: URL { root.appendingPathComponent("free-kb") }
    var usedFile: URL { root.appendingPathComponent("used-kb") }
    var plan: [String] = []
    var actions: [String] = []
    /// What the archive step must lay out, by path in the archive folder, with its SHA-256.
    var archives: [String: String] = [:]
    var extraEnvironment: [String: String] = [:]
    var writesShare = true

    init(mounted: Bool = true, homebrew: [String] = [gmp, libyaml] + openSSL4, runnerHome: Bool = true) throws {
        root = try TemporaryFolders.make("builder")
        for folder in [share, volume, frameworks, stubs, root.appendingPathComponent("private/tmp")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if runnerHome {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Users/runner"), withIntermediateDirectories: true)
        }
        for library in homebrew {
            try file(root.appendingPathComponent(String(library.dropFirst())))
        }
        if mounted {
            try file(mountedFlag)
        }
        try file(freeFile, "99999999")
        try file(usedFile, "2500000")
    }

    func file(_ url: URL, _ contents: String = "", executable: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).writeUnsynced(to: url)
        if executable {
            chmod(url.path, 0o755)
        }
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func read(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    func target(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    var recordedCalls: [String] {
        (read(calls) ?? "").split(separator: "\n").map(String.init)
    }

    /// A tarball in the share made from a folder of files, each path relative to the tarball's root.
    func tarball(_ name: String, _ files: [String: String]) async throws {
        let source = try TemporaryFolders.make("tarball")
        for (path, contents) in files {
            try file(source.appendingPathComponent(path), contents, executable: path.hasSuffix(".sh") || path.contains("/bin/"))
        }
        let destination = share.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await runChild("/usr/bin/tar", ["-czf", destination.path, "-C", source.path] + files.keys.sorted())
    }

    func nodeTarball(_ version: String = "24.23.0", setup: String? = nil) async throws {
        try await tarball("node-\(version)-darwin-arm64.tar.gz", ["setup.sh": setup ?? """
            #!/bin/bash
            d="$RUNNER_TOOL_CACHE/node/\(version)/arm64"
            mkdir -p "$d/bin"
            printf '#!/bin/bash\\necho v\(version)\\n' > "$d/bin/node"
            chmod +x "$d/bin/node"
            touch "$RUNNER_TOOL_CACHE/node/\(version)/arm64.complete"
            """])
        plan.append("setup\tnode\t\(version)\tnode-\(version)-darwin-arm64.tar.gz\tNode")
    }

    /// Like the pkg's setup.sh: other patches of the minor lose their arm64 folder, the framework goes into
    /// /Library/Frameworks, and the entry links to it absolutely.
    func pythonTarball(_ version: String = "3.12.10", python3: String = BuilderTree.workingPython) async throws {
        let minor = version.split(separator: ".").prefix(2).joined(separator: ".")
        try await tarball("python-\(version)-darwin-arm64.tar.gz", ["setup.sh": """
            #!/bin/bash
            [ -d "$RUNNER_TOOL_CACHE/Python" ] && find "$RUNNER_TOOL_CACHE/Python" -name '\(minor).*' | while read v; do rm -rf "$v/arm64"; done
            fw="$SAND_TCB_ROOT/Library/Frameworks/Python.framework/Versions/\(minor)"
            mkdir -p "$fw/bin"
            cat > "$fw/bin/python3" << 'PY'
            \(python3)
            PY
            chmod +x "$fw/bin/python3"
            e="$RUNNER_TOOL_CACHE/Python/\(version)/arm64"
            mkdir -p "$e"
            ln -s /Library/Frameworks/Python.framework/Versions/\(minor)/bin "$e/bin"
            touch "$RUNNER_TOOL_CACHE/Python/\(version)/arm64.complete"
            """])
        plan.append("setup\tPython\t\(version)\tpython-\(version)-darwin-arm64.tar.gz\tPython")
    }

    static let workingPython = """
        #!/bin/bash
        case "$1" in
          -m) echo "pip 25.1 from somewhere" ;;
          -c) case "$2" in *certifi*) echo 2025.1.31 ;; *) echo "OpenSSL 3.0.15" ;; esac ;;
        esac
        """

    /// A Ruby that loads only from /Users/runner/hostedtoolcache, as GitHub's builds do. Each file of `loads` holds
    /// the paths it loads between NUL bytes, as a Mach-O file's load commands do, and `bin/ruby` holds them in a comment.
    func rubyTarball(_ version: String = "3.4.7", ruby: String? = nil, gem: String = "#!/bin/bash\necho 3.6.9", loads: [String: [String]] = BuilderTree.currentBuild) async throws {
        let script = ruby ?? """
            #!/bin/bash
            case "$0" in
              */Users/runner/hostedtoolcache/Ruby/*) printf '\(version)' ;;
              *) echo "dyld: Library not loaded: /Users/runner/hostedtoolcache/Ruby/\(version)/arm64/lib/libruby.dylib" >&2; exit 1 ;;
            esac
            """
        var files = ["arm64/bin/gem": gem]
        for (path, libraries) in loads {
            files["arm64/" + path] = "\0" + libraries.joined(separator: "\0") + "\0"
        }
        let comment = (loads["bin/ruby"] ?? []).map { "# \($0)\n" }.joined()
        files["arm64/bin/ruby"] = script.replacingOccurrences(of: "#!/bin/bash\n", with: "#!/bin/bash\n" + comment)
        try await tarball("ruby-\(version)-darwin-arm64.tar.gz", files)
        plan.append("ruby\tRuby\t\(version)\truby-\(version)-darwin-arm64.tar.gz\tRuby")
    }

    private func stub(_ name: String, _ body: String) throws -> String {
        let url = stubs.appendingPathComponent(name)
        try file(url, "#!/bin/bash\nprintf '\(name) %s\\n' \"$*\" >> '\(calls.path)'\n" + body + "\n", executable: true)
        return url.path
    }

    static func sudoBody(_ sudo: Sudo) -> String {
        switch sudo {
        case .works:
            return #"[ "$1" = -n ] && shift; exec "$@""#
        case .asRoot:
            return #"""
                [ "$1" = -n ] && shift
                if [ "$1" = mkdir ]; then
                  p=$3; while [ ! -e "$p" ]; do p=$(dirname "$p"); done
                  if [ -d "$p" ] && [ ! -w "$p" ]; then chmod u+w "$p"; "$@"; rc=$?; chmod u-w "$p"; exit $rc; fi
                fi
                exec "$@"
                """#
        case .refused:
            return "exit 1"
        }
    }

    func sha(_ url: URL) throws -> String {
        GitHubToolData.sha(try Data(contentsOf: url))
    }

    /// The share as sand writes it: the plan, the action lines, the archives list and the SHA-256 of every file.
    func writeShare() throws {
        try Data(plan.map { $0 + "\n" }.joined().utf8).writeUnsynced(to: share.appendingPathComponent("plan.tsv"))
        try Data(actions.map { $0 + "\n" }.joined().utf8).writeUnsynced(to: share.appendingPathComponent("actions.tsv"))
        try Data(ToolCacheBuildCycle.sumLines(archives).map { $0 + "\n" }.joined().utf8).writeUnsynced(to: share.appendingPathComponent("archives.sha256"))
        var sums: [String: String] = [:]
        for case let url as URL in FileManager.default.enumerator(at: share, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init() {
            let path = String(url.standardizedFileURL.path.dropFirst(share.standardizedFileURL.path.count + 1))
            if path != "files.sha256", (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                sums[path] = try sha(url)
            }
        }
        try Data(ToolCacheBuildCycle.sumLines(sums).map { $0 + "\n" }.joined().utf8).writeUnsynced(to: share.appendingPathComponent("files.sha256"))
    }

    @discardableResult
    /// `changeCopy` runs once the copy of the share is in place, as a script that runs before the step could change it.
    func run(_ step: String, line: Int? = nil, sudo: Sudo = .works, diskutil: String = "", statUID: String? = nil, partitions: [String] = ["disk0s1", "disk0s2"], diskBytes: Int = 100_000, afterResizeKB: String = "99999999", mountVirtiofs: String = "exit 1", volumes: Int = 1, changeCopy: (BuilderTree) throws -> Void = { _ in }) async throws -> Result {
        if writesShare {
            try writeShare()
        }
        var lists: [String: String] = [:]
        if step == "actions" {
            lists["SAND_TCB_ACTIONS_SHA"] = try sha(share.appendingPathComponent(ToolCacheBuilderGuest.actionsList))
            lists["SAND_TCB_ARCHIVES_SHA"] = try sha(share.appendingPathComponent(ToolCacheBuilderGuest.archivesList))
        }
        if step != "prepare", exists(share) {
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: share, to: copy)
            try changeCopy(self)
        }
        let sudoStub = try stub("sudo", Self.sudoBody(sudo))
        let partitionList = partitions.enumerated().map { "    \($0.offset)) echo \($0.element) ;;" }.joined(separator: "\n")
        let diskutilStub = try stub("diskutil", """
            case "$1 $2" in
              "unmount SandToolCache-legacy") rm -f '\(mountedFlag.path)' ;;
              "apfs resizeContainer") echo \(afterResizeKB) > '\(freeFile.path)' ;;
              "info -plist") echo store-plist ;;
              "list -plist") echo list-plist ;;
              "apfs list") echo apfs-plist ;;
            esac
            \(diskutil)
            """)
        let plutilStub = try stub("plutil", """
            case "$2" in
              APFSPhysicalStores.0.APFSPhysicalStore) echo disk0s2 ;;
              APFSContainerReference) echo disk5 ;;
              Containers.0.Volumes) echo \(volumes) ;;
              AllDisksAndPartitions.0.Size) echo \(diskBytes) ;;
              AllDisksAndPartitions.0.Partitions) echo \(partitions.count) ;;
              AllDisksAndPartitions.0.Partitions.*.Size) echo 1000 ;;
              AllDisksAndPartitions.0.Partitions.*.Content) echo Apple_APFS_Recovery ;;
              AllDisksAndPartitions.0.Partitions.*.DeviceIdentifier)
                n=${2#AllDisksAndPartitions.0.Partitions.}; n=${n%.DeviceIdentifier}
                case $n in
            \(partitionList)
                esac ;;
            esac
            """)
        let mountStub = try stub("mount", "[ -e '\(mountedFlag.path)' ] && echo '/dev/disk4s1 on \(volume.path) (apfs, local, journaled)'; exit 0")
        let dfStub = try stub("df", "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/x 1 %s %s 1%% %s\\n' \"$(cat '\(usedFile.path)')\" \"$(cat '\(freeFile.path)')\" \"$2\"")
        let mdutilStub = try stub("mdutil", #"[ "$1" = -s ] && printf '%s:\n\tIndexing disabled.\n' "$2"; exit 0"#)
        let statStub = try stub("stat", statUID.map { "echo \($0)" } ?? #"exec /usr/bin/stat "$@""#)
        let mountVirtiofsStub = try stub("mount_virtiofs", mountVirtiofs)
        let script = root.appendingPathComponent("builder.sh")
        try file(script, ToolCacheBuilderGuest.script(.macos))
        var environment = [
            "HOME": root.path,
            "SAND_TCB_STEP": step,
            "SAND_TCB_NAME": "legacy",
            "SAND_TCB_ROOT": root.path,
            "SAND_TCB_SUDO": sudoStub,
            "SAND_TCB_DISKUTIL": diskutilStub,
            "SAND_TCB_PLUTIL": plutilStub,
            "SAND_TCB_MOUNT": mountStub,
            "SAND_TCB_DF": dfStub,
            "SAND_TCB_MDUTIL": mdutilStub,
            "SAND_TCB_STAT": statStub,
            "SAND_TCB_MOUNT_VIRTIOFS": mountVirtiofsStub,
            "SAND_TCB_SHARE_WAIT": "0",
            "SAND_TCB_VOLUME_WAIT": "0",
            "SAND_TCB_MIN_FREE_KB": "1000",
            "SAND_TCB_ROUTE": "/usr/bin/true",
        ]
        if let line {
            environment["SAND_TCB_LINE"] = String(line)
        }
        environment.merge(lists) { $1 }
        environment.merge(extraEnvironment) { $1 }
        let run = try await runChild("/usr/bin/env", ["-i"] + environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + ["/bin/sh", script.path], in: root)
        return Result(exitCode: run.status, stdout: run.stdout, stderr: run.stderr)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheBuilderScriptTests {
    @Test func theScriptsAreValidForTheShellRunShRunsThemWith() async throws {
        let folder = try TemporaryFolders.make("script")
        let scripts = [
            "builder.sh": ToolCacheBuilderGuest.script(.macos), "linux-builder.sh": ToolCacheBuilderGuest.script(.linux), "run.sh": ToolCacheBuilderGuest.runScript,
            "start.sh": ToolCacheBuilderGuest.startScript(id: "tool-1", text: "true"), "poll.sh": ToolCacheBuilderGuest.pollScript(id: "tool-1"),
            "stop.sh": ToolCacheBuilderGuest.stopGroupScript(pid: 812),
        ]
        for (name, text) in scripts {
            try Data(text.utf8).writeUnsynced(to: folder.appendingPathComponent(name))
            #expect(try await runChild("/bin/sh", ["-n", folder.appendingPathComponent(name).path]).status == 0, "\(name)")
        }
    }

    @Test func eachStepIsOneSSHCommandThatNamesItsStep() {
        #expect(ToolCacheBuilderGuest.command(.tool, name: "legacy", line: 3).hasPrefix("SAND_TCB_STEP=tool\nSAND_TCB_NAME=legacy\nSAND_TCB_LINE=3\nset -u\n"))
        #expect(ToolCacheBuilderGuest.command(.actions, name: "legacy", lists: .init(actions: "aa", archives: "bb")).hasPrefix("SAND_TCB_STEP=actions\nSAND_TCB_NAME=legacy\nSAND_TCB_ACTIONS_SHA=aa\nSAND_TCB_ARCHIVES_SHA=bb\nset -u\n"))
        #expect(ToolCacheBuilderGuest.command(.prepare, name: "legacy", seal: true, filesSum: "ab12").hasPrefix("SAND_TCB_STEP=prepare\nSAND_TCB_NAME=legacy\nSAND_TCB_SEAL=1\nSAND_TCB_FILES_SHA=ab12\nset -u\n"))
        #expect(ToolCacheBuilderGuest.userScript("make tools", name: "legacy").hasSuffix("export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='/Volumes/SandToolCache-legacy/actionarchivecache'\nmake tools"))
    }

    // MARK: prepare

    @Test func prepareTakesTheVolumeTurnsSpotlightOffAndReportsTheGuest() async throws {
        let t = try BuilderTree()
        let result = try await t.run("prepare")

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.recordedCalls.contains("sudo -n chown \(getuid()):\(getgid()) \(t.volume.path)"))
        #expect(t.recordedCalls.contains("sudo -n \(t.root.path)/stubs/mdutil -i off \(t.volume.path)"))
        #expect(t.recordedCalls.contains("sudo -n touch \(t.volume.path)/.fseventsd/no_log"))
        #expect(t.exists(t.volume.appendingPathComponent(".metadata_never_index")))
        #expect(result.has("SAND_TCB volume mounted=by-itself waited=0s"))
        #expect(result.has("SAND_TCB user \(NSUserName()) uid=\(getuid()) gid=\(getgid())"))
        #expect(result.has("SAND_TCB spotlight Indexing disabled."))
        #expect(!t.recordedCalls.contains { $0.contains("resizeContainer") })
    }

    // A resume mounts the share again where the guest has it, and the macOS fallback renewal names the interface.
    @Test func prepareSaysWhereTheShareIsAndTheDefaultRoutesInterface() async throws {
        let t = try BuilderTree()
        let route = t.root.appendingPathComponent("stubs/route")
        try t.file(route, "#!/bin/sh\n[ \"$*\" = '-n get default' ] || exit 1\nprintf '   route to: default\\n  interface: en7\\n'\n", executable: true)
        t.extraEnvironment["SAND_TCB_ROUTE"] = route.path

        let result = try await t.run("prepare")

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB share /Volumes/My Shared Files"))
        #expect(result.has("SAND_TCB interface en7"))
    }

    @Test func withoutSudoTheBuildStopsWith13() async throws {
        let t = try BuilderTree()
        await #expect(try t.run("prepare", sudo: .refused).exitCode == 13)
    }

    @Test func aMissingShareStopsWith7() async throws {
        let t = try BuilderTree()
        t.writesShare = false
        await #expect(try t.run("prepare").exitCode == 7)
    }

    @Test func aVolumeThatDoesNotMountStopsWith3AfterDiskutilTried() async throws {
        let t = try BuilderTree(mounted: false)
        let result = try await t.run("prepare", diskutil: #"[ "$1" = mount ] && exit 1; exit 0"#)
        #expect(result.exitCode == 3)
        #expect(result.stderr == "SandToolCache-legacy did not mount within 0s, and diskutil mount SandToolCache-legacy did not mount it\n")
        #expect(t.recordedCalls.contains("diskutil mount SandToolCache-legacy"))
        #expect(t.recordedCalls.contains("sudo -n \(t.root.path)/stubs/diskutil mount SandToolCache-legacy"))
    }

    @Test func aVolumeThatDiskutilMountsIsUsed() async throws {
        let t = try BuilderTree(mounted: false)
        let result = try await t.run("prepare", diskutil: #"[ "$1" = mount ] && touch '\#(t.mountedFlag.path)'; exit 0"#)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB volume mounted=diskutil waited=0s"))
    }

    @Test func aVolumeThatAlreadyHoldsACacheStopsWith4() async throws {
        let t = try BuilderTree()
        try t.file(t.volume.appendingPathComponent(".sand-tool-cache"), "1\n")
        await #expect(try t.run("prepare").exitCode == 4)
    }

    @Test func aChownThatDoesNotTakeStopsWith5() async throws {
        let t = try BuilderTree()
        await #expect(try t.run("prepare", statUID: "0").exitCode == 5)
    }

    @Test func aShortBuilderDiskIsRepairedThenGrown() async throws {
        let t = try BuilderTree()
        try t.file(t.freeFile, "10")
        let result = try await t.run("prepare")
        #expect(result.exitCode == 0, "\(result.stderr)")
        let calls = t.recordedCalls
        let repair = try #require(calls.firstIndex(of: "sudo -n \(t.root.path)/stubs/diskutil repairDisk disk0"))
        let resize = try #require(calls.firstIndex(of: "sudo -n \(t.root.path)/stubs/diskutil apfs resizeContainer disk0s2 0"))
        #expect(repair < resize)
        #expect(result.has("SAND_TCB disk grew disk0s2 from=1000 to=1000"))
    }

    @Test func aBuilderDiskWithNothingLeftToGrowIntoIsNotResized() async throws {
        let t = try BuilderTree()
        try t.file(t.freeFile, "10")
        let result = try await t.run("prepare", diskBytes: 2_000 + 40_960)
        #expect(result.exitCode == 6)
        #expect(result.has("SAND_TCB disk unchanged"))
        #expect(!t.recordedCalls.contains { $0.contains("resizeContainer") || $0.contains("repairDisk") })
    }

    @Test func aDiskThatStaysShortStopsWith6() async throws {
        let t = try BuilderTree()
        try t.file(t.freeFile, "10")
        let result = try await t.run("prepare", afterResizeKB: "20")
        #expect(result.exitCode == 6)
        #expect(result.stderr.contains("the builder's own disk has 0 MB free"))
    }

    @Test func aContainerThatIsNotTheLastPartitionIsNotGrown() async throws {
        let t = try BuilderTree()
        try t.file(t.freeFile, "10")
        let result = try await t.run("prepare", partitions: ["disk0s1", "disk0s2", "disk0s3"])
        #expect(result.exitCode == 6)
        #expect(result.stderr.contains("the build needs 0 MB; it cannot grow: disk0s3 (Apple_APFS_Recovery) follows the APFS container disk0s2, so it cannot grow"))
        #expect(!t.recordedCalls.contains { $0.contains("repairDisk") })
    }

    // MARK: The copy of the share

    @Test func prepareCopiesTheShareOntoTheBuildersOwnDiskBeforeTheFirstStep() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball()
        let result = try await t.run("prepare")
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.read(t.copy.appendingPathComponent("plan.tsv")) == t.read(t.share.appendingPathComponent("plan.tsv")))
        #expect(try t.sha(t.copy.appendingPathComponent("node-24.23.0-darwin-arm64.tar.gz")) == (try t.sha(t.share.appendingPathComponent("node-24.23.0-darwin-arm64.tar.gz"))))
        // Later steps read only the copy: without the share, a tool still installs.
        t.writesShare = false
        try FileManager.default.removeItem(at: t.share)
        let node = try await t.run("tool", line: 1)
        #expect(node.exitCode == 0, "\(node.stderr)")
        #expect(t.exists(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete")))
    }

    @Test func aCopyThatDoesNotMatchWhatSandWroteStopsWith14NamingTheFile() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball()
        try t.writeShare()
        t.writesShare = false
        let list = t.share.appendingPathComponent("files.sha256")
        let lines = (t.read(list) ?? "").split(separator: "\n").map { line in
            line.hasSuffix("  plan.tsv") ? String(repeating: "0", count: 64) + "  plan.tsv" : String(line)
        }
        try t.file(list, lines.joined(separator: "\n") + "\n")
        let result = try await t.run("prepare")
        #expect(result.exitCode == 14)
        #expect(result.stderr == "the copy of the share does not match what sand wrote: plan.tsv: FAILED\n")
    }

    @Test func withoutTheAutomountFolderPrepareMountsTheShareItself() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball()
        try t.writeShare()
        t.writesShare = false
        let staged = try TemporaryFolders.make("staged").appendingPathComponent("sand-tool-cache-build")
        try FileManager.default.copyItem(at: t.share, to: staged)
        try FileManager.default.removeItem(at: t.share.deletingLastPathComponent())
        let own = t.root.appendingPathComponent(".sand-tcb/share")
        let result = try await t.run("prepare", mountVirtiofs: "cp -R '\(staged.path)' \"$3/\"")
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.recordedCalls.contains("mount_virtiofs -r com.apple.virtio-fs.automount \(own.path)"))
        #expect(result.has("SAND_TCB share \(own.path)"))
        #expect(t.exists(t.copy.appendingPathComponent("node-24.23.0-darwin-arm64.tar.gz")))
    }

    // MARK: A build picked up from its record

    @Test func onAHalfBuiltImagePrepareChecksTheVolumeInsteadOfRefusingIt() async throws {
        let t = try BuilderTree()
        try t.file(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete"))
        t.extraEnvironment["SAND_TCB_PICKUP"] = "1"
        let result = try await t.run("prepare")
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.recordedCalls.contains("diskutil verifyVolume SandToolCache-legacy"))
    }

    @Test func aHalfBuiltImageThatFailsVerifyVolumeStopsWith15() async throws {
        let t = try BuilderTree()
        try t.file(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete"))
        t.extraEnvironment["SAND_TCB_PICKUP"] = "1"
        let result = try await t.run("prepare", diskutil: #"[ "$1" = verifyVolume ] && { echo "error: invalid extent"; echo; exit 1; }; exit 0"#)
        #expect(result.exitCode == 15)
        #expect(result.stderr == "SandToolCache-legacy did not pass diskutil verifyVolume: error: invalid extent\n")
        #expect(t.recordedCalls.contains("sudo -n \(t.root.path)/stubs/diskutil verifyVolume SandToolCache-legacy"))
    }

    // MARK: The sealing builder

    @Test func aSealingPrepareTakesTheVolumeTheStepsFilledAndChecksItOnlyAfterAStop() async throws {
        let t = try BuilderTree()
        try t.file(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete"))
        try t.file(t.volume.appendingPathComponent(".sand-tool-cache"), "1\n")
        t.extraEnvironment["SAND_TCB_SEAL"] = "1"
        let sealing = try await t.run("prepare")
        #expect(sealing.exitCode == 0, "\(sealing.stderr)")
        #expect(!t.recordedCalls.contains { $0.contains("verifyVolume") })

        t.extraEnvironment["SAND_TCB_PICKUP"] = "1"
        let pickedUp = try await t.run("prepare")
        #expect(pickedUp.exitCode == 0, "\(pickedUp.stderr)")
        #expect(t.recordedCalls.contains("diskutil verifyVolume SandToolCache-legacy"))
    }

    // The volume the steps filled could hold a folder that mounts where the share would, so the sealing builder takes
    // only the share whose files.sha256 sand wrote.
    @Test func aSealingPrepareTakesOnlyTheShareWhoseListOfSumsSandWrote() async throws {
        let t = try BuilderTree()
        t.extraEnvironment["SAND_TCB_SEAL"] = "1"
        t.extraEnvironment["SAND_TCB_FILES_SHA"] = String(repeating: "0", count: 64)
        let other = try await t.run("prepare")
        #expect(other.exitCode == ToolCacheBuilderGuest.Exit.copy.rawValue)
        #expect(other.stderr == "the copy of the share does not match what sand wrote: its files.sha256 is not the one sand wrote\n")

        t.extraEnvironment["SAND_TCB_FILES_SHA"] = try t.sha(t.share.appendingPathComponent(ToolCacheBuilderGuest.filesList))
        let same = try await t.run("prepare")
        #expect(same.exitCode == 0, "\(same.stderr)")
    }

    // A second volume would reach every job guest without the token scan.
    @Test(arguments: [1, 2])
    func aSealingPrepareRefusesAnImageWhoseContainerHoldsAnotherVolume(volumes: Int) async throws {
        let t = try BuilderTree()
        t.extraEnvironment["SAND_TCB_SEAL"] = "1"
        let result = try await t.run("prepare", volumes: volumes)
        #expect(t.recordedCalls.contains("diskutil info -plist SandToolCache-legacy"))
        #expect(t.recordedCalls.contains("diskutil apfs list -plist disk5"))
        if volumes == 1 {
            #expect(result.exitCode == 0, "\(result.stderr)")
        } else {
            #expect(result.exitCode == ToolCacheBuilderGuest.Exit.volumes.rawValue)
            #expect(result.stderr == "the APFS container disk5 of SandToolCache-legacy holds 2 volumes, and a cache image holds its own alone\n")
        }
    }

    @Test func aFirstBuildersPrepareDoesNotLookAtTheContainer() async throws {
        let t = try BuilderTree()
        let result = try await t.run("prepare", volumes: 2)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!t.recordedCalls.contains { $0.contains("apfs list") })
    }

    @Test func aPrepareWritesNothingThroughALinkAStepLeftOnTheVolume() async throws {
        let t = try BuilderTree()
        let outsideFolder = t.root.appendingPathComponent("outside-folder")
        let outsideFile = t.root.appendingPathComponent("outside-file")
        try FileManager.default.createDirectory(at: outsideFolder, withIntermediateDirectories: true)
        try t.file(outsideFile, "kept")
        try FileManager.default.createSymbolicLink(at: t.volume.appendingPathComponent(".fseventsd"), withDestinationURL: outsideFolder)
        try FileManager.default.createSymbolicLink(at: t.volume.appendingPathComponent(".metadata_never_index"), withDestinationURL: outsideFile)
        t.extraEnvironment["SAND_TCB_SEAL"] = "1"

        let result = try await t.run("prepare")

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outsideFolder.path).isEmpty)
        #expect(t.read(outsideFile) == "kept")
        #expect(t.target(t.volume.appendingPathComponent(".fseventsd")) == nil)
        #expect(t.target(t.volume.appendingPathComponent(".metadata_never_index")) == nil)
        #expect(t.exists(t.volume.appendingPathComponent(".fseventsd/no_log")))
    }

    // What the steps left on the volume is read and followed, never run: every command the end steps call that a step
    // could have put on the volume would leave a mark, and the marker never goes through a link a step left.
    @Test func theEndStepsRunNothingFromTheVolumeAndWriteTheMarkerIntoAFileOfItsOwn() async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        let marks = t.root.appendingPathComponent("marks")
        let commands = [
            "awk", "base64", "basename", "cat", "comm", "cp", "cut", "date", "dirname", "du", "find", "grep", "head", "id", "ls", "mkdir", "mv", "perl", "printf",
            "readlink", "rm", "sed", "shasum", "sort", "sync", "tail", "tar", "touch", "tr", "wc",
        ]
        let folders = [t.volume.appendingPathComponent("bin"), t.toolCache.appendingPathComponent("Widget/1.0/arm64/bin"), t.volume]
        for folder in folders {
            for command in commands {
                try t.file(folder.appendingPathComponent(command), "#!/bin/sh\necho \(command) >> '\(marks.path)'\n", executable: true)
            }
        }
        try t.file(t.toolCache.appendingPathComponent("Widget/1.0/arm64.complete"))
        let outside = t.root.appendingPathComponent("outside")
        try t.file(outside, "kept")
        try FileManager.default.createSymbolicLink(at: t.volume.appendingPathComponent(".sand-tool-cache.tmp"), withDestinationURL: outside)
        try FileManager.default.createDirectory(at: t.volume.appendingPathComponent(".sand-tool-cache"), withIntermediateDirectories: true)
        let bin = t.volume.appendingPathComponent("bin").path
        try t.file(t.share.appendingPathComponent(ToolCacheBuilderGuest.checksList), "command.make \(Data("/bin/make".utf8).base64EncodedString()) 0\n")
        try t.file(t.share.appendingPathComponent(ToolCacheBuilderGuest.candidatesList), "c1 \(Data(bin.utf8).base64EncodedString()) 1\n")
        t.extraEnvironment["PATH"] = folders.map(\.path).joined(separator: ":")

        for step in ["actions", "checks", "finish"] {
            let result = try await t.run(step)
            #expect(result.exitCode == 0, "\(step): \(result.stderr)")
            if step == "checks" {
                let found = ToolCacheChecks(report: ToolCacheBuilderGuest.Report(stdout: result.stdout))
                #expect(found.executables["c1"]?.total == commands.count)
                #expect(found.entries == ["Widget/1.0/arm64"])
            }
        }

        #expect(!t.exists(marks))
        #expect(t.read(outside) == "kept")
        let marker = t.volume.appendingPathComponent(".sand-tool-cache")
        #expect(t.target(marker) == nil)
        #expect(t.read(marker)?.hasPrefix("1\nuid=") == true)
        #expect(!t.exists(t.volume.appendingPathComponent(".sand-tool-cache.tmp")))
    }

    @Test func theCleanupRemovesWhatAnEarlierBuilderLeftOfTheVersionsThatInstallAgain() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball("22.23.5")
        try await t.nodeTarball("24.23.0")
        try await t.pythonTarball()
        try t.file(t.toolCache.appendingPathComponent("node/22.23.5/arm64/bin/node"), "done")
        try t.file(t.toolCache.appendingPathComponent("node/22.23.5/arm64.complete"))
        try t.file(t.toolCache.appendingPathComponent("node/24.23.0/arm64/bin/node"), "cut short")
        try t.file(t.toolCache.appendingPathComponent("Python/3.12.10/arm64/bin/python3"), "framework gone")
        try t.file(t.toolCache.appendingPathComponent("Python/3.12.10/arm64.complete"))
        t.extraEnvironment["SAND_TCB_LINES"] = "2 3"
        let result = try await t.run("cleanup")
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.exists(t.toolCache.appendingPathComponent("node/22.23.5/arm64.complete")))
        #expect(!t.exists(t.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(!t.exists(t.toolCache.appendingPathComponent("Python/3.12.10")))
        #expect(result.has("SAND_TCB cleaned node/24.23.0/arm64"))
        #expect(result.has("SAND_TCB cleaned Python/3.12.10/arm64"))
        let again = try await t.run("tool", line: 2)
        #expect(again.exitCode == 0, "\(again.stderr)")
    }

    // MARK: Detached steps

    /// sand's start, poll and read commands, run under /bin/sh with the builder's home in a folder and a ps that says
    /// whether the step got a process group of its own, or the real ps under /bin/bash as SSHClient runs them.
    private struct StepHome {
        let home: URL
        let stubs: URL
        var shell = "/bin/sh"

        init(ownGroup: Bool?) throws {
            home = try TemporaryFolders.make("step-home")
            stubs = home.appendingPathComponent("stubs")
            try FileManager.default.createDirectory(at: stubs, withIntermediateDirectories: true)
            if let ownGroup {
                try stub("ps", ownGroup ? #"echo " $4""# : "echo 1")
            } else {
                shell = "/bin/bash"
            }
        }

        func stub(_ name: String, _ body: String) throws {
            let url = stubs.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).writeUnsynced(to: url)
            chmod(url.path, 0o755)
        }

        var folder: URL {
            home.appendingPathComponent(".sand-tcb")
        }

        func run(_ script: String) async throws -> ChildRun {
            try await runChild(shell, ["-c", script], environment: ["HOME": home.path, "PATH": "\(stubs.path):/usr/bin:/bin"])
        }

        func read(_ name: String) -> String? {
            try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        }
    }

    @Test func aStepStartsDetachedRecordsItsPidAndIsPolledToDone() async throws {
        let home = try StepHome(ownGroup: true)
        let text = "printf 'SAND_TCB installed Node 24.23.0 3\\n'\necho 'a warning' >&2\nexit 0\n"
        let start = try await home.run(ToolCacheBuilderGuest.startScript(id: "tool-1", text: text))
        #expect(start.status == 0, "\(start.stderr)")
        let pid = start.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(Int32(pid) != nil)
        #expect(home.read("tool-1.pid") == pid + "\n")
        #expect(home.read("tool-1.sh") == text)
        #expect(home.read("run.sh") == ToolCacheBuilderGuest.runScript)
        try await waitUntil("the step's exit status") { home.read("tool-1.rc") != nil }
        let poll = try await home.run(ToolCacheBuilderGuest.pollScript(id: "tool-1"))
        #expect(poll.stdout == "done 0\n")
        #expect(try await home.run(ToolCacheBuilderGuest.outputScript(id: "tool-1")).stdout == "SAND_TCB installed Node 24.23.0 3\n")
        #expect(try await home.run(ToolCacheBuilderGuest.errorScript(id: "tool-1")).stdout == "a warning\n")
    }

    @Test func aStepWithoutAProcessGroupOfItsOwnRunsAndTheStartExits31() async throws {
        let home = try StepHome(ownGroup: false)
        let start = try await home.run(ToolCacheBuilderGuest.startScript(id: "python", text: "exit 9\n"))
        #expect(start.status == ToolCacheBuilderGuest.noGroupExit)
        #expect(home.read("python.pid") == start.stdout)
        try await waitUntil("the step's exit status") { home.read("python.rc") != nil }
        #expect(try await home.run(ToolCacheBuilderGuest.pollScript(id: "python")).stdout == "done 9\n")
    }

    // The exit status is the last file the step leaves: whoever reads it finds the output complete.
    @Test func runShWritesTheExitStatusLastAndAtOnce() async throws {
        let home = try StepHome(ownGroup: true)
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        try Data(ToolCacheBuilderGuest.runScript.utf8).writeUnsynced(to: home.folder.appendingPathComponent("run.sh"))
        try Data(#"[ -e "$HOME/.sand-tcb/finish.rc" ] && echo early; [ -e "$HOME/.sand-tcb/finish.rc.tmp" ] && echo early; echo out; echo err >&2; exit 3"#.utf8)
            .writeUnsynced(to: home.folder.appendingPathComponent("finish.sh"))
        let run = try await home.run("/bin/sh \"$HOME/.sand-tcb/run.sh\" finish")
        #expect(run.status == 0)
        #expect(home.read("finish.out") == "out\n")
        #expect(home.read("finish.err") == "err\n")
        #expect(home.read("finish.rc") == "3\n")
        #expect(home.read("finish.rc.tmp") == nil)
    }

    @Test func aStepWhoseProcessIsGoneWithoutAnExitStatusIsLost() async throws {
        let home = try StepHome(ownGroup: true)
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        let ended = try await home.run("echo $$")
        try Data(ended.stdout.utf8).writeUnsynced(to: home.folder.appendingPathComponent("tool-2.pid"))
        #expect(try await home.run(ToolCacheBuilderGuest.pollScript(id: "tool-2")).stdout == "lost\n")
    }

    // The step leaves rc and exits after the poll found no rc and before kill -0, which this cat stands in for.
    @Test func aStepThatEndsBetweenThePollsTwoTestsIsDone() async throws {
        let home = try StepHome(ownGroup: true)
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        let ended = try await home.run("echo $$")
        try Data(ended.stdout.utf8).writeUnsynced(to: home.folder.appendingPathComponent("tool-2.pid"))
        try home.stub("cat", #"case "$1" in *.pid) echo 0 > "${1%.pid}.rc" ;; esac; exec /bin/cat "$@""#)
        #expect(try await home.run(ToolCacheBuilderGuest.pollScript(id: "tool-2")).stdout == "done 0\n")
    }

    // A start sent again after SSH failed finds the step the first one started, running or ended, and starts no other.
    @Test func aStartSentAgainFindsTheStepItAlreadyStarted() async throws {
        let home = try StepHome(ownGroup: true)
        let marker = home.home.appendingPathComponent("runs")
        let text = "echo run >> '\(marker.path)'\nwhile [ ! -e '\(home.home.path)/go' ]; do sleep 0.05; done\n"
        let first = try await home.run(ToolCacheBuilderGuest.startScript(id: "tool-3", text: text))
        #expect(first.status == 0, "\(first.stderr)")
        try await waitUntil("the step to run") { FileManager.default.fileExists(atPath: marker.path) }
        let again = try await home.run(ToolCacheBuilderGuest.startScript(id: "tool-3", text: text))
        #expect(again.status == 0, "\(again.stderr)")
        #expect(again.stdout == first.stdout)
        try Data().writeUnsynced(to: home.home.appendingPathComponent("go"))
        try await waitUntil("the step's exit status") { home.read("tool-3.rc") != nil }
        let ended = try await home.run(ToolCacheBuilderGuest.startScript(id: "tool-3", text: text))
        #expect(ended.status == 0)
        #expect(ended.stdout == first.stdout)
        #expect(home.read("tool-3.rc") == "0\n")
        #expect(try String(contentsOf: marker, encoding: .utf8) == "run\n")
    }

    // set -m under the bash SSHClient runs commands with, and the real ps, give the step a group of its own.
    @Test func underBashWithTheRealPsAStepGetsAProcessGroupOfItsOwn() async throws {
        let home = try StepHome(ownGroup: nil)
        let start = try await home.run(ToolCacheBuilderGuest.startScript(id: "tool-4", text: "exit 0\n"))
        #expect(start.status == 0, "\(start.stderr)")
        #expect(home.read("tool-4.pid") == start.stdout)
        try await waitUntil("the step's exit status") { home.read("tool-4.rc") != nil }
    }

    @Test func whatAStepLeftRunningInItsGroupIsStoppedAfterIt() async throws {
        let home = try StepHome(ownGroup: true)
        let left = home.home.appendingPathComponent("left.pid")
        let text = "sleep 600 &\necho $! > '\(left.path)'\nexit 0\n"
        let start = try await home.run(ToolCacheBuilderGuest.startScript(id: "script", text: text))
        #expect(start.status == 0, "\(start.stderr)")
        let pid = try #require(Int32(start.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await waitUntil("the step's exit status") { home.read("script.rc") != nil }
        let leftover = try #require(Int32((try String(contentsOf: left, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(leftover, 0) == 0)
        let stop = try await home.run(ToolCacheBuilderGuest.stopGroupScript(pid: pid))
        #expect(stop.status == 0)
        try await waitUntil("what the step left to end") { kill(leftover, 0) != 0 }
    }

    // MARK: tools

    @Test func nodeIsInstalledBySetupShOntoTheVolumeAndChecked() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball()
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.exists(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete")))
        #expect(result.stdout.contains("SAND_TCB installed Node 24.23.0 "))
        let leftover = try FileManager.default.contentsOfDirectory(atPath: t.root.appendingPathComponent("private/tmp").path).filter { $0.hasPrefix("sand-tcb.") }
        #expect(leftover.isEmpty)
    }

    @Test func aFailingSetupShStopsWith8NamingTheTool() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball(setup: "#!/bin/bash\necho starting\necho 'curl: (6) could not resolve host'\nexit 1")
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 8)
        #expect(result.stderr.contains("Node 24.23.0: setup.sh failed: curl: (6) could not resolve host"))
    }

    @Test func aFailingPythonSetupSaysThatTheBuilderNeedsPyPI() async throws {
        let t = try BuilderTree()
        try await t.tarball("python-3.12.10-darwin-arm64.tar.gz", ["setup.sh": "#!/bin/bash\necho 'ERROR: Could not find a version that satisfies the requirement pip'\nexit 1"])
        t.plan.append("setup\tPython\t3.12.10\tpython-3.12.10-darwin-arm64.tar.gz\tPython")
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 8)
        #expect(result.stderr.contains("so the builder needs HTTPS to pypi.org and files.pythonhosted.org"))
    }

    @Test func aNodeThatPrintsAnotherVersionStopsWith8() async throws {
        let t = try BuilderTree()
        try await t.nodeTarball(setup: """
            #!/bin/bash
            d="$RUNNER_TOOL_CACHE/node/24.23.0/arm64"; mkdir -p "$d/bin"
            printf '#!/bin/bash\\necho v1.0.0\\n' > "$d/bin/node"; chmod +x "$d/bin/node"
            touch "$RUNNER_TOOL_CACHE/node/24.23.0/arm64.complete"
            """)
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 8)
        #expect(result.stderr.contains("node --version printed v1.0.0"))
    }

    // MARK: Ruby

    @Test func aBuildThatLoadsGmpOpenSSL4AndLibyamlIsKeptWhenAllThreeExist() async throws {
        let t = try BuilderTree()
        try await t.rubyTarball()
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.exists(t.toolCache.appendingPathComponent("Ruby/3.4.7/arm64.complete")))
        #expect(t.target(t.runnerToolCache.appendingPathComponent("Ruby/3.4.7")) == nil)
        #expect(result.has("SAND_TCB needs Ruby 3.4.7 gmp libyaml openssl@4"))
        #expect(!result.stdout.contains("skipped"))
    }

    @Test(arguments: [("gmp", [BuilderTree.libyaml] + BuilderTree.openSSL4), ("libyaml", [BuilderTree.gmp] + BuilderTree.openSSL4), ("openssl@4", [BuilderTree.gmp, BuilderTree.libyaml, BuilderTree.openSSL4[0]])])
    func aBuildIsSkippedNamingTheFormulaThatIsMissing(missing: String, homebrew: [String]) async throws {
        let t = try BuilderTree(homebrew: homebrew)
        try await t.rubyTarball()
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!t.exists(t.toolCache.appendingPathComponent("Ruby")))
        #expect(result.has("SAND_TCB skipped Ruby 3.4.7 needs Homebrew \(missing), which this builder does not have"))
        #expect(!t.recordedCalls.contains { $0.contains("mkdir") })
    }

    @Test func everyMissingFormulaIsNamed() async throws {
        let t = try BuilderTree(homebrew: [BuilderTree.libyaml])
        try await t.rubyTarball()
        let result = try await t.run("tool", line: 1)
        #expect(result.has("SAND_TCB skipped Ruby 3.4.7 needs Homebrew gmp and openssl@4, which this builder does not have"))
    }

    @Test func aBuildThatLoadsOpenSSL3AndReadlineIsNotGatedOnGmp() async throws {
        let t = try BuilderTree(homebrew: [BuilderTree.libyaml, BuilderTree.readline] + BuilderTree.openSSL3)
        try await t.rubyTarball("3.2.11", loads: BuilderTree.olderBuild)
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.exists(t.toolCache.appendingPathComponent("Ruby/3.2.11/arm64.complete")))
        #expect(result.has("SAND_TCB needs Ruby 3.2.11 libyaml openssl@3 readline"))
    }

    @Test func withoutUsersRunnerTheFolderIsMadeWithSudoAndGivenToTheUser() async throws {
        let t = try BuilderTree(runnerHome: false)
        let users = t.root.appendingPathComponent("Users")
        try FileManager.default.createDirectory(at: users, withIntermediateDirectories: true)
        chmod(users.path, 0o555)
        defer { chmod(users.path, 0o755) }
        try await t.rubyTarball()
        let result = try await t.run("tool", line: 1, sudo: .asRoot)
        #expect(result.exitCode == 0, "\(result.stderr)")
        let folder = t.runnerToolCache.appendingPathComponent("Ruby").path
        #expect(t.recordedCalls.contains("sudo -n mkdir -p \(folder)"))
        #expect(t.recordedCalls.contains("sudo -n chown \(NSUserName()) \(folder)"))
        #expect(t.exists(t.toolCache.appendingPathComponent("Ruby/3.4.7/arm64.complete")))
    }

    @Test func aUsersRunnerTheBuilderCannotWriteGetsTheFolderWithSudo() async throws {
        let t = try BuilderTree()
        let runner = t.root.appendingPathComponent("Users/runner")
        chmod(runner.path, 0o555)
        defer { chmod(runner.path, 0o755) }
        try await t.rubyTarball()
        let result = try await t.run("tool", line: 1, sudo: .asRoot)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(t.recordedCalls.contains("sudo -n mkdir -p \(t.runnerToolCache.path)/Ruby"))
        #expect(t.exists(t.toolCache.appendingPathComponent("Ruby/3.4.7/arm64.complete")))
    }

    @Test func withoutUsersRunnerOrSudoRubyIsSkippedAndTheNextToolInstalls() async throws {
        let t = try BuilderTree(runnerHome: false)
        let users = t.root.appendingPathComponent("Users")
        try FileManager.default.createDirectory(at: users, withIntermediateDirectories: true)
        chmod(users.path, 0o555)
        defer { chmod(users.path, 0o755) }
        try await t.rubyTarball()
        try await t.nodeTarball()
        let ruby = try await t.run("tool", line: 1, sudo: .refused)
        #expect(ruby.exitCode == 0, "\(ruby.stderr)")
        #expect(!t.exists(t.toolCache.appendingPathComponent("Ruby")))
        #expect(ruby.has("SAND_TCB skipped Ruby 3.4.7 cannot make /Users/runner/hostedtoolcache/Ruby, even with sudo -n, and GitHub's Ruby builds run only from there"))
        let node = try await t.run("tool", line: 2, sudo: .refused)
        #expect(node.exitCode == 0, "\(node.stderr)")
        #expect(t.exists(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete")))
    }

    @Test(arguments: ["openssl", "psych", "zlib"])
    func aRubyWhoseExtensionCannotLoadIsRemovedAndSkippedWithTheFirstLineOfTheError(_ library: String) async throws {
        let t = try BuilderTree()
        try await t.rubyTarball(ruby: """
            #!/bin/bash
            case " $* " in
              *" -r\(library) "*) echo "<internal:require>:136:in 'require': cannot load such file -- \(library) (LoadError)" >&2; echo "\tfrom -e:1" >&2; exit 1 ;;
            esac
            printf 3.4.7
            """)
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!t.exists(t.toolCache.appendingPathComponent("Ruby")))
        #expect(t.target(t.runnerToolCache.appendingPathComponent("Ruby/3.4.7")) == nil)
        #expect(result.has("SAND_TCB skipped Ruby 3.4.7 does not load its extensions from /Users/runner/hostedtoolcache: <internal:require>:136:in 'require': cannot load such file -- \(library) (LoadError)"))
        #expect(!result.stdout.contains("from -e:1"))
    }

    @Test func aGemThatDoesNotRunThroughItsFirstLineSkipsTheVersion() async throws {
        let t = try BuilderTree()
        try await t.rubyTarball(gem: "#!/bin/bash\necho 'bad interpreter: no such file' >&2\nexit 126")
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!t.exists(t.toolCache.appendingPathComponent("Ruby")))
        #expect(result.has("SAND_TCB skipped Ruby 3.4.7 gem --version does not run: bad interpreter: no such file"))
    }

    @Test func aRubyThatDoesNotRunIsSkipped() async throws {
        let t = try BuilderTree()
        try await t.rubyTarball(ruby: "#!/bin/bash\necho 'dyld: missing symbol' >&2\nexit 1")
        let result = try await t.run("tool", line: 1)
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB skipped Ruby 3.4.7 does not load its extensions from /Users/runner/hostedtoolcache: dyld: missing symbol"))
    }

    // MARK: Python

    @Test func theBuildersOwnFrameworkGoesAsideAndEveryBuiltVersionIsCopiedAndChecked() async throws {
        let t = try BuilderTree()
        try t.file(t.frameworks.appendingPathComponent("Python.framework/Versions/3.12/bin/python3"), "the base image's python")
        try await t.pythonTarball("3.12.10")
        try await t.pythonTarball("3.13.5")
        await #expect(try t.run("tool", line: 1).exitCode == 0)
        await #expect(try t.run("tool", line: 2).exitCode == 0)
        #expect(t.read(t.frameworks.appendingPathComponent("Python.framework.sand-aside/Versions/3.12/bin/python3")) == "the base image's python")

        let result = try await t.run("python")

        #expect(result.exitCode == 0, "\(result.stderr)")
        let volumeFramework = t.volume.appendingPathComponent("Library/Frameworks/Python.framework")
        #expect(t.exists(volumeFramework.appendingPathComponent("Versions/3.12/bin/python3")))
        #expect(t.exists(volumeFramework.appendingPathComponent("Versions/3.13/bin/python3")))
        #expect(t.target(volumeFramework.appendingPathComponent("Versions/Current")) == "3.13")
        #expect(t.recordedCalls.contains("sudo -n chown -R \(getuid()):\(getgid()) \(t.volume.path)/Library"))
        #expect(t.target(t.frameworks.appendingPathComponent("Python.framework")) == volumeFramework.path)
        #expect(result.has("SAND_TCB python 3.12.10 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.15"))
        #expect(result.has("SAND_TCB python 3.13.5 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.15"))
    }

    @Test func aPythonThatDoesNotRunFromTheVolumeStopsWith9() async throws {
        let t = try BuilderTree()
        try await t.pythonTarball(python3: "#!/bin/bash\necho 'ModuleNotFoundError: No module named _ssl' >&2\nexit 1")
        await #expect(try t.run("tool", line: 1).exitCode == 0)
        let result = try await t.run("python")
        #expect(result.exitCode == 9)
        #expect(result.stderr.contains("Python 3.12.10 does not run from the volume: ModuleNotFoundError: No module named _ssl"))
    }

    // MARK: Action archives

    /// GitHub's release with three repositories, one of them removed, and one added action.
    private func releaseAndAddition(_ t: BuilderTree) async throws {
        try await t.tarball("action-versions.tar.gz", ["actions_checkout/aaa.tar.gz": "a", "actions_cache/bbb.tar.gz": "b", "github_codeql-action/ccc.tar.gz": "c"])
        try await t.tarball("actions/ruby_setup-ruby-ddd.tar.gz", ["setup-ruby/action.yml": "name: x"])
        t.actions = ["release\taction-versions.tar.gz", "remove\tgithub_codeql-action", "add\truby_setup-ruby\tddd\tactions/ruby_setup-ruby-ddd.tar.gz"]
        t.archives = [
            "actions_checkout/aaa.tar.gz": GitHubToolData.sha(Data("a".utf8)), "actions_cache/bbb.tar.gz": GitHubToolData.sha(Data("b".utf8)),
            "ruby_setup-ruby/ddd.tar.gz": try t.sha(t.share.appendingPathComponent("actions/ruby_setup-ruby-ddd.tar.gz")),
        ]
    }

    @Test func theReleaseIsUnpackedRemovalsIgnoreCaseAndAdditionsAreCopied() async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        let result = try await t.run("actions")
        #expect(result.exitCode == 0, "\(result.stderr)")
        let archives = t.volume.appendingPathComponent("actionarchivecache")
        #expect(t.exists(archives.appendingPathComponent("actions_checkout/aaa.tar.gz")))
        #expect(!t.exists(archives.appendingPathComponent("github_codeql-action")))
        #expect(t.exists(archives.appendingPathComponent("ruby_setup-ruby/ddd.tar.gz")))
        #expect(result.has("SAND_TCB actions repositories=3 archives=3"))
    }

    // A step or the script ran before with write access to the whole volume; what it left in the folder goes.
    @Test func whatAStepLeftInTheArchiveFolderIsRemovedFirst() async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        try t.file(t.volume.appendingPathComponent("actionarchivecache/actions_checkout/0123.tar.gz"), "planted")
        let result = try await t.run("actions")
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!t.exists(t.volume.appendingPathComponent("actionarchivecache/actions_checkout/0123.tar.gz")))
    }

    @Test func anArchiveTheListHoldsAndTheFolderDoesNotStopsWith10() async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        t.archives["actions_cache/eee.tar.gz"] = GitHubToolData.sha(Data("e".utf8))
        let result = try await t.run("actions")
        #expect(result.exitCode == 10)
        #expect(result.stderr == "the volume's action archives do not match what sand fetched: actions_cache/eee.tar.gz is missing\n")
    }

    @Test func aFileSandDidNotFetchStopsWith10() async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        try await t.tarball("action-versions.tar.gz", ["actions_checkout/aaa.tar.gz": "a", "actions_cache/bbb.tar.gz": "b", "actions_checkout/extra.tar.gz": "x"])
        let result = try await t.run("actions")
        #expect(result.exitCode == 10)
        #expect(result.stderr == "the volume's action archives do not match what sand fetched: actions_checkout/extra.tar.gz is not one sand fetched\n")
    }

    // The script runs after prepare checked the copy, so the lists are checked again against sand's own sums.
    @Test(arguments: [ToolCacheBuilderGuest.actionsList, ToolCacheBuilderGuest.archivesList])
    func aListTheScriptChangedInTheCopyStopsWith10(list: String) async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        let result = try await t.run("actions") { t in
            try t.file(t.copy.appendingPathComponent("actions/actions_checkout-0123.tar.gz"), "planted")
            let line = list == ToolCacheBuilderGuest.actionsList
                ? "add\tactions_checkout\t0123\tactions/actions_checkout-0123.tar.gz\n"
                : "\(GitHubToolData.sha(Data("planted".utf8)))  actions_checkout/0123.tar.gz\n"
            let url = t.copy.appendingPathComponent(list)
            try t.file(url, (t.read(url) ?? "") + line)
        }
        #expect(result.exitCode == 10)
        #expect(result.stderr == "the builder's copy of \(list) is not the one sand wrote, so the archive step does not use it\n")
        #expect(!t.exists(t.volume.appendingPathComponent("actionarchivecache/actions_checkout/0123.tar.gz")))
    }

    @Test func anArchiveWithAnotherHashStopsWith10() async throws {
        let t = try BuilderTree()
        try await releaseAndAddition(t)
        t.archives["actions_cache/bbb.tar.gz"] = GitHubToolData.sha(Data("not b".utf8))
        let result = try await t.run("actions")
        #expect(result.exitCode == 10)
        #expect(result.stderr == "the volume's action archives do not match what sand fetched: actions_cache/bbb.tar.gz has another SHA-256 than the one sand fetched\n")
    }

    @Test func aLinkInTheReleaseStopsWith10EvenWhereItLeadsToTheRightBytes() async throws {
        let t = try BuilderTree()
        let source = try TemporaryFolders.make("release")
        try t.file(source.appendingPathComponent("actions_checkout/aaa.tar.gz"), "a")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("actions_cache"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("actions_cache/bbb.tar.gz").path, withDestinationPath: "../actions_checkout/aaa.tar.gz")
        _ = try await runChild("/usr/bin/tar", ["-czf", t.share.appendingPathComponent("action-versions.tar.gz").path, "-C", source.path, "actions_checkout", "actions_cache"])
        t.actions = ["release\taction-versions.tar.gz"]
        t.archives = ["actions_checkout/aaa.tar.gz": GitHubToolData.sha(Data("a".utf8)), "actions_cache/bbb.tar.gz": GitHubToolData.sha(Data("a".utf8))]
        let result = try await t.run("actions")
        #expect(result.exitCode == 10)
        #expect(result.stderr == "the volume's action archives do not match what sand fetched: actions_cache/bbb.tar.gz is not a regular file\n")
    }

    // MARK: finish

    @Test func finishWritesTheMarkerLastWithTheUIDAndUnmounts() async throws {
        let t = try BuilderTree()
        try t.file(t.toolCache.appendingPathComponent("node/24.23.0/arm64.complete"))
        let result = try await t.run("finish")
        #expect(result.exitCode == 0, "\(result.stderr)")
        let marker = try #require(t.read(t.volume.appendingPathComponent(".sand-tool-cache")))
        #expect(marker.hasPrefix("1\nuid=\(getuid())\nname=legacy\nbuilt="))
        #expect(!t.exists(t.volume.appendingPathComponent(".sand-tool-cache.tmp")))
        #expect(t.recordedCalls.contains("diskutil unmount SandToolCache-legacy"))
        #expect(result.has("SAND_TCB unmounted"))
        #expect(result.has("SAND_TCB foreign 0"))
        #expect(result.has("SAND_TCB used 2500000"))
        let calls = t.recordedCalls
        let measured = try #require(calls.firstIndex(of: "df -Pk \(t.volume.path)"))
        let unmounted = try #require(calls.firstIndex(of: "diskutil unmount SandToolCache-legacy"))
        #expect(measured < unmounted)
    }

    @Test func aVolumeThatStaysMountedStopsWith12() async throws {
        let t = try BuilderTree()
        let result = try await t.run("finish", diskutil: #"[ "$1" = unmount ] && touch '\#(t.mountedFlag.path)'; exit 1"#)
        #expect(result.exitCode == 12)
    }

    @Test func eachExitCodeBecomesWords() {
        #expect(ToolCacheBuilderGuest.reason(exitCode: 8, stderr: "x\nNode 24.23.0: setup.sh failed: boom") == "an install failed (Node 24.23.0: setup.sh failed: boom)")
        #expect(ToolCacheBuilderGuest.reason(exitCode: 12, stderr: "") == "the volume would not unmount, so the image may not be complete")
        #expect(ToolCacheBuilderGuest.reason(exitCode: 255, stderr: "") == "SSH to the builder failed")
    }
}
