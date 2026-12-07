import Foundation
import Testing
@testable import sand

/// A guest's file system inside one temporary folder, and the guest script run against it. The script gets nothing
/// from this process's environment: `env -i` passes only HOME and the SAND_TC_ variables, and each points inside the
/// folder. sudo, diskutil and the login shell are stubs in the folder that record their arguments.
private final class GuestTree {
    enum Sudo {
        case works
        /// Runs the command, and lets mkdir make a folder in a parent only root could write to.
        case asRoot
        case refused
    }

    enum Diskutil {
        case fails
        case failsSaying(String)
        case mounts
    }

    enum LoginShell {
        case readsTheLoginFile
        case readsNothing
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

    static let checkoutSHA = "3d3c42e5aac5ba805825da76410c181273ba90b1"
    static let otherSHA = "0000000000000000000000000000000000000001"
    /// An image sand did not build: every entry on it is linked.
    static let handMade = [ToolCacheGuest.Cache(name: "tools", entries: nil)]

    let root: URL
    var volume: URL { volume("tools") }
    var home: URL { root.appendingPathComponent("Users/admin") }
    var runner: URL { root.appendingPathComponent("Users/runner") }
    var toolCache: URL { runner.appendingPathComponent("hostedtoolcache") }
    var archives: URL { runner.appendingPathComponent("actionarchivecache") }
    var frameworks: URL { root.appendingPathComponent("Library/Frameworks") }
    var bin: URL { home.appendingPathComponent(".sand/tool-cache-bin") }
    private var stubs: URL { root.appendingPathComponent("stubs") }
    private var calls: URL { root.appendingPathComponent("calls.log") }
    var lastEnvironment: [String: String] = [:]

    /// A guest laid out like the Cirrus Labs images: the user's home, and /Users/runner as a link to it.
    init(runnerLink: Bool = true) throws {
        root = try TemporaryFolders.make("guest")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        if runnerLink {
            try FileManager.default.createSymbolicLink(at: runner, withDestinationURL: home)
        }
        try FileManager.default.createDirectory(at: stubs, withIntermediateDirectories: true)
    }

    func volume(_ name: String) -> URL {
        root.appendingPathComponent("Volumes/SandToolCache-\(name)")
    }

    /// Where a volume waits until the diskutil stub mounts it.
    func staged(_ name: String = "tools") -> URL {
        root.appendingPathComponent("staged/SandToolCache-\(name)")
    }

    // MARK: Building the tree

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

    /// What GitHub's current Ruby builds load from Homebrew.
    static let rubyLibraries = ["gmp": "/opt/homebrew/opt/gmp/lib/libgmp.10.dylib", "libyaml": "/opt/homebrew/opt/libyaml/lib/libyaml-0.2.dylib", "openssl@4": "/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib"]

    func homebrew(_ formulas: [String]) throws {
        for formula in formulas {
            try file(root.appendingPathComponent(String(Self.rubyLibraries[formula]!.dropFirst())))
        }
    }

    /// The probe's image: node and Python from GitHub's builds, Python's framework, one action archive and the marker.
    func makeVolume(
        at volume: URL? = nil, marker: String? = "1\n", node: [String] = ["24.23.0"], python: [String] = ["3.14.10"],
        ruby: [String] = [], archives: [String] = [GuestTree.checkoutSHA]
    ) throws {
        let volume = volume ?? self.volume
        if let marker {
            try file(volume.appendingPathComponent(".sand-tool-cache"), marker)
        }
        for version in node {
            try file(volume.appendingPathComponent("hostedtoolcache/node/\(version)/arm64/bin/node"), "node \(version)")
            try file(volume.appendingPathComponent("hostedtoolcache/node/\(version)/arm64.complete"))
        }
        for version in python {
            let minor = version.split(separator: ".").prefix(2).joined(separator: ".")
            let entry = volume.appendingPathComponent("hostedtoolcache/Python/\(version)")
            // The links point into the guest's /Library/Frameworks, as the pkg's setup.sh makes them.
            try link(entry.appendingPathComponent("arm64/bin"), to: "/Library/Frameworks/Python.framework/Versions/\(minor)/bin")
            try link(entry.appendingPathComponent("arm64/python"), to: "./bin/python\(minor)")
            try file(entry.appendingPathComponent("arm64.complete"))
            let framework = volume.appendingPathComponent("Library/Frameworks/Python.framework")
            try file(framework.appendingPathComponent("Versions/\(minor)/bin/python\(minor)"), "python \(version) from \(volume.lastPathComponent)")
            try? FileManager.default.removeItem(at: framework.appendingPathComponent("Versions/Current"))
            try link(framework.appendingPathComponent("Versions/Current"), to: minor)
        }
        for version in ruby {
            let build = volume.appendingPathComponent("hostedtoolcache/Ruby/\(version)/arm64")
            let libraries = Self.rubyLibraries
            try file(build.appendingPathComponent("bin/ruby"), "\0\(libraries["gmp"]!)\0")
            try file(build.appendingPathComponent("lib/ruby/3.4.0/arm64-darwin24/psych.bundle"), "\0\(libraries["libyaml"]!)\0")
            try file(build.appendingPathComponent("lib/ruby/3.4.0/arm64-darwin24/openssl.bundle"), "\0\(libraries["openssl@4"]!)\0")
            try file(volume.appendingPathComponent("hostedtoolcache/Ruby/\(version)/arm64.complete"))
        }
        for sha in archives {
            try file(volume.appendingPathComponent("actionarchivecache/actions_checkout/\(sha).tar.gz"), "archive \(sha) from \(volume.lastPathComponent)")
        }
    }

    // MARK: Looking at the result

    func target(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func read(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    /// The path with every link followed, as the guest's cd -P gives it.
    func real(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else {
            return url.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    var recordedCalls: [String] {
        (read(calls) ?? "").split(separator: "\n").map(String.init)
    }

    var profile: String? {
        read(home.appendingPathComponent(".bash_profile"))
    }

    // MARK: Running the script

    private func stub(_ name: String, _ body: String) throws -> String {
        let url = stubs.appendingPathComponent(name)
        try file(url, "#!/bin/bash\n" + body + "\n")
        chmod(url.path, 0o755)
        return url.path
    }

    private static func sudoBody(_ sudo: Sudo) -> String {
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

    private func diskutilBody(_ diskutil: Diskutil) -> String {
        switch diskutil {
        case .fails:
            return "exit 1"
        case .failsSaying(let words):
            return "printf '%s\\n' '\(words)' >&2; exit 1"
        case .mounts:
            let staged = root.appendingPathComponent("staged").path
            let volumes = root.appendingPathComponent("Volumes").path
            return "[ -d '\(staged)/'\"$2\" ] || exit 1; mkdir -p '\(volumes)' && mv '\(staged)/'\"$2\" '\(volumes)/'\"$2\""
        }
    }

    /// With macOS, sw_vers says that version, or fails when it is empty; without it, the script calls the real one.
    @discardableResult
    func run(_ caches: [ToolCacheGuest.Cache] = GuestTree.handMade, sudo: Sudo = .works, diskutil: Diskutil = .fails, login: LoginShell = .readsTheLoginFile, macOS: String? = nil) async throws -> Result {
        let sudoStub = try stub("sudo", """
            printf 'sudo %s\\n' "$*" >> '\(calls.path)'
            \(Self.sudoBody(sudo))
            """)
        let diskutilStub = try stub("diskutil", """
            printf 'diskutil %s\\n' "$*" >> '\(calls.path)'
            \(diskutilBody(diskutil))
            """)
        let loginStub = try stub("login-shell", """
            printf 'login %s\\n' "$1" >> '\(calls.path)'
            [ "$1" = -lc ] || exit 64
            \(login == .readsTheLoginFile ? #"for f in .bash_profile .bash_login .profile; do if [ -f "$HOME/$f" ]; then . "$HOME/$f"; break; fi; done"# : "")
            eval "$2"
            """)
        let script = root.appendingPathComponent("guest.sh")
        try file(script, ToolCacheGuest.command(caches))
        var environment = [
            "HOME": home.path,
            "SAND_TC_ROOT": root.path,
            "SAND_TC_SUDO": sudoStub,
            "SAND_TC_DISKUTIL": diskutilStub,
            "SAND_TC_WAIT": "0",
            "SAND_TC_LOGIN_SHELL": loginStub,
        ]
        if let macOS {
            environment["SAND_TC_SW_VERS"] = try stub("sw_vers", macOS.isEmpty ? "exit 1" : "[ \"$1\" = -productVersion ] || exit 64; echo \(macOS)")
        }
        lastEnvironment = environment
        return try await Self.bash(script, environment: environment, in: root)
    }

    static func bash(_ script: URL, environment: [String: String], in folder: URL) async throws -> Result {
        let run = try await runChild("/usr/bin/env", ["-i"] + environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + ["/bin/bash", script.path], in: folder)
        return Result(exitCode: run.status, stdout: run.stdout, stderr: run.stderr)
    }

    /// What PATH a login shell has once it reads the login file, starting from the PATH given.
    func pathAfterLogin(startingWith path: String) async throws -> String {
        let script = root.appendingPathComponent("login-path.sh")
        try file(script, ". \"$HOME/.bash_profile\"\nprintf '%s' \"$PATH\"\n")
        return try await Self.bash(script, environment: ["HOME": home.path, "PATH": path], in: root).stdout
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheGuestScriptTests {
    private let checkout = "actions_checkout/\(GuestTree.checkoutSHA).tar.gz"
    private let allZero = "SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0"

    /// A cache sand built: only the entries and frameworks its lock file records are given.
    private func built(_ name: String, entries: [String], frameworks: [String] = [], env: [String: String] = [:], commands: [String: String] = [:]) -> ToolCacheGuest.Cache {
        ToolCacheGuest.Cache(name: name, entries: entries, frameworks: frameworks, env: env, commands: commands)
    }

    @Test func theScriptIsValidBash() async throws {
        for script in [ToolCacheGuest.command(GuestTree.handMade), ToolCacheGuest.growScript] {
            let file = try TemporaryFolders.make("script").appendingPathComponent("guest.sh")
            try Data(script.utf8).writeUnsynced(to: file)
            #expect(try await runChild("/bin/bash", ["-n", file.path]).status == 0)
        }
    }

    @Test func theArgumentsNameEachCacheInOrderAndLeaveOutWhatCannotBeQuoted() {
        let caches = [
            built("github", entries: ["node/24.23.0/arm64", "node/../arm64", "Python/3.14.10/arm64"], frameworks: ["Python.framework/3.14"]),
            ToolCacheGuest.Cache(name: "hand", entries: nil, env: ["JAVA_HOME": "${volume}/jdk", "BAD": "a b", "QUOTE": "it's", "EMPTY": ""], commands: ["java": "${volume}/jdk/bin/java"]),
        ]
        #expect(ToolCacheGuest.arguments(caches) == "set -- 'cache' 'github' 'entry' 'node/24.23.0/arm64' 'entry' 'Python/3.14.10/arm64' 'framework' 'Python.framework/3.14' 'cache' 'hand' 'all' 'env' 'EMPTY' '' 'env' 'JAVA_HOME' '${volume}/jdk' 'command' 'java' '${volume}/jdk/bin/java'")
        #expect(ToolCacheGuest.command(caches).hasPrefix(ToolCacheGuest.arguments(caches) + "\nset -u\n"))
    }

    @Test func aGuestWithNoCacheGetsEverythingLinkedAndTheExportsAppended() async throws {
        let g = try GuestTree()
        try g.makeVolume()

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) == g.volume.appendingPathComponent("hostedtoolcache/node/24.23.0").path)
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node")))
        // What tool-cache's find() checks, through the link.
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node/24.23.0/arm64").resolvingSymlinksInPath()))
        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0/arm64.complete")))
        #expect(g.target(g.archives.appendingPathComponent("actions_checkout")) == g.volume.appendingPathComponent("actionarchivecache/actions_checkout").path)
        #expect(g.exists(g.archives.appendingPathComponent(checkout)))
        #expect(result.has("SAND_TC mount=tools ok"))
        #expect(result.has("SAND_TC cache tools mounted=by-itself waited=0s tools=1 python=1 frameworks=1 actions=1 kept=0 shadowed=0 failed=0 env=0 commands=0"))
        #expect(result.has("SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=0 shadowed=0 failed=0"))
        #expect(result.has("SAND_TC folder tools \(g.toolCache.path)"))
        #expect(result.has("SAND_TC folder actions \(g.archives.path)"))
        #expect(result.has("SAND_TC appended \(g.home.path)/.bash_profile"))
        #expect(g.profile == """

            # sand: tool cache disk
            export RUNNER_TOOL_CACHE='\(g.toolCache.path)'
            export AGENT_TOOLSDIRECTORY='\(g.toolCache.path)'
            export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='\(g.archives.path)'

            """)
    }

    @Test func pythonsFrameworkIsLinkedWithSudoAndItsEntryGoesWhereSetupPythonLooks() async throws {
        let g = try GuestTree()
        try g.makeVolume()

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        let framework = g.volume.appendingPathComponent("Library/Frameworks/Python.framework").path
        #expect(g.target(g.frameworks.appendingPathComponent("Python.framework")) == framework)
        #expect(g.recordedCalls.contains("sudo -n ln -s \(framework) \(g.frameworks.path)/Python.framework"))
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) == g.volume.appendingPathComponent("hostedtoolcache/Python/3.14.10").path)
        #expect(g.read(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14/bin/python3.14")) == "python 3.14.10 from SandToolCache-tools")
    }

    @Test func aDiskBuiltByAnotherUIDGivesANote() async throws {
        let g = try GuestTree()
        try g.makeVolume(marker: "1\nuid=999\nbuilt=2026-12-05T10:00:00Z\n")
        let result = try await g.run()
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.stdout.contains("SAND_TC note tool cache tools was built by uid 999 and this job runs as uid \(getuid())"))
    }

    @Test func aMarkerWithoutAUIDOrWithTheJobsOwnGivesNoNote() async throws {
        for marker in ["1\n", "1\nuid=\(getuid())\n"] {
            let g = try GuestTree()
            try g.makeVolume(marker: marker)
            let result = try await g.run()
            #expect(result.exitCode == 0, "\(result.stderr)")
            #expect(!result.stdout.contains("was built by uid"))
        }
    }

    @Test func theImagesOwnEntryWins() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.toolCache.appendingPathComponent("node/24.23.0/arm64/bin/node"), "the image's node")
        try g.file(g.archives.appendingPathComponent(checkout), "the image's archive")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(g.read(g.toolCache.appendingPathComponent("node/24.23.0/arm64/bin/node")) == "the image's node")
        #expect(g.read(g.archives.appendingPathComponent(checkout)) == "the image's archive")
        #expect(result.has("SAND_TC linked tools=0 python=1 frameworks=1 actions=0 kept=2 shadowed=0 failed=0"))
    }

    @Test func aSecondPatchVersionSitsNextToTheImagesFirst() async throws {
        let g = try GuestTree()
        try g.makeVolume(node: ["24.23.0"])
        try g.file(g.toolCache.appendingPathComponent("node/24.22.0/arm64/bin/node"), "the image's node")
        try g.file(g.archives.appendingPathComponent("actions_checkout/0000000000000000000000000000000000000000.tar.gz"), "older")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node/24.22.0")))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
        #expect(g.isRealDirectory(g.archives.appendingPathComponent("actions_checkout")))
        #expect(g.target(g.archives.appendingPathComponent(checkout)) == g.volume.appendingPathComponent("actionarchivecache/\(checkout)").path)
    }

    @Test func theImagesOwnPythonFrameworkVersionWinsAndTheDisksEntriesForItAreLeftOut() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14/bin/python3.14"), "the image's python 3.14.7")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python/3.14.10")) && g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) == nil)
        #expect(!g.recordedCalls.contains { $0.contains(" ln -s ") })
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=1 kept=2 shadowed=0 failed=0"))
    }

    @Test func aFrameworkVersionTheImageLacksIsLinkedIntoItsOwnFramework() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.frameworks.appendingPathComponent("Python.framework/Versions/3.13/bin/python3.13"), "the image's python 3.13")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.frameworks.appendingPathComponent("Python.framework")))
        #expect(g.target(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14")) == g.volume.appendingPathComponent("Library/Frameworks/Python.framework/Versions/3.14").path)
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) != nil)
        #expect(result.has("SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=0 shadowed=0 failed=0"))
    }

    @Test func withoutPasswordlessSudoPythonIsLeftOutAndSaidSo() async throws {
        let g = try GuestTree()
        try g.makeVolume()

        let result = try await g.run(sudo: .refused)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.frameworks.appendingPathComponent("Python.framework")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python")))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
        #expect(result.has("SAND_TC note tool cache: python skipped: sudo -n does not work for this user, and linking a framework into /Library/Frameworks needs it"))
        #expect(g.recordedCalls.filter { $0.hasPrefix("sudo ") } == ["sudo -n /usr/bin/id -u"])
    }

    @Test func withoutUsersRunnerTheHomeFolderIsUsedAndPythonIsLeftOut() async throws {
        let g = try GuestTree(runnerLink: false)
        try g.makeVolume()

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.home.appendingPathComponent("hostedtoolcache/node/24.23.0")) != nil)
        #expect(result.has("SAND_TC note tool cache: python skipped: /Users/runner does not exist, and setup-python on macOS looks only in /Users/runner/hostedtoolcache"))
        #expect(!g.exists(g.frameworks))
    }

    @Test func foldersTheImagesLoginShellNamesAreUsedAndNothingIsAppended() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        let tools = g.root.appendingPathComponent("opt/toolcache")
        let actions = g.root.appendingPathComponent("opt/archives")
        let profile = "export RUNNER_TOOL_CACHE=\(tools.path)\nexport ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE=\(actions.path)\n"
        try g.file(g.home.appendingPathComponent(".bash_profile"), profile)

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(tools.appendingPathComponent("node/24.23.0")) != nil)
        #expect(g.target(actions.appendingPathComponent("actions_checkout")) != nil)
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) != nil)
        #expect(g.profile == profile)
        #expect(!result.stdout.contains("SAND_TC appended"))
    }

    @Test func theLoginFileIsAppendedOnceAndNotTwice() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        let caches = [ToolCacheGuest.Cache(name: "tools", entries: nil, env: ["ANDROID_HOME": "${volume}/android-sdk"])]

        try await g.run(caches)
        let second = try await g.run(caches)

        #expect(second.exitCode == 0, "\(second.stderr)")
        #expect(g.profile?.components(separatedBy: "# sand: tool cache disk").count == 2)
        #expect(g.profile?.components(separatedBy: "# sand: tool cache env").count == 2)
        #expect(second.has("SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=4 shadowed=0 failed=0"))
        #expect(!second.stdout.contains("SAND_TC appended"))
    }

    @Test func theLoginFileIsAppendedOnceEvenWhenTheLoginShellReadsNothing() async throws {
        let g = try GuestTree()
        try g.makeVolume()

        try await g.run(login: .readsNothing)
        try await g.run(login: .readsNothing)

        #expect(g.profile?.components(separatedBy: "# sand: tool cache disk").count == 2)
    }

    @Test func theExportsGoToTheLoginFileBashReadsAndNoNewOneShadowsIt() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.home.appendingPathComponent(".profile"), "export LANG=en_US.UTF-8\n")

        let result = try await g.run()

        #expect(result.has("SAND_TC appended \(g.home.path)/.profile"))
        #expect(!g.exists(g.home.appendingPathComponent(".bash_profile")))
        #expect(g.read(g.home.appendingPathComponent(".profile"))?.contains("export RUNNER_TOOL_CACHE='\(g.toolCache.path)'") == true)
    }

    // MARK: A cache the guest cannot use

    @Test func aVolumeWithoutTheMarkerIsUnavailableAndChangesNothing() async throws {
        let g = try GuestTree()
        try g.makeVolume(marker: nil)

        let result = try await g.run([ToolCacheGuest.Cache(name: "tools", entries: nil, env: ["ANDROID_HOME": "${volume}/android-sdk"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC mount=tools ok"))
        #expect(result.has("SAND_TC cache tools unavailable no-marker \(g.volume.path) has no .sand-tool-cache file"))
        #expect(result.has(allZero))
        #expect(g.recordedCalls.isEmpty, "a mounted volume needs no diskutil")
        #expect(!g.exists(g.toolCache) && !g.exists(g.archives) && !g.exists(g.frameworks))
        #expect(!g.exists(g.home.appendingPathComponent(".bash_profile")))
    }

    @Test func aVolumeThatIsNotMountedIsMountedWithDiskutilThenWithSudoAndOtherwiseReportedAsNotMounted() async throws {
        let g = try GuestTree()

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC mount=tools failed: SandToolCache-tools did not appear within 0s"))
        #expect(result.has("SAND_TC cache tools unavailable not-mounted SandToolCache-tools did not appear within 0s, and diskutil mount did not mount it"))
        #expect(result.has(allZero))
        let diskutil = g.lastEnvironment["SAND_TC_DISKUTIL"] ?? ""
        #expect(g.recordedCalls == ["diskutil mount SandToolCache-tools", "sudo -n \(diskutil) mount SandToolCache-tools", "diskutil mount SandToolCache-tools"])
        #expect(!g.exists(g.toolCache) && !g.exists(g.home.appendingPathComponent(".bash_profile")))
    }

    @Test func theMountReportCarriesDiskutilsLastLine() async throws {
        let g = try GuestTree()

        let result = try await g.run(diskutil: .failsSaying("Volume on disk4s1 failed to mount"))

        #expect(result.has("SAND_TC mount=tools failed: Volume on disk4s1 failed to mount"))
        #expect(ToolCacheGuest.Report(stdout: result.stdout).mounts == ["tools": "Volume on disk4s1 failed to mount"])
    }

    @Test func aVolumeThatDiskutilMountsIsUsed() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.staged())

        let result = try await g.run(diskutil: .mounts)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.lines(starting: "SAND_TC cache tools mounted=diskutil waited=0s ").count == 1)
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
    }

    @Test func aDiskForANewerLayoutIsNotRead() async throws {
        let g = try GuestTree()
        try g.makeVolume(marker: "2\n")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC cache tools unavailable newer-layout the disk's layout version is 2, and this sand reads version 1"))
        #expect(!g.exists(g.toolCache))
    }

    @Test func aMarkerNamingAnotherCacheIsUnavailableAndTheOtherCacheIsStillLinked() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("a"), marker: "1\nname=b\n", node: ["24.23.0"], python: [], archives: [])
        try g.makeVolume(at: g.volume("b"), marker: "1\nname=b\n", node: ["22.1.0"], python: [], archives: [])

        let result = try await g.run([ToolCacheGuest.Cache(name: "a", entries: nil), ToolCacheGuest.Cache(name: "b", entries: nil)])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC cache a unavailable other-cache b"))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) == nil)
        #expect(g.target(g.toolCache.appendingPathComponent("node/22.1.0")) == g.volume("b").appendingPathComponent("hostedtoolcache/node/22.1.0").path)
    }

    @Test func oneVolumeThatNeverArrivesIsReportedAfterOneSharedWaitAndTheOthersAreLinked() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("a"), python: [])

        let result = try await g.run([ToolCacheGuest.Cache(name: "gone", entries: nil, env: ["ANDROID_HOME": "${volume}/sdk"], commands: ["sdk": "${volume}/sdk/tool"]), ToolCacheGuest.Cache(name: "a", entries: nil, env: ["JAVA_HOME": "${volume}/jdk"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC cache gone unavailable not-mounted SandToolCache-gone did not appear within 0s, and diskutil mount did not mount it"))
        #expect(result.lines(starting: "SAND_TC cache a mounted=by-itself waited=0s ").count == 1)
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
        // No line is written for a cache the guest cannot use.
        #expect(g.profile?.contains("ANDROID_HOME") == false)
        #expect(g.profile?.contains("export PATH=") == false)
        #expect(g.profile?.contains("export JAVA_HOME='\(g.volume("a").path)/jdk'") == true)
    }

    // MARK: Several caches, the first listed winning

    @Test func theSameToolVersionInTwoCachesIsLinkedFromTheFirstAndShadowedInTheSecond() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("a"), python: [], archives: [])
        try g.makeVolume(at: g.volume("b"), python: [], archives: [])
        let entries = ["node/24.23.0/arm64"]

        let result = try await g.run([built("a", entries: entries), built("b", entries: entries)])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) == g.volume("a").appendingPathComponent("hostedtoolcache/node/24.23.0").path)
        #expect(result.lines(starting: "SAND_TC cache a ").first?.contains(" tools=1 ") == true)
        #expect(result.lines(starting: "SAND_TC cache b ").first?.contains(" tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=1 ") == true)
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 shadowed=1 failed=0"))
    }

    @Test func pythonInTwoCachesGetsARealFrameworkWithEachVersionFromTheFirstCacheThatHasIt() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("a"), node: [], python: ["3.14.10"], archives: [])
        try g.makeVolume(at: g.volume("b"), node: [], python: ["3.13.5", "3.14.9"], archives: [])

        let result = try await g.run([
            built("a", entries: ["Python/3.14.10/arm64"], frameworks: ["Python.framework/3.14"]),
            built("b", entries: ["Python/3.13.5/arm64", "Python/3.14.9/arm64"], frameworks: ["Python.framework/3.13", "Python.framework/3.14"]),
        ])

        #expect(result.exitCode == 0, "\(result.stderr)")
        let framework = g.frameworks.appendingPathComponent("Python.framework")
        #expect(g.isRealDirectory(framework) && g.isRealDirectory(framework.appendingPathComponent("Versions")))
        #expect(g.target(framework.appendingPathComponent("Versions/3.14")) == g.volume("a").appendingPathComponent("Library/Frameworks/Python.framework/Versions/3.14").path)
        #expect(g.target(framework.appendingPathComponent("Versions/3.13")) == g.volume("b").appendingPathComponent("Library/Frameworks/Python.framework/Versions/3.13").path)
        #expect(g.target(framework.appendingPathComponent("Versions/Current")) == "3.14")
        #expect(g.target(framework.appendingPathComponent("Headers")) == "Versions/Current/Headers")
        #expect(g.target(framework.appendingPathComponent("Python")) == "Versions/Current/Python")
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) == g.volume("a").appendingPathComponent("hostedtoolcache/Python/3.14.10").path)
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.13.5")) == g.volume("b").appendingPathComponent("hostedtoolcache/Python/3.13.5").path)
        // One framework holds one patch of each minor version, so b's 3.14.9 would run a's 3.14.10.
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python/3.14.9")))
        #expect(result.lines(starting: "SAND_TC cache b ").first?.contains(" python=1 frameworks=1 actions=0 kept=0 shadowed=2 ") == true)
    }

    @Test func archivesInTwoCachesGetARealFolderWithALinkPerArchive() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("a"), node: [], python: [], archives: [GuestTree.checkoutSHA])
        try g.makeVolume(at: g.volume("b"), node: [], python: [], archives: [GuestTree.checkoutSHA, GuestTree.otherSHA])

        let result = try await g.run([built("a", entries: []), built("b", entries: [])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        let folder = g.archives.appendingPathComponent("actions_checkout")
        #expect(g.isRealDirectory(folder))
        #expect(g.read(folder.appendingPathComponent("\(GuestTree.checkoutSHA).tar.gz")) == "archive \(GuestTree.checkoutSHA) from SandToolCache-a")
        #expect(g.read(folder.appendingPathComponent("\(GuestTree.otherSHA).tar.gz")) == "archive \(GuestTree.otherSHA) from SandToolCache-b")
        #expect(result.lines(starting: "SAND_TC cache b ").first?.contains(" actions=1 kept=0 shadowed=1 ") == true)
    }

    // MARK: Only what the lock file records

    @Test func onlyTheEntriesInTheListAreLinked() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: ["24.23.0", "22.1.0"], python: [])

        let result = try await g.run([built("github", entries: ["node/24.23.0/arm64"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
        #expect(!g.exists(g.toolCache.appendingPathComponent("node/22.1.0")) && g.target(g.toolCache.appendingPathComponent("node/22.1.0")) == nil)
        #expect(g.target(g.archives.appendingPathComponent("actions_checkout")) != nil)
    }

    @Test func aVolumeFolderThatIsALinkHasNothingUnderItLinked() async throws {
        let g = try GuestTree()
        let outside = g.root.appendingPathComponent("outside")
        try g.makeVolume(at: outside, marker: nil, node: ["24.23.0"], python: [])
        try g.file(g.volume("steps").appendingPathComponent(".sand-tool-cache"), "1\n")
        try g.link(g.volume("steps").appendingPathComponent("hostedtoolcache"), to: outside.appendingPathComponent("hostedtoolcache").path)
        try g.link(g.volume("steps").appendingPathComponent("actionarchivecache"), to: outside.appendingPathComponent("actionarchivecache").path)

        let result = try await g.run([built("steps", entries: ["node/24.23.0/arm64"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.toolCache.appendingPathComponent("node/24.23.0")) && g.target(g.toolCache.appendingPathComponent("node/24.23.0")) == nil)
        #expect(g.target(g.archives.appendingPathComponent("actions_checkout")) == nil)
        #expect(result.has("SAND_TC note tool cache steps: hostedtoolcache is a link, which could lead out of the volume; nothing under it was linked"))
        #expect(result.has("SAND_TC note tool cache steps: actionarchivecache is a link, which could lead out of the volume; nothing under it was linked"))
    }

    @Test func aCacheWhoseLockRecordsNeitherAToolVersionNorItsFrameworkLinksNeither() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("dotnet"), node: ["22.1.0"], python: ["3.12.4"], archives: [])

        let result = try await g.run([built("dotnet", entries: [])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.toolCache.appendingPathComponent("node/22.1.0")))
        #expect(!g.exists(g.frameworks.appendingPathComponent("Python.framework")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python/3.12.4")))
        #expect(result.has("SAND_TC note tool cache dotnet: Python framework skipped; only frameworks sand's own Python step installed are linked"))
        #expect(!g.recordedCalls.contains { $0.contains(" ln -s ") })
    }

    @Test func aFrameworkVersionTheLockDoesNotRecordIsLeftOutBesideOneItDoes() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: [], python: ["3.13.5", "3.14.10"], archives: [])

        let result = try await g.run([built("github", entries: ["Python/3.14.10/arm64"], frameworks: ["Python.framework/3.14"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        let framework = g.frameworks.appendingPathComponent("Python.framework")
        #expect(g.isRealDirectory(framework))
        #expect(g.target(framework.appendingPathComponent("Versions/3.14")) != nil)
        #expect(!g.exists(framework.appendingPathComponent("Versions/3.13")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python/3.13.5")))
        #expect(result.has("SAND_TC note tool cache github: Python framework skipped; only frameworks sand's own Python step installed are linked"))
    }

    // MARK: env and commands

    @Test func envGoesUnderItsOwnSentinelWithVolumeResolvedAndALiteralKept() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("android"), node: [], python: [], archives: [])

        let result = try await g.run([ToolCacheGuest.Cache(name: "android", entries: [], env: ["ANDROID_HOME": "${volume}/android-sdk", "DOTNET_CHECK_LATEST": "false", "DOTNET_CLI_HOME": ""])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.profile?.hasSuffix("""

            # sand: tool cache env
            export ANDROID_HOME='\(g.volume("android").path)/android-sdk'
            export DOTNET_CHECK_LATEST='false'
            export DOTNET_CLI_HOME=''

            """) == true)
        #expect(result.lines(starting: "SAND_TC cache android ").first?.hasSuffix(" env=3 commands=0") == true)
    }

    @Test func theEnvBlockIsWrittenWhenTheImageAlreadyNamesItsToolFolders() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("android"), node: [], python: [], archives: [])
        let tools = g.root.appendingPathComponent("opt/toolcache")
        let actions = g.root.appendingPathComponent("opt/archives")
        try g.file(g.home.appendingPathComponent(".bash_profile"), "export RUNNER_TOOL_CACHE=\(tools.path)\nexport ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE=\(actions.path)\n")

        let result = try await g.run([ToolCacheGuest.Cache(name: "android", entries: [], env: ["ANDROID_HOME": "${volume}/android-sdk"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.profile?.contains("# sand: tool cache disk") == false)
        #expect(g.profile?.contains("# sand: tool cache env\nexport ANDROID_HOME='\(g.volume("android").path)/android-sdk'\n") == true)
        #expect(result.has("SAND_TC appended \(g.home.path)/.bash_profile"))
    }

    @Test func anEnvValueThatLeadsOutOfTheVolumeIsNotExportedAndOneNotMadeYetIs() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("c"), node: [], python: [], archives: [])
        try FileManager.default.createDirectory(at: g.root.appendingPathComponent("outside"), withIntermediateDirectories: true)
        try g.link(g.volume("c").appendingPathComponent("escape"), to: g.root.appendingPathComponent("outside").path)

        let result = try await g.run([ToolCacheGuest.Cache(name: "c", entries: [], env: ["ANDROID_HOME": "${volume}/escape/sdk", "DOTNET_INSTALL_DIR": "${volume}/dotnet/not-yet"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC note tool cache c: ANDROID_HOME leads outside the volume; it was not exported"))
        #expect(g.profile?.contains("ANDROID_HOME") == false)
        #expect(g.profile?.contains("export DOTNET_INSTALL_DIR='\(g.volume("c").path)/dotnet/not-yet'") == true)
    }

    @Test func theFirstCacheToSetAVariableWins() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("a"), node: [], python: [], archives: [])
        try g.makeVolume(at: g.volume("b"), node: [], python: [], archives: [])

        try await g.run([ToolCacheGuest.Cache(name: "a", entries: [], env: ["JAVA_HOME": "${volume}/jdk"]), ToolCacheGuest.Cache(name: "b", entries: [], env: ["JAVA_HOME": "${volume}/jdk"])])

        #expect(g.profile?.components(separatedBy: "export JAVA_HOME=").count == 2)
        #expect(g.profile?.contains("export JAVA_HOME='\(g.volume("a").path)/jdk'") == true)
    }

    @Test func aCommandIsLinkedToTheFileItResolvesToAndThePathLineComesAfterTheEnvLines() async throws {
        let g = try GuestTree()
        let volume = g.volume("dotnet")
        try g.makeVolume(at: volume, node: [], python: [], archives: [])
        try g.file(volume.appendingPathComponent("dotnet/dotnet"), "#!/bin/sh\n", executable: true)
        try g.link(volume.appendingPathComponent("bin/dotnet"), to: "../dotnet/dotnet")

        let result = try await g.run([ToolCacheGuest.Cache(name: "dotnet", entries: [], env: ["DOTNET_ROOT": "${volume}/dotnet"], commands: ["dotnet": "${volume}/bin/dotnet"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.bin.appendingPathComponent("dotnet")) == g.real(volume.appendingPathComponent("dotnet/dotnet")))
        #expect(g.profile?.hasSuffix("""

            # sand: tool cache env
            export DOTNET_ROOT='\(volume.path)/dotnet'
            export PATH="${PATH:+$PATH:}"'\(g.bin.path)'

            """) == true)
        #expect(result.lines(starting: "SAND_TC cache dotnet ").first?.hasSuffix(" env=1 commands=1") == true)
        // At the end of PATH, and an empty PATH gains no empty entry, which would mean the current folder.
        #expect(try await g.pathAfterLogin(startingWith: "/usr/bin:/bin") == "/usr/bin:/bin:\(g.bin.path)")
        #expect(try await g.pathAfterLogin(startingWith: "") == g.bin.path)
    }

    @Test func aMissingCommandOneLeadingOutOfTheVolumeAndOneThatIsNotExecutableAreNotAdded() async throws {
        let g = try GuestTree()
        let volume = g.volume("c")
        try g.makeVolume(at: volume, node: [], python: [], archives: [])
        try g.file(g.root.appendingPathComponent("outside/tool"), "#!/bin/sh\n", executable: true)
        try g.link(volume.appendingPathComponent("bin/escape"), to: g.root.appendingPathComponent("outside/tool").path)
        try g.file(volume.appendingPathComponent("bin/plain"), "not a program")

        let result = try await g.run([ToolCacheGuest.Cache(name: "c", entries: [], commands: ["gone": "${volume}/bin/gone", "escape": "${volume}/bin/escape", "plain": "${volume}/bin/plain"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC note tool cache c: command gone is missing in this clone; it was not added"))
        #expect(result.has("SAND_TC note tool cache c: command escape leads outside the volume; it was not added"))
        #expect(result.has("SAND_TC note tool cache c: command plain is not an executable file in this clone; it was not added"))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: g.bin.path)) ?? []).isEmpty)
        #expect(g.profile?.contains("export PATH=") == false)
    }

    @Test func aCommandLeadingToAFileWhoseNameHoldsANewlineIsNotAddedAndAddsNoOtherCommand() async throws {
        let g = try GuestTree()
        let volume = g.volume("c")
        try g.makeVolume(at: volume, node: [], python: [], archives: [])
        try g.file(volume.appendingPathComponent("bin/tool\nzzz x git t"), "#!/bin/sh\n", executable: true)
        try g.link(volume.appendingPathComponent("bin/t"), to: "tool\nzzz x git t")

        let result = try await g.run([ToolCacheGuest.Cache(name: "c", entries: [], commands: ["t": "${volume}/bin/t"])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC note tool cache c: command t leads to a file whose name holds a control character; it was not added"))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: g.bin.path)) ?? []).isEmpty)
        #expect(g.profile?.contains("export PATH=") == false)
    }

    @Test func aCommandAnEarlierCacheGaveIsNotAddedAgain() async throws {
        let g = try GuestTree()
        for name in ["a", "b"] {
            try g.makeVolume(at: g.volume(name), node: [], python: [], archives: [])
            try g.file(g.volume(name).appendingPathComponent("node/bin/node"), "#!/bin/sh\n", executable: true)
        }

        let result = try await g.run([ToolCacheGuest.Cache(name: "a", entries: [], commands: ["node": "${volume}/node/bin/node"]), ToolCacheGuest.Cache(name: "b", entries: [], commands: ["Node": "${volume}/node/bin/node"])])

        #expect(result.has("SAND_TC note tool cache b: command Node is already given by a; this one was not added"))
        #expect(g.target(g.bin.appendingPathComponent("node")) == g.real(g.volume("a").appendingPathComponent("node/bin/node")))
    }

    @Test func aCommandAnEarlierPathEntryHoldsIsReportedAsHidden() async throws {
        let g = try GuestTree()
        let volume = g.volume("dotnet")
        try g.makeVolume(at: volume, node: [], python: [], archives: [])
        try g.file(volume.appendingPathComponent("dotnet/dotnet"), "#!/bin/sh\n", executable: true)
        let own = g.root.appendingPathComponent("opt/bin")
        try g.file(own.appendingPathComponent("dotnet"), "#!/bin/sh\n", executable: true)
        try g.file(g.home.appendingPathComponent(".bash_profile"), "export PATH=\(own.path):$PATH\n")

        let result = try await g.run([ToolCacheGuest.Cache(name: "dotnet", entries: [], commands: ["dotnet": "${volume}/dotnet/dotnet"])])

        #expect(result.has("SAND_TC note tool cache dotnet: command dotnet is hidden by \(own.path)/dotnet; jobs run that one unless they use a setup step"))
        #expect(g.target(g.bin.appendingPathComponent("dotnet")) != nil)
    }

    @Test func theCommandsFolderLosesItsOldLinksAndKeepsOtherFiles() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("c"), node: [], python: [], archives: [])
        try g.link(g.bin.appendingPathComponent("stale"), to: "/nowhere")
        try g.file(g.bin.appendingPathComponent("notes.txt"), "kept")

        let result = try await g.run([ToolCacheGuest.Cache(name: "c", entries: [])])

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.bin.appendingPathComponent("stale")) == nil)
        #expect(g.read(g.bin.appendingPathComponent("notes.txt")) == "kept")
    }

    // MARK: Folders and the login file that cannot be written

    @Test func aFolderTheImageHasButTheUserCannotWriteIsLeftToItsOwner() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try FileManager.default.createDirectory(at: g.home.appendingPathComponent("hostedtoolcache"), withIntermediateDirectories: true)
        chmod(g.home.appendingPathComponent("hostedtoolcache").path, 0o555)
        defer { chmod(g.home.appendingPathComponent("hostedtoolcache").path, 0o755) }

        let result = try await g.run()

        #expect(result.exitCode == ToolCacheGuest.Exit.noFolder.rawValue)
        #expect(result.stderr == "the folder \(g.toolCache.path) cannot be made or written to\n")
        #expect(!g.recordedCalls.contains { $0.contains(" mkdir ") || $0.contains(" chown ") }, "\(g.recordedCalls)")
        #expect(!g.exists(g.home.appendingPathComponent(".bash_profile")))
    }

    @Test func aFolderThatCannotBeMadeWithoutSudoStopsTheStepAndChangesNothing() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        let profile = "export LANG=en_US.UTF-8\n"
        try g.file(g.home.appendingPathComponent(".bash_profile"), profile)
        chmod(g.home.path, 0o555)
        defer { chmod(g.home.path, 0o755) }

        let result = try await g.run(sudo: .refused)

        #expect(result.exitCode == ToolCacheGuest.Exit.noFolder.rawValue)
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)"))
        #expect(!g.exists(g.toolCache) && !g.exists(g.archives))
        #expect(g.profile == profile)
    }

    @Test func aFolderOnlySudoCanMakeIsMadeAndGivenToTheUser() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.home.appendingPathComponent(".bash_profile"))
        chmod(g.home.path, 0o555)
        defer { chmod(g.home.path, 0o755) }

        let result = try await g.run(sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.home.appendingPathComponent("hostedtoolcache")))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.toolCache.path)"))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.archives.path)"))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
    }

    @Test func aLoginFileThatCannotBeAppendedToStopsTheStepBeforeAnyLink() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try FileManager.default.createDirectory(at: g.home.appendingPathComponent(".bash_profile"), withIntermediateDirectories: true)

        let result = try await g.run([ToolCacheGuest.Cache(name: "tools", entries: nil, env: ["ANDROID_HOME": "${volume}/sdk"])])

        #expect(result.exitCode == ToolCacheGuest.Exit.loginFile.rawValue)
        #expect(result.stderr == "cannot append the exports to \(g.home.path)/.bash_profile\n")
        #expect(!g.exists(g.toolCache.appendingPathComponent("node")))
    }

    @Test func noFrameworkButPythonsGoesOntoTheGuestsFrameworkPath() async throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.volume.appendingPathComponent("Library/Frameworks/Other.framework/Versions/A/Other"), "other")
        try g.file(g.volume.appendingPathComponent("Library/Frameworks/PythonT.framework/Versions/3.14/bin/python3.14t"), "python 3.14.10t")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.frameworks.appendingPathComponent("Other.framework")))
        #expect(!g.recordedCalls.contains { $0.contains("Other.framework") })
        #expect(g.target(g.frameworks.appendingPathComponent("Python.framework")) != nil)
        #expect(g.target(g.frameworks.appendingPathComponent("PythonT.framework")) != nil)
    }

    // MARK: Ruby

    @Test func rubyIsLinkedUnderUsersRunnerWhenTheRunnersToolCacheIsAnotherFolder() async throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.homebrew(["gmp", "libyaml", "openssl@4"])
        let tools = g.root.appendingPathComponent("opt/toolcache")
        try g.file(g.home.appendingPathComponent(".bash_profile"), "export RUNNER_TOOL_CACHE=\(tools.path)\n")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) == g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7").path)
        #expect(g.exists(g.toolCache.appendingPathComponent("Ruby/3.4.7/arm64.complete")))
        #expect(!g.exists(tools.appendingPathComponent("Ruby")))
        #expect(g.target(tools.appendingPathComponent("node/24.23.0")) != nil)
        #expect(!result.stdout.contains("ruby"))
        #expect(result.has("SAND_TC linked tools=2 python=1 frameworks=1 actions=1 kept=0 shadowed=0 failed=0"))
    }

    @Test func aFormulaTheGuestLacksGetsOneNoteAndTheVersionIsLinkedAnyway() async throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.homebrew(["gmp"])

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) != nil)
        #expect(result.stdout.split(separator: "\n").filter { $0.contains("ruby") } == ["SAND_TC note tool cache tools: ruby 3.4.7 needs Homebrew libyaml and openssl@4, which this guest does not have"])
    }

    // A cache's steps or script may leave a FIFO or a link to a device where a Ruby build keeps its files, which the
    // step reads the formulas from regular files only.
    @Test func aRubyFileThatIsAFIFOOrALinkIsNotRead() async throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        let build = g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7/arm64")
        try FileManager.default.removeItem(at: build.appendingPathComponent("bin/ruby"))
        #expect(mkfifo(build.appendingPathComponent("bin/ruby").path, 0o644) == 0)
        try FileManager.default.createDirectory(at: build.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: build.appendingPathComponent("lib/libzero.dylib").path, withDestinationPath: "/dev/zero")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) != nil)
        #expect(result.stdout.split(separator: "\n").filter { $0.contains("ruby") } == ["SAND_TC note tool cache tools: ruby 3.4.7 needs Homebrew libyaml and openssl@4, which this guest does not have"])
    }

    @Test func theImagesOwnRubyEntryWins() async throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.file(g.toolCache.appendingPathComponent("Ruby/3.4.7/arm64/bin/ruby"), "the image's ruby")

        let result = try await g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("Ruby/3.4.7")))
        #expect(g.read(g.toolCache.appendingPathComponent("Ruby/3.4.7/arm64/bin/ruby")) == "the image's ruby")
        #expect(!result.stdout.contains("note tool cache tools: ruby"))
        #expect(result.has("SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=1 shadowed=0 failed=0"))
    }

    @Test func withoutUsersRunnerTheRubyFolderIsMadeWithSudoAndGivenToTheUser() async throws {
        let g = try GuestTree(runnerLink: false)
        try g.makeVolume(python: [], ruby: ["3.4.7"])
        let users = g.root.appendingPathComponent("Users")
        chmod(users.path, 0o555)
        defer { chmod(users.path, 0o755) }

        let result = try await g.run(sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)/Ruby"))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.toolCache.path)/Ruby"))
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) == g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7").path)
        #expect(g.target(g.home.appendingPathComponent("hostedtoolcache/node/24.23.0")) != nil)
    }

    @Test func aHostedtoolcacheTheUserCannotWriteGetsItsRubyFolderWithSudo() async throws {
        let g = try GuestTree()
        try g.makeVolume(python: [], ruby: ["3.4.7"])
        let tools = g.root.appendingPathComponent("opt/toolcache")
        try g.file(g.home.appendingPathComponent(".bash_profile"), "export RUNNER_TOOL_CACHE=\(tools.path)\n")
        try FileManager.default.createDirectory(at: g.toolCache, withIntermediateDirectories: true)
        chmod(g.toolCache.path, 0o555)
        defer { chmod(g.toolCache.path, 0o755) }

        let result = try await g.run(sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)/Ruby"))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.toolCache.path)/Ruby"))
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) == g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7").path)
        #expect(!result.stdout.contains("ruby skipped"))
    }

    @Test func withoutUsersRunnerOrSudoRubyIsLeftOutWithOneNoteAndTheOtherToolsAreLinked() async throws {
        let g = try GuestTree(runnerLink: false)
        try g.makeVolume(python: [], ruby: ["3.4.7"])
        let users = g.root.appendingPathComponent("Users")
        chmod(users.path, 0o555)
        defer { chmod(users.path, 0o755) }

        let result = try await g.run(sudo: .refused)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.runner))
        #expect(g.target(g.home.appendingPathComponent("hostedtoolcache/node/24.23.0")) != nil)
        #expect(g.target(g.home.appendingPathComponent("actionarchivecache/actions_checkout")) != nil)
        #expect(result.stdout.split(separator: "\n").filter { $0.contains("ruby") } == ["SAND_TC note tool cache: ruby skipped: /Users/runner/hostedtoolcache/Ruby cannot be made or written to, and ruby/setup-ruby looks only there"])
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=1 kept=0 shadowed=0 failed=0"))
    }

    /// The absolute paths written out in a line of the script, leaving out those that start at a variable, such as
    /// `$R/Users`, and slashes inside a word, such as `s/^x//` or `${v#*/}`.
    static func literalPaths(in line: Substring) -> [String] {
        let boundaries: Set<Character> = [" ", "\t", "=", "(", ":", "'", "\"", "-", "<", ">", "|", ";", "&"]
        let ends: Set<Character> = [" ", "\t", ";", ")", "\"", "'", "}"]
        var paths: [String] = []
        for range in line.ranges(of: #/\/[^\/\s*"'$)}\\]/#) {
            var before = line[..<range.lowerBound]
            if before.last == "\"" {
                before = before.dropLast()
            }
            if before.contains(#/\$\{?[A-Za-z_][A-Za-z0-9_]*\}?$/#) {
                continue
            }
            guard line[..<range.lowerBound].last.map(boundaries.contains) ?? true else {
                continue
            }
            paths.append(String(line[range.lowerBound...].prefix { !ends.contains($0) }))
        }
        return paths
    }

    @Test func theContainmentCheckFindsAPathWrittenOut() {
        #expect(Self.literalPaths(in: "  mkdir -p /tmp/x 2> /dev/null") == ["/tmp/x", "/dev/null"])
        #expect(Self.literalPaths(in: #"printf x >>/private/etc/y; ln -s "$V"/a "$R/b" ${HOME}/c"#) == ["/private/etc/y"])
        #expect(Self.literalPaths(in: #"v=${rest#*/Versions/}; sed -n "s/^a=//p"; x=${y%%/*}"#).isEmpty)
    }

    // Every path the script touches starts at SAND_TC_ROOT or HOME, its commands with outside effects are the stubs,
    // and the folders it links into come from the login shell, which is a stub too.
    @Test func theScriptCannotReachOutsideTheFolderItIsGiven() async throws {
        let script = ToolCacheGuest.script(.macos)
        let allowed: Set<String> = ["/usr/bin/perl", "/usr/bin/id", "/dev/null", "/bin/bash"]
        for line in script.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            // Words, not paths: PATH's value, the pattern Ruby's libraries are read with, the notes sand logs, and the
            // pattern a readlink answer is matched with.
            let prose = line.hasPrefix("PATH=") || line.hasPrefix("RUBY_LIBS=") || line.contains("note \"") || line.contains("/Library/Frameworks/*.framework/Versions/*)")
            if !prose {
                let outside = Self.literalPaths(in: line).filter { !allowed.contains($0) }
                #expect(outside.isEmpty, "a path that does not start at a variable: \(line)")
            }
            let code = String(line).replacing(#/"[^"]*"|'[^']*'/#, with: "")
            let words = code.split(whereSeparator: { " \t;|&()!".contains($0) })
            #expect(!words.contains("sudo") && !words.contains("diskutil"), "a command outside the variables: \(line)")
            #expect(!line.contains("~"), "\(line)")
        }
        #expect(script.contains("R=${SAND_TC_ROOT:-}") && script.contains(": \"${HOME:?}\""))

        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.file(g.volume.appendingPathComponent("bin/tool"), "#!/bin/sh\n", executable: true)
        let result = try await g.run([ToolCacheGuest.Cache(name: "tools", entries: nil, env: ["TOOL_HOME": "${volume}/bin"], commands: ["tool": "${volume}/bin/tool"])])
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(Set(g.lastEnvironment.keys) == ["HOME", "SAND_TC_ROOT", "SAND_TC_SUDO", "SAND_TC_DISKUTIL", "SAND_TC_WAIT", "SAND_TC_LOGIN_SHELL"])
        #expect(g.lastEnvironment.values.allSatisfy { $0 == "0" || $0.hasPrefix(g.root.path) })
        // The arguments, not the program: the only program run under sudo that is not a stub's own path is id.
        let paths = g.recordedCalls.flatMap { $0.split(separator: " ").dropFirst($0.hasPrefix("sudo ") ? 3 : 1) }.filter { $0.hasPrefix("/") }
        #expect(!paths.isEmpty)
        #expect(paths.allSatisfy { $0.hasPrefix(g.root.path) }, "\(paths)")
        let walker = try #require(FileManager.default.enumerator(atPath: g.root.path))
        while let relative = walker.nextObject() as? String {
            let url = g.root.appendingPathComponent(relative)
            guard let target = g.target(url), !relative.hasPrefix("Volumes/"), relative != "Users/runner" else {
                continue
            }
            #expect(target.hasPrefix(g.volume.path) || target.hasPrefix(g.real(g.volume)), "\(relative) -> \(target)")
        }
    }

    // MARK: Versions an older guest cannot run

    private func rubyAndNode() -> ToolCacheGuest.Cache {
        built("github", entries: ["node/24.23.0/arm64@13.5", "node/22.23.5/arm64@11.0", "Ruby/4.0.10/arm64@15.0", "Ruby/3.4.7/arm64@15.0"])
    }

    @Test func aMacOS14GuestLeavesOutWhatNeedsANewerMacOSAndNamesEveryVersionInOneNote() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: ["24.23.0", "22.23.5"], python: [], ruby: ["4.0.10", "3.4.7"])
        try g.homebrew(["gmp", "libyaml", "openssl@4"])

        let result = try await g.run([rubyAndNode()], macOS: "14.7.2")

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(g.exists(g.toolCache.appendingPathComponent("node/22.23.5")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Ruby/4.0.10")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Ruby/3.4.7")))
        #expect(result.lines(starting: "SAND_TC note tool cache github left out") == ["SAND_TC note tool cache github left out for macOS 14.7.2: Ruby 4.0.10 (needs 15.0), Ruby 3.4.7 (needs 15.0)"])
        #expect(result.has("SAND_TC cache github mounted=by-itself waited=0s tools=2 python=0 frameworks=0 actions=1 kept=0 shadowed=0 failed=0 env=0 commands=0"))
    }

    @Test func aMacOS15GuestLinksAVersionThatNeedsMacOS15AndSaysNothingIsLeftOut() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: ["24.23.0", "22.23.5"], python: [], ruby: ["4.0.10", "3.4.7"])
        try g.homebrew(["gmp", "libyaml", "openssl@4"])

        let result = try await g.run([rubyAndNode()], macOS: "15.0")

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/4.0.10")) == g.volume("github").appendingPathComponent("hostedtoolcache/Ruby/4.0.10").path)
        #expect(g.exists(g.toolCache.appendingPathComponent("Ruby/3.4.7")))
        #expect(result.lines(starting: "SAND_TC note tool cache github left out").isEmpty)
    }

    @Test func theMinimumIsComparedByMajorAndMinor() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: ["24.23.0", "22.23.5"], python: [], archives: [])

        let result = try await g.run([built("github", entries: ["node/24.23.0/arm64@13.5", "node/22.23.5/arm64@13.4"])], macOS: "13.4.1")

        #expect(!g.exists(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(g.exists(g.toolCache.appendingPathComponent("node/22.23.5")))
        #expect(result.lines(starting: "SAND_TC note tool cache github left out") == ["SAND_TC note tool cache github left out for macOS 13.4.1: node 24.23.0 (needs 13.5)"])
    }

    @Test func aGuestWhoseMacOSCannotBeReadLinksEveryListedEntry() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: ["24.23.0"], python: [], archives: [])

        let result = try await g.run([built("github", entries: ["node/24.23.0/arm64@99.0"])], macOS: "")

        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(result.lines(starting: "SAND_TC note tool cache github left out").isEmpty)
    }

    @Test func anEntryNotInTheListIsNotLinkedWhateverItsFolderHolds() async throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.volume("github"), node: ["24.23.0", "22.23.5"], python: [], archives: [])
        try g.file(g.volume("github").appendingPathComponent("hostedtoolcache/go/1.27.4/arm64/bin/go"), "go", executable: true)

        let result = try await g.run([built("github", entries: ["node/24.23.0/arm64@13.5"])], macOS: "26.1")

        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("node/22.23.5")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("go")))
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0"))
    }

    @Test func anEntryWithAMinimumIsPassedWithItAndAMalformedMinimumIsLeftOut() {
        let caches = [built("github", entries: ["node/24.23.0/arm64@13.5", "go/1.27.4/arm64@13.0'", "Ruby/4.0.10/arm64@", "Python/3.14.10/arm64"])]
        #expect(ToolCacheGuest.arguments(caches) == "set -- 'cache' 'github' 'entry' 'node/24.23.0/arm64@13.5' 'entry' 'Python/3.14.10/arm64'")
    }

    // MARK: What sand reads from the script

    @Test func theReportIsReadFromTheScriptsLines() {
        let report = ToolCacheGuest.Report(stdout: """
            noise from a login file
            SAND_TC mount=github ok
            SAND_TC mount=gone failed: Volume on disk4s1 failed to mount
            SAND_TC cache gone unavailable not-mounted SandToolCache-gone did not appear within 30s, and diskutil mount did not mount it
            SAND_TC note tool cache: python skipped: no sudo
            SAND_TC cache github mounted=diskutil waited=3s tools=2 python=1 frameworks=1 actions=3 kept=1 shadowed=0 failed=0 env=2 commands=1
            SAND_TC linked tools=2 python=1 frameworks=1 actions=3 kept=1 shadowed=0 failed=0
            SAND_TC folder tools /Users/runner/hostedtoolcache
            SAND_TC folder actions /Users/runner/action archive cache
            SAND_TC appended /Users/admin/.bash_profile
            """)
        #expect(report.notes == ["tool cache: python skipped: no sudo"])
        #expect(report.mounts == ["github": "ok", "gone": "Volume on disk4s1 failed to mount"])
        #expect(report.unavailable == [.init(name: "gone", code: "not-mounted", detail: "SandToolCache-gone did not appear within 30s, and diskutil mount did not mount it")])
        #expect(report.caches.map(\.name) == ["github"])
        #expect(report.caches.first?.linkedLine == "tools 2, python 1, frameworks 1, actions 3, kept 1, shadowed 0, failed 0")
        #expect(report.caches.first?.fields["mounted"] == "diskutil")
        #expect(report.caches.first?.count("env") == 2 && report.caches.first?.count("commands") == 1)
        #expect(report.linkedLine == "tools 2, python 1, frameworks 1, actions 3, kept 1, shadowed 0, failed 0")
        #expect(report.toolFolder == "/Users/runner/hostedtoolcache")
        #expect(report.actionFolder == "/Users/runner/action archive cache")
        #expect(report.appended == "/Users/admin/.bash_profile")
        #expect(ToolCacheGuest.Report(stdout: "").linkedLine == nil)
    }

    @Test(arguments: [
        (Int32(6), "the guest's tool cache or action archive folder cannot be made or written to (why)"),
        (7, "the guest's bash login file cannot be written (why)"),
        (255, "SSH to the guest failed (why)"),
        (1, "the guest step ended with exit code 1 (why)"),
    ])
    func everyExitCodeHasWordsForTheWarning(code: Int32, reason: String) {
        #expect(ToolCacheGuest.reason(exitCode: code, stderr: "first\nwhy\n") == reason)
    }

    @Test func eachUnavailableCodeHasWordsForTheWarning() {
        let reasons = ["not-mounted", "no-marker", "other-cache", "newer-layout"].map { ToolCacheGuest.unavailableReason(.init(name: "dotnet", code: $0, detail: "other")) }
        #expect(reasons == [
            "the volume SandToolCache-dotnet is not mounted in the guest",
            "the volume SandToolCache-dotnet has no .sand-tool-cache file, so it is not a disk sand prepared",
            "the volume SandToolCache-dotnet holds the tool cache other",
            "the disk was made for a newer sand",
        ])
    }
}
