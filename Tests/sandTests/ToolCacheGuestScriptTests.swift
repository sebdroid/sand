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
    }

    static let checkoutSHA = "3d3c42e5aac5ba805825da76410c181273ba90b1"

    let root: URL
    var volume: URL { root.appendingPathComponent("Volumes/SandToolCache") }
    var staged: URL { root.appendingPathComponent("staged") }
    var home: URL { root.appendingPathComponent("Users/admin") }
    var runner: URL { root.appendingPathComponent("Users/runner") }
    var toolCache: URL { runner.appendingPathComponent("hostedtoolcache") }
    var archives: URL { runner.appendingPathComponent("actionarchivecache") }
    var frameworks: URL { root.appendingPathComponent("Library/Frameworks") }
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

    // MARK: Building the tree

    func file(_ url: URL, _ contents: String = "") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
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
    func makeVolume(at volume: URL? = nil, marker: String? = "1\n", node: [String] = ["24.23.0"], python: Bool = true, ruby: [String] = []) throws {
        let volume = volume ?? self.volume
        if let marker {
            try file(volume.appendingPathComponent(".sand-tool-cache"), marker)
        }
        for version in node {
            try file(volume.appendingPathComponent("hostedtoolcache/node/\(version)/arm64/bin/node"), "node \(version)")
            try file(volume.appendingPathComponent("hostedtoolcache/node/\(version)/arm64.complete"))
        }
        if python {
            let entry = volume.appendingPathComponent("hostedtoolcache/Python/3.14.10")
            // The links point into the guest's /Library/Frameworks, as the pkg's setup.sh makes them.
            try link(entry.appendingPathComponent("arm64/bin"), to: "/Library/Frameworks/Python.framework/Versions/3.14/bin")
            try link(entry.appendingPathComponent("arm64/python"), to: "./bin/python3.14")
            try file(entry.appendingPathComponent("arm64.complete"))
            let framework = volume.appendingPathComponent("Library/Frameworks/Python.framework")
            try file(framework.appendingPathComponent("Versions/3.14/bin/python3.14"), "python 3.14.10")
            try link(framework.appendingPathComponent("Versions/Current"), to: "3.14")
        }
        for version in ruby {
            let build = volume.appendingPathComponent("hostedtoolcache/Ruby/\(version)/arm64")
            let libraries = Self.rubyLibraries
            try file(build.appendingPathComponent("bin/ruby"), "\0\(libraries["gmp"]!)\0")
            try file(build.appendingPathComponent("lib/ruby/3.4.0/arm64-darwin24/psych.bundle"), "\0\(libraries["libyaml"]!)\0")
            try file(build.appendingPathComponent("lib/ruby/3.4.0/arm64-darwin24/openssl.bundle"), "\0\(libraries["openssl@4"]!)\0")
            try file(volume.appendingPathComponent("hostedtoolcache/Ruby/\(version)/arm64.complete"))
        }
        try file(volume.appendingPathComponent("actionarchivecache/actions_checkout/\(Self.checkoutSHA).tar.gz"), "archive")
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

    var recordedCalls: [String] {
        (read(calls) ?? "").split(separator: "\n").map(String.init)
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

    @discardableResult
    func run(sudo: Sudo = .works, diskutil: Diskutil = .fails, login: LoginShell = .readsTheLoginFile) throws -> Result {
        let sudoStub = try stub("sudo", """
            printf 'sudo %s\\n' "$*" >> '\(calls.path)'
            \(Self.sudoBody(sudo))
            """)
        let diskutilStub = try stub("diskutil", """
            printf 'diskutil %s\\n' "$*" >> '\(calls.path)'
            \(diskutil == .mounts ? "mkdir -p '\(volume.deletingLastPathComponent().path)' && mv '\(staged.path)' '\(volume.path)'" : "exit 1")
            """)
        let loginStub = try stub("login-shell", """
            printf 'login %s\\n' "$1" >> '\(calls.path)'
            [ "$1" = -lc ] || exit 64
            \(login == .readsTheLoginFile ? #"for f in .bash_profile .bash_login .profile; do if [ -f "$HOME/$f" ]; then . "$HOME/$f"; break; fi; done"# : "")
            eval "$2"
            """)
        let script = root.appendingPathComponent("guest.sh")
        try file(script, ToolCacheGuest.script)
        let environment = [
            "HOME": home.path,
            "SAND_TC_ROOT": root.path,
            "SAND_TC_SUDO": sudoStub,
            "SAND_TC_DISKUTIL": diskutilStub,
            "SAND_TC_WAIT": "0",
            "SAND_TC_LOGIN_SHELL": loginStub,
        ]
        lastEnvironment = environment
        let stdout = root.appendingPathComponent("stdout")
        let stderr = root.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: stdout.path, contents: nil)
        FileManager.default.createFile(atPath: stderr.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["-i"] + environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + ["/bin/bash", script.path]
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: stdout)
        process.standardError = try FileHandle(forWritingTo: stderr)
        try process.run()
        process.waitUntilExit()
        return Result(exitCode: process.terminationStatus, stdout: read(stdout) ?? "", stderr: read(stderr) ?? "")
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheGuestScriptTests {
    private let checkout = "actions_checkout/\(GuestTree.checkoutSHA).tar.gz"

    @Test func theScriptIsValidBash() throws {
        let file = try TemporaryFolders.make("script").appendingPathComponent("guest.sh")
        try Data(ToolCacheGuest.script.utf8).write(to: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-n", file.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func aGuestWithNoCacheGetsEverythingLinkedAndTheExportsAppended() throws {
        let g = try GuestTree()
        try g.makeVolume()

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) == g.volume.appendingPathComponent("hostedtoolcache/node/24.23.0").path)
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node")))
        // What tool-cache's find() checks, through the link.
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node/24.23.0/arm64").resolvingSymlinksInPath()))
        #expect(g.exists(g.toolCache.appendingPathComponent("node/24.23.0/arm64.complete")))
        #expect(g.target(g.archives.appendingPathComponent("actions_checkout")) == g.volume.appendingPathComponent("actionarchivecache/actions_checkout").path)
        #expect(g.exists(g.archives.appendingPathComponent(checkout)))
        #expect(result.has("SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=0 failed=0"))
        #expect(result.has("SAND_TC volume mounted=by-itself waited=0s"))
        #expect(result.has("SAND_TC folder tools \(g.toolCache.path)"))
        #expect(result.has("SAND_TC folder actions \(g.archives.path)"))
        #expect(result.has("SAND_TC appended \(g.home.path)/.bash_profile"))
        #expect(g.read(g.home.appendingPathComponent(".bash_profile")) == """

            # sand: tool cache disk
            export RUNNER_TOOL_CACHE='\(g.toolCache.path)'
            export AGENT_TOOLSDIRECTORY='\(g.toolCache.path)'
            export ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE='\(g.archives.path)'

            """)
    }

    @Test func pythonsFrameworkIsLinkedWithSudoAndItsEntryGoesWhereSetupPythonLooks() throws {
        let g = try GuestTree()
        try g.makeVolume()

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        let framework = g.volume.appendingPathComponent("Library/Frameworks/Python.framework").path
        #expect(g.target(g.frameworks.appendingPathComponent("Python.framework")) == framework)
        #expect(g.recordedCalls.contains("sudo -n ln -s \(framework) \(g.frameworks.path)/Python.framework"))
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) == g.volume.appendingPathComponent("hostedtoolcache/Python/3.14.10").path)
        #expect(g.read(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14/bin/python3.14")) == "python 3.14.10")
    }

    @Test func aDiskBuiltByAnotherUIDGivesANote() throws {
        let g = try GuestTree()
        try g.makeVolume(marker: "1\nuid=999\nbuilt=2026-12-05T10:00:00Z\n")
        let result = try g.run()
        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.stdout.contains("SAND_TC note the tool cache was built by uid 999 and this job runs as uid \(getuid())"))
    }

    @Test func aMarkerWithoutAUIDOrWithTheJobsOwnGivesNoNote() throws {
        for marker in ["1\n", "1\nuid=\(getuid())\n"] {
            let g = try GuestTree()
            try g.makeVolume(marker: marker)
            let result = try g.run()
            #expect(result.exitCode == 0, "\(result.stderr)")
            #expect(!result.stdout.contains("SAND_TC note the tool cache was built"))
        }
    }

    @Test func theImagesOwnEntryWins() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.toolCache.appendingPathComponent("node/24.23.0/arm64/bin/node"), "the image's node")
        try g.file(g.archives.appendingPathComponent(checkout), "the image's archive")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node/24.23.0")))
        #expect(g.read(g.toolCache.appendingPathComponent("node/24.23.0/arm64/bin/node")) == "the image's node")
        #expect(g.read(g.archives.appendingPathComponent(checkout)) == "the image's archive")
        #expect(result.has("SAND_TC linked tools=0 python=1 frameworks=1 actions=0 kept=2 failed=0"))
    }

    @Test func aSecondPatchVersionSitsNextToTheImagesFirst() throws {
        let g = try GuestTree()
        try g.makeVolume(node: ["24.23.0"])
        try g.file(g.toolCache.appendingPathComponent("node/24.22.0/arm64/bin/node"), "the image's node")
        try g.file(g.archives.appendingPathComponent("actions_checkout/0000000000000000000000000000000000000000.tar.gz"), "older")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("node/24.22.0")))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
        #expect(g.isRealDirectory(g.archives.appendingPathComponent("actions_checkout")))
        #expect(g.target(g.archives.appendingPathComponent(checkout)) == g.volume.appendingPathComponent("actionarchivecache/\(checkout)").path)
    }

    @Test func theImagesOwnPythonFrameworkVersionWinsAndTheDisksEntriesForItAreLeftOut() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14/bin/python3.14"), "the image's python 3.14.7")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python/3.14.10")) && g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) == nil)
        #expect(!g.recordedCalls.contains { $0.contains(" ln -s ") })
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=1 kept=2 failed=0"))
    }

    @Test func aFrameworkVersionTheImageLacksIsLinkedIntoItsOwnFramework() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.frameworks.appendingPathComponent("Python.framework/Versions/3.13/bin/python3.13"), "the image's python 3.13")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.frameworks.appendingPathComponent("Python.framework")))
        #expect(g.target(g.frameworks.appendingPathComponent("Python.framework/Versions/3.14")) == g.volume.appendingPathComponent("Library/Frameworks/Python.framework/Versions/3.14").path)
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) != nil)
        #expect(result.has("SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=0 failed=0"))
    }

    @Test func withoutPasswordlessSudoPythonIsLeftOutAndSaidSo() throws {
        let g = try GuestTree()
        try g.makeVolume()

        let result = try g.run(sudo: .refused)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.frameworks.appendingPathComponent("Python.framework")))
        #expect(!g.exists(g.toolCache.appendingPathComponent("Python")))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
        #expect(result.has("SAND_TC note python skipped: sudo -n does not work for this user, and linking a framework into /Library/Frameworks needs it"))
        #expect(g.recordedCalls.filter { $0.hasPrefix("sudo ") } == ["sudo -n /usr/bin/id -u"])
    }

    @Test func withoutUsersRunnerTheHomeFolderIsUsedAndPythonIsLeftOut() throws {
        let g = try GuestTree(runnerLink: false)
        try g.makeVolume()

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.home.appendingPathComponent("hostedtoolcache/node/24.23.0")) != nil)
        #expect(result.has("SAND_TC note python skipped: /Users/runner does not exist, and setup-python on macOS looks only in /Users/runner/hostedtoolcache"))
        #expect(!g.exists(g.frameworks))
    }

    @Test func foldersTheImagesLoginShellNamesAreUsedAndNothingIsAppended() throws {
        let g = try GuestTree()
        try g.makeVolume()
        let tools = g.root.appendingPathComponent("opt/toolcache")
        let actions = g.root.appendingPathComponent("opt/archives")
        let profile = "export RUNNER_TOOL_CACHE=\(tools.path)\nexport ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE=\(actions.path)\n"
        try g.file(g.home.appendingPathComponent(".bash_profile"), profile)

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(tools.appendingPathComponent("node/24.23.0")) != nil)
        #expect(g.target(actions.appendingPathComponent("actions_checkout")) != nil)
        #expect(g.target(g.toolCache.appendingPathComponent("Python/3.14.10")) != nil)
        #expect(g.read(g.home.appendingPathComponent(".bash_profile")) == profile)
        #expect(!result.stdout.contains("SAND_TC appended"))
    }

    @Test func theLoginFileIsAppendedOnceAndNotTwice() throws {
        let g = try GuestTree()
        try g.makeVolume()

        try g.run()
        let second = try g.run()

        #expect(second.exitCode == 0, "\(second.stderr)")
        #expect(g.read(g.home.appendingPathComponent(".bash_profile"))?.components(separatedBy: "# sand: tool cache disk").count == 2)
        #expect(second.has("SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=4 failed=0"))
        #expect(!second.stdout.contains("SAND_TC appended"))
    }

    @Test func theLoginFileIsAppendedOnceEvenWhenTheLoginShellReadsNothing() throws {
        let g = try GuestTree()
        try g.makeVolume()

        try g.run(login: .readsNothing)
        try g.run(login: .readsNothing)

        #expect(g.read(g.home.appendingPathComponent(".bash_profile"))?.components(separatedBy: "# sand: tool cache disk").count == 2)
    }

    @Test func theExportsGoToTheLoginFileBashReadsAndNoNewOneShadowsIt() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.home.appendingPathComponent(".profile"), "export LANG=en_US.UTF-8\n")

        let result = try g.run()

        #expect(result.has("SAND_TC appended \(g.home.path)/.profile"))
        #expect(!g.exists(g.home.appendingPathComponent(".bash_profile")))
        #expect(g.read(g.home.appendingPathComponent(".profile"))?.contains("export RUNNER_TOOL_CACHE='\(g.toolCache.path)'") == true)
    }

    @Test func aVolumeWithoutTheMarkerChangesNothing() throws {
        let g = try GuestTree()
        try g.makeVolume(marker: nil)

        let result = try g.run()

        #expect(result.exitCode == ToolCacheGuest.Exit.noMarker.rawValue)
        #expect(result.stderr == "\(g.volume.path) has no .sand-tool-cache file\n")
        #expect(result.stdout.isEmpty)
        #expect(g.recordedCalls.isEmpty, "a mounted volume needs no diskutil")
        #expect(!g.exists(g.toolCache) && !g.exists(g.archives) && !g.exists(g.frameworks))
        #expect(!g.exists(g.home.appendingPathComponent(".bash_profile")))
    }

    @Test func aVolumeThatIsNotMountedIsMountedWithDiskutilThenWithSudoAndOtherwiseChangesNothing() throws {
        let g = try GuestTree()

        let result = try g.run()

        #expect(result.exitCode == ToolCacheGuest.Exit.notMounted.rawValue)
        #expect(result.stderr == "SandToolCache did not appear within 0s, and diskutil mount SandToolCache did not mount it\n")
        let diskutil = g.lastEnvironment["SAND_TC_DISKUTIL"] ?? ""
        #expect(g.recordedCalls == ["diskutil mount SandToolCache", "sudo -n \(diskutil) mount SandToolCache", "diskutil mount SandToolCache"])
        #expect(!g.exists(g.toolCache) && !g.exists(g.home.appendingPathComponent(".bash_profile")))
    }

    @Test func aVolumeThatDiskutilMountsIsUsed() throws {
        let g = try GuestTree()
        try g.makeVolume(at: g.staged)

        let result = try g.run(diskutil: .mounts)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TC volume mounted=diskutil waited=0s"))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
    }

    @Test func aDiskForANewerLayoutIsNotRead() throws {
        let g = try GuestTree()
        try g.makeVolume(marker: "2\n")

        let result = try g.run()

        #expect(result.exitCode == ToolCacheGuest.Exit.newerLayout.rawValue)
        #expect(!g.exists(g.toolCache))
    }

    // MARK: Folders and the login file that cannot be written

    @Test func aFolderTheImageHasButTheUserCannotWriteIsLeftToItsOwner() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try FileManager.default.createDirectory(at: g.home.appendingPathComponent("hostedtoolcache"), withIntermediateDirectories: true)
        chmod(g.home.appendingPathComponent("hostedtoolcache").path, 0o555)
        defer { chmod(g.home.appendingPathComponent("hostedtoolcache").path, 0o755) }

        let result = try g.run()

        #expect(result.exitCode == ToolCacheGuest.Exit.noFolder.rawValue)
        #expect(result.stderr == "the folder \(g.toolCache.path) cannot be made or written to\n")
        #expect(!g.recordedCalls.contains { $0.contains(" mkdir ") || $0.contains(" chown ") }, "\(g.recordedCalls)")
        #expect(!g.exists(g.home.appendingPathComponent(".bash_profile")))
    }

    @Test func aFolderThatCannotBeMadeWithoutSudoStopsTheStepAndChangesNothing() throws {
        let g = try GuestTree()
        try g.makeVolume()
        let profile = "export LANG=en_US.UTF-8\n"
        try g.file(g.home.appendingPathComponent(".bash_profile"), profile)
        chmod(g.home.path, 0o555)
        defer { chmod(g.home.path, 0o755) }

        let result = try g.run(sudo: .refused)

        #expect(result.exitCode == ToolCacheGuest.Exit.noFolder.rawValue)
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)"))
        #expect(!g.exists(g.toolCache) && !g.exists(g.archives))
        #expect(g.read(g.home.appendingPathComponent(".bash_profile")) == profile)
    }

    @Test func aFolderOnlySudoCanMakeIsMadeAndGivenToTheUser() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.home.appendingPathComponent(".bash_profile"))
        chmod(g.home.path, 0o555)
        defer { chmod(g.home.path, 0o755) }

        let result = try g.run(sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.home.appendingPathComponent("hostedtoolcache")))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.toolCache.path)"))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.archives.path)"))
        #expect(g.target(g.toolCache.appendingPathComponent("node/24.23.0")) != nil)
    }

    @Test func aLoginFileThatCannotBeAppendedToStopsTheStepBeforeAnyLink() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try FileManager.default.createDirectory(at: g.home.appendingPathComponent(".bash_profile"), withIntermediateDirectories: true)

        let result = try g.run()

        #expect(result.exitCode == ToolCacheGuest.Exit.loginFile.rawValue)
        #expect(result.stderr == "cannot append the exports to \(g.home.path)/.bash_profile\n")
        #expect(!g.exists(g.toolCache.appendingPathComponent("node")))
    }

    @Test func noFrameworkButPythonsGoesOntoTheGuestsFrameworkPath() throws {
        let g = try GuestTree()
        try g.makeVolume()
        try g.file(g.volume.appendingPathComponent("Library/Frameworks/Other.framework/Versions/A/Other"), "other")
        try g.file(g.volume.appendingPathComponent("Library/Frameworks/PythonT.framework/Versions/3.14/bin/python3.14t"), "python 3.14.10t")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.frameworks.appendingPathComponent("Other.framework")))
        #expect(!g.recordedCalls.contains { $0.contains("Other.framework") })
        #expect(g.target(g.frameworks.appendingPathComponent("Python.framework")) != nil)
        #expect(g.target(g.frameworks.appendingPathComponent("PythonT.framework")) != nil)
    }

    // MARK: Ruby

    @Test func rubyIsLinkedUnderUsersRunnerWhenTheRunnersToolCacheIsAnotherFolder() throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.homebrew(["gmp", "libyaml", "openssl@4"])
        let tools = g.root.appendingPathComponent("opt/toolcache")
        try g.file(g.home.appendingPathComponent(".bash_profile"), "export RUNNER_TOOL_CACHE=\(tools.path)\n")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) == g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7").path)
        #expect(g.exists(g.toolCache.appendingPathComponent("Ruby/3.4.7/arm64.complete")))
        #expect(!g.exists(tools.appendingPathComponent("Ruby")))
        #expect(g.target(tools.appendingPathComponent("node/24.23.0")) != nil)
        #expect(!result.stdout.contains("note ruby"))
        #expect(result.has("SAND_TC linked tools=2 python=1 frameworks=1 actions=1 kept=0 failed=0"))
    }

    @Test func aFormulaTheGuestLacksGetsOneNoteAndTheVersionIsLinkedAnyway() throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.homebrew(["gmp"])

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) != nil)
        #expect(result.stdout.split(separator: "\n").filter { $0.contains("note ruby") } == ["SAND_TC note ruby 3.4.7 needs Homebrew libyaml and openssl@4, which this guest does not have"])
    }

    @Test func theImagesOwnRubyEntryWins() throws {
        let g = try GuestTree()
        try g.makeVolume(ruby: ["3.4.7"])
        try g.file(g.toolCache.appendingPathComponent("Ruby/3.4.7/arm64/bin/ruby"), "the image's ruby")

        let result = try g.run()

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.isRealDirectory(g.toolCache.appendingPathComponent("Ruby/3.4.7")))
        #expect(g.read(g.toolCache.appendingPathComponent("Ruby/3.4.7/arm64/bin/ruby")) == "the image's ruby")
        #expect(!result.stdout.contains("note ruby"))
        #expect(result.has("SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=1 failed=0"))
    }

    @Test func withoutUsersRunnerTheRubyFolderIsMadeWithSudoAndGivenToTheUser() throws {
        let g = try GuestTree(runnerLink: false)
        try g.makeVolume(python: false, ruby: ["3.4.7"])
        let users = g.root.appendingPathComponent("Users")
        chmod(users.path, 0o555)
        defer { chmod(users.path, 0o755) }

        let result = try g.run(sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)/Ruby"))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.toolCache.path)/Ruby"))
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) == g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7").path)
        #expect(g.target(g.home.appendingPathComponent("hostedtoolcache/node/24.23.0")) != nil)
    }

    @Test func aHostedtoolcacheTheUserCannotWriteGetsItsRubyFolderWithSudo() throws {
        let g = try GuestTree()
        try g.makeVolume(python: false, ruby: ["3.4.7"])
        let tools = g.root.appendingPathComponent("opt/toolcache")
        try g.file(g.home.appendingPathComponent(".bash_profile"), "export RUNNER_TOOL_CACHE=\(tools.path)\n")
        try FileManager.default.createDirectory(at: g.toolCache, withIntermediateDirectories: true)
        chmod(g.toolCache.path, 0o555)
        defer { chmod(g.toolCache.path, 0o755) }

        let result = try g.run(sudo: .asRoot)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(g.recordedCalls.contains("sudo -n mkdir -p \(g.toolCache.path)/Ruby"))
        #expect(g.recordedCalls.contains("sudo -n chown \(NSUserName()) \(g.toolCache.path)/Ruby"))
        #expect(g.target(g.toolCache.appendingPathComponent("Ruby/3.4.7")) == g.volume.appendingPathComponent("hostedtoolcache/Ruby/3.4.7").path)
        #expect(!result.stdout.contains("note ruby skipped"))
    }

    @Test func withoutUsersRunnerOrSudoRubyIsLeftOutWithOneNoteAndTheOtherToolsAreLinked() throws {
        let g = try GuestTree(runnerLink: false)
        try g.makeVolume(python: false, ruby: ["3.4.7"])
        let users = g.root.appendingPathComponent("Users")
        chmod(users.path, 0o555)
        defer { chmod(users.path, 0o755) }

        let result = try g.run(sudo: .refused)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!g.exists(g.runner))
        #expect(g.target(g.home.appendingPathComponent("hostedtoolcache/node/24.23.0")) != nil)
        #expect(g.target(g.home.appendingPathComponent("actionarchivecache/actions_checkout")) != nil)
        #expect(result.stdout.split(separator: "\n").filter { $0.contains("note ruby") } == ["SAND_TC note ruby skipped: /Users/runner/hostedtoolcache/Ruby cannot be made or written to, and ruby/setup-ruby looks only there"])
        #expect(result.has("SAND_TC linked tools=1 python=0 frameworks=0 actions=1 kept=0 failed=0"))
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
    @Test func theScriptCannotReachOutsideTheFolderItIsGiven() throws {
        let script = ToolCacheGuest.script
        let allowed: Set<String> = ["/usr/bin/perl", "/usr/bin/id", "/dev/null", "/bin/bash"]
        for line in script.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            // Words, not paths: PATH's value, the pattern Ruby's libraries are read with, the notes sand logs, and the
            // pattern a readlink answer is matched with.
            let prose = line.hasPrefix("PATH=") || line.hasPrefix("RUBY_LIBS=") || line.contains("say \"note ") || line.contains("/Library/Frameworks/*.framework/Versions/*)")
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
        let result = try g.run()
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
            #expect(target.hasPrefix(g.volume.path), "\(relative) -> \(target)")
        }
    }

    // MARK: What sand reads from the script

    @Test func theReportIsReadFromTheScriptsLines() {
        let report = ToolCacheGuest.Report(stdout: """
            noise from a login file
            SAND_TC note python skipped: no sudo
            SAND_TC volume mounted=diskutil waited=3s
            SAND_TC linked tools=2 python=1 frameworks=1 actions=3 kept=1 failed=0
            SAND_TC folder tools /Users/runner/hostedtoolcache
            SAND_TC folder actions /Users/runner/action archive cache
            SAND_TC appended /Users/admin/.bash_profile
            """)
        #expect(report.notes == ["python skipped: no sudo"])
        #expect(report.mounted == "mounted=diskutil waited=3s")
        #expect(report.linkedLine == "tools 2, python 1, frameworks 1, actions 3, kept 1, failed 0")
        #expect(report.toolFolder == "/Users/runner/hostedtoolcache")
        #expect(report.actionFolder == "/Users/runner/action archive cache")
        #expect(report.appended == "/Users/admin/.bash_profile")
        #expect(ToolCacheGuest.Report(stdout: "").linkedLine == nil)
    }

    @Test(arguments: [
        (Int32(3), "the volume SandToolCache is not mounted in the guest (why)"),
        (4, "the volume SandToolCache has no .sand-tool-cache file, so it is not a disk sand prepared (why)"),
        (5, "the disk was made for a newer sand (why)"),
        (6, "the guest's tool cache or action archive folder cannot be made or written to (why)"),
        (7, "the guest's bash login file cannot be written (why)"),
        (255, "SSH to the guest failed (why)"),
        (1, "the guest step ended with exit code 1 (why)"),
    ])
    func everyExitCodeHasWordsForTheWarning(code: Int32, reason: String) {
        #expect(ToolCacheGuest.reason(exitCode: code, stderr: "first\nwhy\n") == reason)
    }
}
