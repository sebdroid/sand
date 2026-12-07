import Foundation
import Testing
@testable import sand

/// A Linux guest's file system inside one temporary folder, and the Linux guest step run against it under a POSIX
/// shell. Each attached disk is a regular file under dev/ that holds its volume's UUID, and its contents wait under
/// disks/<uuid> until the mount stand-in copies them to the mount point. sudo, mount, blkid, ln and the login shell are
/// stand-ins that record their arguments.
private final class LinuxGuest {
    enum Sudo {
        case works
        /// Runs the command, and lets mkdir make a folder in a parent only root could write to.
        case asRoot
    }

    enum Mount {
        case works
        /// Fails for the cache whose UUID is given, as a corrupted volume does.
        case failsFor(String)
    }

    struct Result {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        func has(_ line: String) -> Bool {
            stdout.split(separator: "\n").contains { $0 == line }
        }

        func lines(starting prefix: String) -> [String] {
            stdout.split(separator: "\n").map(String.init).filter { $0.hasPrefix(prefix) }
        }
    }

    let root: URL
    var home: URL { root.appendingPathComponent("home/admin") }
    var opt: URL { root.appendingPathComponent("opt") }
    var toolCache: URL { opt.appendingPathComponent("hostedtoolcache") }
    var archives: URL { opt.appendingPathComponent("actionarchivecache") }
    var bin: URL { home.appendingPathComponent(".sand/tool-cache-bin") }
    private var stubs: URL { root.appendingPathComponent("stubs") }
    private var calls: URL { root.appendingPathComponent("calls.log") }

    init() throws {
        root = try TemporaryFolders.make("linux-guest")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stubs, withIntermediateDirectories: true)
    }

    func volume(_ name: String) -> URL {
        root.appendingPathComponent("mnt/sand-tool-cache/\(name)")
    }

    func contents(_ uuid: String) -> URL {
        root.appendingPathComponent("disks/\(uuid)")
    }

    func file(_ url: URL, _ contents: String = "", executable: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).writeUnsynced(to: url)
        if executable {
            chmod(url.path, 0o755)
        }
    }

    func link(_ url: URL, to target: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    /// The disk at /dev/<device> with a volume of that UUID, named by udev under /dev/disk/by-uuid unless told not to.
    func attach(_ device: String, uuid: String, named: Bool = true) throws {
        try file(root.appendingPathComponent("dev/\(device)"), uuid)
        if named {
            try link(root.appendingPathComponent("dev/disk/by-uuid/\(uuid)"), to: "../../\(device)")
        }
    }

    /// What a built Linux image holds: GitHub's builds under hostedtoolcache, archives and the marker.
    func fill(
        _ uuid: String, marker: String? = "1\nname=github\n", node: [String] = ["24.23.0"], go: [String] = [], python: [String] = [],
        ruby: [String] = [], archives: [String] = []
    ) throws {
        let volume = contents(uuid)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        if let marker {
            try file(volume.appendingPathComponent(".sand-tool-cache"), marker)
        }
        for (tool, versions) in [("node", node), ("go", go), ("Python", python)] {
            for version in versions {
                try file(volume.appendingPathComponent("hostedtoolcache/\(tool)/\(version)/arm64/bin/\(tool.lowercased())"), "\(tool) \(version)", executable: true)
                try file(volume.appendingPathComponent("hostedtoolcache/\(tool)/\(version)/arm64.complete"))
            }
        }
        for version in ruby {
            let build = volume.appendingPathComponent("hostedtoolcache/Ruby/\(version)/arm64")
            try file(build.appendingPathComponent("bin/ruby"), "\u{7f}ELF\0libruby.so.3.3\0libc.so.6\0")
            try file(build.appendingPathComponent("lib/libruby.so.3.3"), "\0libz.so.1\0libc.so.6\0")
            try file(build.appendingPathComponent("lib/ruby/3.3.0/aarch64-linux/psych.so"), "\0libyaml-0.so.2\0")
            try file(volume.appendingPathComponent("hostedtoolcache/Ruby/\(version)/arm64.complete"))
        }
        for sha in archives {
            try file(volume.appendingPathComponent("actionarchivecache/actions_checkout/\(sha).tar.gz"), "archive \(sha)")
        }
    }

    func target(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// The path with every link followed, as the guest's cd -P gives it.
    func real(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else {
            return url.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func read(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    var recordedCalls: [String] {
        (read(calls) ?? "").split(separator: "\n").map(String.init)
    }

    var profile: String? {
        read(home.appendingPathComponent(".bash_profile"))
    }

    private func stub(_ name: String, _ body: String) throws -> String {
        let url = stubs.appendingPathComponent(name)
        try file(url, "#!/bin/bash\nprintf '\(name) %s\\n' \"$*\" >> '\(calls.path)'\n" + body + "\n", executable: true)
        return url.path
    }

    private func mountBody(_ mount: Mount) -> String {
        let failing = if case .failsFor(let uuid) = mount { uuid } else { "" }
        let by = root.appendingPathComponent("dev/disk/by-uuid").path
        return #"""
            [ "$1" = -t ] && [ "$2" = ext4 ] && [ "$3" = -o ] && [ "$4" = nosuid,nodev ] || exit 64
            source=$5 target=$6
            case $source in
              UUID=*) uuid=${source#UUID=}; [ -e '\#(by)/'"$uuid" ] || { echo "mount: $target: can't find UUID=$uuid."; exit 1; } ;;
              *) uuid=$(cat "$source") ;;
            esac
            if [ "$uuid" = '\#(failing)' ]; then echo "mount: $target: wrong fs type, bad option, bad superblock on /dev/vdc."; exit 32; fi
            cp -R '\#(root.appendingPathComponent("disks").path)/'"$uuid"/. "$target"
            """#
    }

    func run(
        _ caches: [ToolCacheGuest.Cache], shell: String, sudo: Sudo = .works, mount: Mount = .works, profile: String? = nil
    ) async throws -> Result {
        let sudoBody = switch sudo {
        case .works:
            #"[ "$1" = -n ] && shift; exec "$@""#
        case .asRoot:
            #"""
            [ "$1" = -n ] && shift
            if [ "$1" = mkdir ]; then
              p=$3; while [ ! -e "$p" ]; do p=$(dirname "$p"); done
              if [ -d "$p" ] && [ ! -w "$p" ]; then chmod u+w "$p"; "$@"; rc=$?; chmod u-w "$p"; exit $rc; fi
            fi
            exec "$@"
            """#
        }
        if let profile {
            try file(home.appendingPathComponent(".bash_profile"), profile)
        }
        let environment = [
            "HOME": home.path,
            "SAND_TC_ROOT": root.path,
            "SAND_TC_SUDO": try stub("sudo", sudoBody),
            "SAND_TC_MOUNT": try stub("mount", mountBody(mount)),
            "SAND_TC_BLKID": try stub("blkid", #"[ "$1 $2 $3 $4 $5" = "-p -s UUID -o value" ] || exit 64; [ -f "$6" ] || exit 2; cat "$6""#),
            "SAND_TC_LN": try stub("ln", #"exec /bin/ln "$@""#),
            "SAND_TC_WAIT": "0",
            "SAND_TC_LOGIN_SHELL": try stub("login-shell", #"""
                [ "$1" = -lc ] || exit 64
                for f in .bash_profile .bash_login .profile; do if [ -f "$HOME/$f" ]; then . "$HOME/$f"; break; fi; done
                eval "$2"
                """#),
        ]
        let script = root.appendingPathComponent("guest.sh")
        try file(script, ToolCacheGuest.command(caches, guest: .linux))
        let run = try await runChild("/usr/bin/env", ["-i"] + environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + [shell, script.path], in: root)
        return Result(exitCode: run.status, stdout: run.stdout, stderr: run.stderr)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct LinuxToolCacheGuestScriptTests {
    /// Ubuntu's /bin/sh is dash; this Mac's /bin/sh is a POSIX bash.
    static let shells = ["/bin/sh", "/bin/dash"].filter { FileManager.default.isExecutableFile(atPath: $0) }
    private static let github = "6f1c2a9e-4b7d-4e3a-9c5f-1d2e3f4a5b6c"
    private static let dotnet = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"

    private func cache(_ name: String, _ uuid: String, entries: [String]? = nil, env: [String: String] = [:], commands: [String: String] = [:]) -> ToolCacheGuest.Cache {
        ToolCacheGuest.Cache(name: name, entries: entries, env: env, commands: commands, uuid: uuid)
    }

    @Test func theScriptIsValidUnderEachShell() async throws {
        let file = try TemporaryFolders.make("script").appendingPathComponent("guest.sh")
        try Data(ToolCacheGuest.command([cache("github", Self.github)], guest: .linux).utf8).writeUnsynced(to: file)
        for shell in Self.shells {
            #expect(try await runChild(shell, ["-n", file.path]).status == 0, "\(shell)")
        }
    }

    @Test func theUUIDGoesIntoTheArgumentsOnlyInAUUIDsForm() {
        let caches = [cache("github", Self.github, entries: ["node/24.23.0/arm64"]), cache("odd", "../../sda", entries: [])]
        #expect(ToolCacheGuest.arguments(caches) == "set -- 'cache' 'github' 'entry' 'node/24.23.0/arm64' 'uuid' '\(Self.github)' 'cache' 'odd'")
    }

    @Test(arguments: shells)
    func theVolumeIsMountedByItsUUIDWithSudoAndWithoutSetuidOrDevices(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.github)
        try g.fill(Self.github)

        let result = try await g.run([cache("github", Self.github, entries: ["node/24.23.0/arm64"])], shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let mountPoint = g.volume("github").path
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(mountPoint)"))
        #expect(g.recordedCalls.contains("sudo -n \(g.root.path)/stubs/mount -t ext4 -o nosuid,nodev UUID=\(Self.github) \(mountPoint)"))
        #expect(!g.recordedCalls.contains { $0.hasPrefix("blkid ") })
        #expect(result.has("SAND_TC mount=github ok"))
        #expect(result.has("SAND_TC cache github mounted=uuid waited=0s tools=1 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0 env=0 commands=0"))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) == "\(mountPoint)/hostedtoolcache/node/24.23.0")
    }

    @Test(arguments: shells)
    func aDiskUdevHasNotNamedIsFoundByAskingEachVirtioDiskForItsUUID(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vda", uuid: "11111111-2222-4333-8444-555555555555", named: false)
        try g.attach("vdb", uuid: Self.github, named: false)
        try g.fill(Self.github)

        let result = try await g.run([cache("github", Self.github, entries: ["node/24.23.0/arm64"])], shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let dev = g.root.appendingPathComponent("dev").path
        #expect(g.recordedCalls.filter { $0.hasPrefix("blkid ") } == ["blkid -p -s UUID -o value \(dev)/vda", "blkid -p -s UUID -o value \(dev)/vdb"])
        #expect(g.recordedCalls.contains("sudo -n \(g.root.path)/stubs/mount -t ext4 -o nosuid,nodev \(dev)/vdb \(g.volume("github").path)"))
        #expect(result.has("SAND_TC mount=github ok"))
        #expect(result.lines(starting: "SAND_TC cache github mounted=").first?.hasPrefix("SAND_TC cache github mounted=blkid ") == true)
        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0")))
    }

    @Test(arguments: shells)
    func aVolumeThatDoesNotMountIsReportedWithMountsLastLineAndTheOtherCacheIsStillLinked(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.github)
        try g.attach("vdc", uuid: Self.dotnet)
        try g.fill(Self.github)
        try g.fill(Self.dotnet, marker: "1\nname=dotnet\n", node: ["22.23.5"])

        let result = try await g.run(
            [cache("github", Self.github, entries: ["node/24.23.0/arm64"]), cache("dotnet", Self.dotnet, entries: ["node/22.23.5/arm64"], env: ["DOTNET_ROOT": "${volume}/dotnet"])],
            shell: shell, mount: .failsFor(Self.dotnet)
        )

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC mount=github ok"))
        #expect(result.has("SAND_TC mount=dotnet failed: mount: \(g.volume("dotnet").path): wrong fs type, bad option, bad superblock on /dev/vdc."))
        #expect(result.has("SAND_TC cache dotnet unavailable not-mounted the disk with the UUID \(Self.dotnet) did not mount at /mnt/sand-tool-cache/dotnet"))
        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("node/22.23.5")))
        // No line for a cache the guest could not use.
        #expect(g.profile?.contains("DOTNET_ROOT") == false)
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0"))

        let report = ToolCacheGuest.Report(stdout: result.stdout)
        #expect(report.mounts == ["github": "ok", "dotnet": "mount: \(g.volume("dotnet").path): wrong fs type, bad option, bad superblock on /dev/vdc."])
        #expect(ToolCacheGuest.unavailableReason(try #require(report.unavailable.first), guest: .linux) == "the volume at /mnt/sand-tool-cache/dotnet is not mounted in the guest")
    }

    @Test(arguments: shells)
    func aDiskThatNeverAppearsIsReportedAfterTheWait(shell: String) async throws {
        let g = try LinuxGuest()

        let result = try await g.run([cache("github", Self.github, entries: ["node/24.23.0/arm64"])], shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC mount=github failed: mount: \(g.volume("github").path): can't find UUID=\(Self.github)."))
        #expect(result.has("SAND_TC cache github unavailable not-mounted no disk with the UUID \(Self.github) appeared within 0s"))
        #expect(result.has("SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0"))
        #expect(g.profile == nil)
    }

    @Test(arguments: shells)
    func aMountedVolumeWithoutTheMarkerIsUnavailableAndGivesNoLines(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.github)
        try g.fill(Self.github, marker: nil)

        let result = try await g.run([cache("github", Self.github, entries: ["node/24.23.0/arm64"], env: ["GOFLAGS": "-mod=mod"])], shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC mount=github ok"))
        #expect(result.has("SAND_TC cache github unavailable no-marker \(g.volume("github").path) has no .sand-tool-cache file"))
        #expect(!g.exists(g.toolCache))
        #expect(g.profile == nil)
    }

    /// Two caches with a clash, an entry no lock lists, and a version the guest image has of its own.
    private func clashing(_ g: LinuxGuest) throws -> [ToolCacheGuest.Cache] {
        try g.attach("vdb", uuid: Self.github)
        try g.attach("vdc", uuid: Self.dotnet)
        try g.fill(Self.github, node: ["24.23.0", "20.19.6"], go: ["1.27.4", "1.26.9"])
        try g.fill(Self.dotnet, marker: "1\nname=dotnet\n", node: ["24.23.0", "22.23.5"])
        return [
            cache("github", Self.github, entries: ["node/24.23.0/arm64", "go/1.27.4/arm64", "go/1.26.9/arm64"]),
            cache("dotnet", Self.dotnet, entries: ["node/22.23.5/arm64", "node/24.23.0/arm64"]),
        ]
    }

    @Test(arguments: shells)
    func onlyListedEntriesAreLinkedInTheirOrderWithTheGuestsOwnWinningAndTheFirstCacheNext(shell: String) async throws {
        let g = try LinuxGuest()
        let caches = try clashing(g)
        try g.file(g.toolCache.appendingPathComponent("go/1.26.9/arm64/bin/go"), "the image's own go", executable: true)

        let result = try await g.run(caches, shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let tc = g.toolCache.path
        let github = g.volume("github").path
        let dotnet = g.volume("dotnet").path
        #expect(g.recordedCalls.filter { $0.hasPrefix("ln ") } == [
            "ln -s \(github)/hostedtoolcache/node/24.23.0 \(tc)/node/24.23.0",
            "ln -s \(github)/hostedtoolcache/go/1.27.4 \(tc)/go/1.27.4",
            "ln -s \(dotnet)/hostedtoolcache/node/22.23.5 \(tc)/node/22.23.5",
        ])
        #expect(!g.exists(g.toolCache.appendingPathComponent("node/20.19.6")))
        #expect(g.target(g.toolCache.appendingPathComponent("go/1.26.9")) == nil)
        #expect(result.has("SAND_TC cache github mounted=uuid waited=0s tools=2 python=0 frameworks=0 actions=0 kept=1 shadowed=0 failed=0 env=0 commands=0"))
        #expect(result.has("SAND_TC cache dotnet mounted=uuid waited=0s tools=1 python=0 frameworks=0 actions=0 kept=0 shadowed=1 failed=0 env=0 commands=0"))
        // A folder the guest image already has is used as it is, without sudo.
        #expect(!g.recordedCalls.contains { $0.hasPrefix("sudo -n mkdir -p \(tc)") })
    }

    @Test(arguments: shells)
    func withoutAnOptHostedtoolcacheTheFoldersAreMadeWithSudoGivenToTheUserAndExported(shell: String) async throws {
        let g = try LinuxGuest()
        let caches = try clashing(g)
        try FileManager.default.createDirectory(at: g.opt, withIntermediateDirectories: true)
        chmod(g.opt.path, 0o555)
        defer { chmod(g.opt.path, 0o755) }

        let result = try await g.run(caches, shell: shell, sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let user = try await runChild("/usr/bin/id", ["-un"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)"))
        #expect(g.recordedCalls.contains("sudo -n chown \(user) \(g.toolCache.path)"))
        #expect(g.recordedCalls.contains("sudo -n chown \(user) \(g.archives.path)"))
        #expect(g.recordedCalls.filter { $0.hasPrefix("ln ") }.count == 4)
        #expect(g.target(g.toolCache.appendingPathComponent("go/1.26.9")) == g.volume("github").path + "/hostedtoolcache/go/1.26.9")
        #expect(result.has("SAND_TC folder tools \(g.toolCache.path)"))
        #expect(result.has("SAND_TC folder actions \(g.archives.path)"))
        #expect(g.profile == """

            # sand: tool cache disk
            export RUNNER_TOOL_CACHE='\(g.toolCache.path)'
            export AGENT_TOOLSDIRECTORY='\(g.toolCache.path)'
            export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='\(g.archives.path)'

            """)
    }

    @Test(arguments: shells)
    func pythonAndRubyGoUnderOptHostedtoolcacheEvenWhenTheLoginNamesAnotherFolder(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.github)
        try g.fill(Self.github, python: ["3.13.5"], ruby: ["3.3.6"])
        try g.file(g.root.appendingPathComponent("lib/aarch64-linux-gnu/libc.so.6"))
        try g.file(g.root.appendingPathComponent("usr/lib/aarch64-linux-gnu/libz.so.1"))
        try g.file(g.root.appendingPathComponent("usr/lib/aarch64-linux-gnu/libyaml-0.so.2"))
        let own = g.home.appendingPathComponent("tools")
        let entries = ["node/24.23.0/arm64", "Python/3.13.5/arm64", "Ruby/3.3.6/arm64"]

        let result = try await g.run(
            [cache("github", Self.github, entries: entries)], shell: shell,
            profile: "export RUNNER_TOOL_CACHE='\(own.path)'\nexport ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='\(own.path)-archives'\n"
        )

        #expect(result.exitCode == 0, "\(result.stderr)")
        let volume = g.volume("github").path
        #expect(g.target(own.appendingPathComponent("node/24.23.0")) == "\(volume)/hostedtoolcache/node/24.23.0")
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.13.5")) == "\(volume)/hostedtoolcache/Python/3.13.5")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.3.6")) == "\(volume)/hostedtoolcache/Ruby/3.3.6")
        #expect(!g.exists(own.appendingPathComponent("Python")) && !g.exists(own.appendingPathComponent("Ruby")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("node")))
        #expect(!g.exists(g.root.appendingPathComponent("Library")))
        #expect(result.lines(starting: "SAND_TC note").isEmpty)
        #expect(result.has("SAND_TC cache github mounted=uuid waited=0s tools=2 python=1 frameworks=0 actions=0 kept=0 shadowed=0 failed=0 env=0 commands=0"))
        #expect(result.has("SAND_TC folder tools \(own.path)"))
    }

    @Test(arguments: shells)
    func aLibraryTheGuestLacksGetsOneNoteAndTheRubyIsLinkedAnyway(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.github)
        try g.fill(Self.github, node: [], ruby: ["3.3.6"])
        try g.file(g.root.appendingPathComponent("lib/aarch64-linux-gnu/libc.so.6"))

        let result = try await g.run([cache("github", Self.github, entries: ["Ruby/3.3.6/arm64"])], shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.lines(starting: "SAND_TC note") == ["SAND_TC note tool cache github: ruby 3.3.6 needs libyaml-0.so.2 and libz.so.1, which this guest does not have"])
        #expect(g.exists(g.toolCache.appendingPathComponent("Ruby/3.3.6")))
    }

    // A cache's steps or script may leave a FIFO or a link to a device where a Ruby build keeps its files. The names of
    // its libraries are read from regular files only, so the guest step neither waits on one nor reads without end.
    @Test(arguments: shells)
    func aRubyFileThatIsAFIFOOrALinkIsNotRead(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.github)
        try g.fill(Self.github, node: [], ruby: ["3.3.6"])
        let build = g.contents(Self.github).appendingPathComponent("hostedtoolcache/Ruby/3.3.6/arm64")
        try FileManager.default.removeItem(at: build.appendingPathComponent("bin/ruby"))
        #expect(mkfifo(build.appendingPathComponent("bin/ruby").path, 0o644) == 0)
        try g.link(build.appendingPathComponent("lib/libzero.so.1"), to: "/dev/zero")

        let result = try await g.run([cache("github", Self.github, entries: ["Ruby/3.3.6/arm64"])], shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.lines(starting: "SAND_TC note") == ["SAND_TC note tool cache github: ruby 3.3.6 needs libc.so.6, libyaml-0.so.2 and libz.so.1, which this guest does not have"])
        #expect(g.exists(g.toolCache.appendingPathComponent("Ruby/3.3.6")))
    }

    @Test(arguments: shells)
    func envAndCommandsAreExportedByTheSameRulesAsOnMacOS(shell: String) async throws {
        let g = try LinuxGuest()
        try g.attach("vdb", uuid: Self.dotnet)
        try g.fill(Self.dotnet, marker: "1\nname=dotnet\n", node: [])
        let volume = g.contents(Self.dotnet)
        try g.file(volume.appendingPathComponent("dotnet/dotnet"), "#!/bin/sh\n", executable: true)
        try g.file(g.root.appendingPathComponent("usr/bin/tool"), "#!/bin/sh\n", executable: true)
        try g.link(volume.appendingPathComponent("outside"), to: g.root.appendingPathComponent("usr/bin/tool").path)
        let caches = [cache(
            "dotnet", Self.dotnet, entries: [],
            env: ["DOTNET_ROOT": "${volume}/dotnet", "DOTNET_CHECK_LATEST": "false"],
            commands: ["dotnet": "${volume}/dotnet/dotnet", "tool": "${volume}/outside"]
        )]

        let result = try await g.run(caches, shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let mounted = g.volume("dotnet").path
        #expect(result.lines(starting: "SAND_TC note") == ["SAND_TC note tool cache dotnet: command tool leads outside the volume; it was not added"])
        #expect(g.target(g.bin.appendingPathComponent("dotnet")) == g.real(g.volume("dotnet").appendingPathComponent("dotnet/dotnet")))
        #expect(!g.exists(g.bin.appendingPathComponent("tool")))
        #expect(g.profile?.hasSuffix("""

            # sand: tool cache env
            export DOTNET_CHECK_LATEST='false'
            export DOTNET_ROOT='\(mounted)/dotnet'
            export PATH="${PATH:+$PATH:}"'\(g.bin.path)'

            """) == true)
        #expect(result.has("SAND_TC cache dotnet mounted=uuid waited=0s tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0 env=2 commands=1"))
    }

    // Every path the Linux step touches starts at SAND_TC_ROOT or HOME, and every command with an outside effect is a
    // variable a test replaces.
    @Test func theScriptCannotReachOutsideTheFolderItIsGiven() {
        let script = ToolCacheGuest.script(.linux)
        let allowed: Set<String> = ["/dev/null", "/bin/bash"]
        for line in script.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            let prose = line.hasPrefix("PATH=") || line.hasPrefix("RUBY_SONAMES=") || line.contains("note \"")
            if !prose {
                let outside = ToolCacheGuestScriptTests.literalPaths(in: line).filter { !allowed.contains($0) }
                #expect(outside.isEmpty, "a path that does not start at a variable: \(line)")
            }
            let code = String(line).replacing(#/"[^"]*"|'[^']*'/#, with: "")
            // A word right after = is a value compared, not a command.
            let tokens = code.split(whereSeparator: { " \t;|&()!".contains($0) }).map(String.init)
            let words = Set(tokens.indices.filter { $0 == 0 || tokens[$0 - 1] != "=" }.map { tokens[$0] })
            #expect(words.isDisjoint(with: ["sudo", "mount", "blkid", "ln", "diskutil", "sw_vers"]), "a command outside the variables: \(line)")
        }
        #expect(!script.contains("/Volumes") && !script.contains("/Users/runner") && !script.contains("perl"))
    }
}
