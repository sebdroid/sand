import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct RunnerShareTests {
    private static let vm = OnDemandFixture.vm
    private static let macOS = "Darwin\narm64\n"
    private static let linux = "Linux\naarch64\n"
    private static let copied = "admin@10.0.0.2:actions-runner.tar.gz"
    private static let unpacked = "/bin/bash -lc 'tar xzf ~/actions-runner.tar.gz -C ~/actions-runner'"

    private func bothArchives() async throws -> URL {
        try await runnerArchiveCache(in: try TemporaryFolders.make("cache"), platforms: ["osx-arm64", "linux-arm64"])
    }

    private func treePath(_ cache: URL, platform: String) throws -> String {
        let tarball = try verifiedTarball(in: cache, platform: platform)
        return cache.appendingPathComponent(RunnerCache.treeName(platform: platform, version: tarball.version, digest: tarball.digest)).path
    }

    /// Runs the fixture's runner until run.sh starts, then ends the session and waits for the runner to finish.
    private func runUntilListening(_ fixture: OnDemandFixture) async throws {
        let task = await fixture.start()
        try await fixture.waitFor("run.sh") { [log = fixture.log] in log.count("run.sh started") == 1 }
        fixture.listener.end(exitCode: 0)
        await task.value
    }

    private func expectCopyAndUnpack(_ host: FakeVMHost, sourceLocation: SourceLocation = #_sourceLocation) {
        let remote = host.remoteCommands
        #expect(remote.contains(Self.copied), sourceLocation: sourceLocation)
        #expect(remote.contains(Self.unpacked), sourceLocation: sourceLocation)
        #expect(remote.last?.contains("run.sh --jitconfig") == true, sourceLocation: sourceLocation)
    }

    @Test func theCopyChangesNoCommand() async throws {
        let f = try await OnDemandFixture(cache: try await bothArchives(), runnerCache: .copy, guest: "macos")

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        #expect(f.host.remoteCommands == [
            "/bin/bash -lc 'true'",
            "/bin/bash -lc 'uname -s; uname -m'",
            "admin@10.0.0.2:actions-runner.tar.gz",
            "/bin/bash -lc 'rm -rf ~/actions-runner && mkdir ~/actions-runner'",
            "/bin/bash -lc 'tar xzf ~/actions-runner.tar.gz -C ~/actions-runner'",
            #"/bin/bash -lc 'echo "Runner extracted"'"#,
            #"/bin/bash -lc '~/actions-runner/run.sh --jitconfig '"'"'jit-config-secret'"'"''"#
        ])
    }

    @Test(arguments: ["macos", "linux"])
    func theShareIsAttachedReadOnlyOnItsOwnTagForTheTreeOnly(guest: String) async throws {
        let cache = try await bothArchives()
        let data = try TemporaryFolders.make("data")
        let f = try await OnDemandFixture(
            cache: cache,
            runnerCache: .linked,
            guest: guest,
            mounts: [.init(hostPath: data.path, name: "data", mode: .ro)],
            uname: guest == "macos" ? Self.macOS : Self.linux
        )

        try await runUntilListening(f)

        let tree = try treePath(cache, platform: guest == "macos" ? "osx-arm64" : "linux-arm64")
        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics", "--dir", "data:\(data.path):ro", "--dir", "\(tree):ro,tag=sand-actions-runner"]])
        #expect(tree != cache.path)
        let entries = try FileManager.default.subpathsOfDirectory(atPath: tree)
        #expect(entries.contains("bin/Runner.Listener"))
        #expect(!entries.contains { $0.hasSuffix(".tar.gz") || $0.hasSuffix(".sha256") })
    }

    @Test func guestCommandsAreThoseThatWorkedInTesting() {
        let environment = "PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH; umask 022; "
        let ownTag = #"S="$HOME/.sand/runner-cache"; R=~/actions-runner; if ! mount | grep -qF " on $S "; then mkdir -p "$S" || exit 4; command -v mount_virtiofs > /dev/null || { echo "mount_virtiofs: command not found" >&2; exit 127; }; if ! out=$(mount_virtiofs -r sand-actions-runner "$S" 2>&1); then case $out in *"not found"*) printf "%s\n" "$out" >&2; exit 7 ;; esac; sudo -n true 2> /dev/null || { printf "%s\n" "$out" >&2; exit 8; }; sudo -n mount_virtiofs -r sand-actions-runner "$S" || exit 6; fi; fi; "#
        let defaultTag = #"S="/Volumes/My Shared Files/sand-actions-runner"; R=~/actions-runner; i=0; while [ ! -d "$S" ] && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done; "#
        let linux = #"S="/mnt/sand-actions-runner"; R=~/actions-runner; if ! mount | grep -qF " on $S "; then sudo -n true || exit 5; sudo -n mkdir -p "$S" && sudo -n mount -t virtiofs -o ro sand-actions-runner "$S" || exit 6; fi; "#
        let links = #"head -c 1 "$S/bin/Runner.Listener" > /dev/null || exit 3; rm -rf "$R" && mkdir "$R" || exit 4; for f in "$S"/* "$S"/.[!.]*; do [ -e "$f" ] || continue; n=${f##*/}; case $n in bin|externals) continue ;; esac; if [ -d "$f" ]; then ln -s "$f" "$R/$n" || exit 4; else cp -p "$f" "$R/$n" || exit 4; fi; done; mkdir "$R/bin" || exit 4; for f in "$S/bin"/*; do [ -f "$f" ] && [ -x "$f" ] && [ -f "$f.dll" ] || continue; n=${f##*/}; for x in "" .dll .deps.json .runtimeconfig.json; do [ ! -f "$f$x" ] || cp -p "$f$x" "$R/bin/$n$x" || exit 4; done; done; for f in "$S/bin"/* "$S/bin"/.[!.]*; do [ -e "$f" ] || continue; n=${f##*/}; [ -e "$R/bin/$n" ] || [ -L "$R/bin/$n" ] || ln -s "$f" "$R/bin/$n" || exit 4; done; ln -s "$S/externals" "$R/externals" || exit 4; "#

        #expect(RunnerShare.assembleCommand(guest: .macos) == environment + ownTag + links + #"echo "Runner assembled from the share""#)
        #expect(RunnerShare.assembleCommand(guest: .macos, attachment: .defaultTag) == environment + defaultTag + links + #"echo "Runner assembled from the share after ${i}s""#)
        #expect(RunnerShare.assembleCommand(guest: .linux) == environment + linux + links + #"echo "Runner assembled from the share""#)
        for (guest, attachment) in [(GuestOS.macos, RunnerShare.Attachment.ownTag), (.macos, .defaultTag), (.linux, .ownTag)] {
            #expect(!RunnerShare.assembleCommand(guest: guest, attachment: attachment).contains("'"))
        }
    }

    // A tree in the runner's layout: the apphosts Runner.Listener and Runner.Worker, each next to a .dll of the same
    // name, and other files in bin and externals.
    private func makeShareTree() throws -> String {
        let share = try TemporaryFolders.make("share")
        let executables: Set = ["run.sh", "bin/Runner.Listener", "bin/Runner.Worker", "bin/createdump", "externals/node24/bin/node"]
        let files = [
            "run.sh", "config.sh", ".env",
            "bin/Runner.Listener", "bin/Runner.Listener.dll", "bin/Runner.Listener.deps.json", "bin/Runner.Listener.runtimeconfig.json",
            "bin/Runner.Worker", "bin/Runner.Worker.dll",
            "bin/System.Private.CoreLib.dll", "bin/createdump", "bin/.marker", "bin/sub/x",
            "externals/node24/bin/node",
        ]
        for file in files {
            let url = share.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("\(file)\n".utf8).write(to: url)
            chmod(url.path, executables.contains(file) ? 0o755 : 0o644)
        }
        return share.path
    }

    private struct ScriptRun {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func runScript(_ script: String, environment: [String: String]) throws -> ScriptRun {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        process.environment = environment
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return ScriptRun(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private func home() throws -> URL {
        let home = try TemporaryFolders.make("home")
        try #require(home.lastPathComponent.hasPrefix(TemporaryFolders.namePrefix))
        try #require(home.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        return home
    }

    private func kind(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    private func snapshot(_ root: String) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root) {
            let full = (root as NSString).appendingPathComponent(path)
            files[path] = kind(full) == S_IFREG ? try Data(contentsOf: URL(fileURLWithPath: full)) : Data()
        }
        return files
    }

    private func expectLinkedRunner(_ runner: String, share: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        for file in ["run.sh", "config.sh", ".env"] {
            #expect(kind(runner + "/" + file) == S_IFREG, "\(file)", sourceLocation: sourceLocation)
        }
        #expect(FileManager.default.isExecutableFile(atPath: runner + "/run.sh"), sourceLocation: sourceLocation)
        #expect(kind(runner + "/bin") == S_IFDIR, sourceLocation: sourceLocation)
        for file in ["Runner.Listener", "Runner.Listener.dll", "Runner.Listener.deps.json", "Runner.Listener.runtimeconfig.json", "Runner.Worker", "Runner.Worker.dll"] {
            #expect(kind(runner + "/bin/" + file) == S_IFREG, "\(file)", sourceLocation: sourceLocation)
        }
        #expect(FileManager.default.isExecutableFile(atPath: runner + "/bin/Runner.Listener"), sourceLocation: sourceLocation)
        // A stop now's pkill -x matches the process name, which is the name of the file the listener starts from. A
        // Linux process name keeps 15 bytes.
        let told = String(RunnerControl.tellCommand.split(separator: " ").last ?? "")
        #expect(kind(runner + "/bin/" + told) == S_IFREG, sourceLocation: sourceLocation)
        #expect(told.utf8.count <= 15, sourceLocation: sourceLocation)
        for file in ["System.Private.CoreLib.dll", "createdump", ".marker", "sub"] {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: runner + "/bin/" + file) == share + "/bin/" + file, sourceLocation: sourceLocation)
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: runner + "/externals") == share + "/externals", sourceLocation: sourceLocation)
    }

    // The Linux commands need sudo and are never run here; after the mount they are this same text. The second run puts
    // tools that always fail first on PATH, as a Homebrew folder in a login shell's PATH would be.
    @Test(arguments: [false, true])
    func theDefaultTagAssemblyBuildsTheTestedLayout(shadowedTools: Bool) async throws {
        let share = try makeShareTree()
        let home = try home()
        let before = try snapshot(share)
        var path = "/usr/bin:/bin"
        if shadowedTools {
            let tools = try TemporaryFolders.make("tools")
            for tool in ["cp", "ln", "head", "rm", "mkdir"] {
                let url = tools.appendingPathComponent(tool)
                try Data("#!/bin/sh\nexit 9\n".utf8).write(to: url)
                chmod(url.path, 0o755)
            }
            path = tools.path + ":" + path
        }

        let run = try runScript(RunnerShare.assembleCommand(guest: .macos, attachment: .defaultTag, sharePath: share, waitSeconds: 0), environment: ["HOME": home.path, "PATH": path])

        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout == "Runner assembled from the share after 0s\n")
        try expectLinkedRunner(home.appendingPathComponent("actions-runner").path, share: share)
        #expect(try snapshot(share) == before)
    }

    // Stand-ins for the guest's mount, mount_virtiofs and sudo, first on PATH, with the system's own folders that hold
    // mount and mount_virtiofs left off it, so the script never reaches this Mac's mounts. Each stand-in writes its
    // arguments to calls.
    private func standIns(mounted: String? = nil, mountVirtiofs: String?, sudo: String = "exit 1") throws -> URL {
        let tools = try TemporaryFolders.make("tools")
        let calls = tools.appendingPathComponent("calls").path
        var scripts = [
            "mount": mounted.map { "echo \"sand-actions-runner on \($0) (virtiofs, local, read-only)\"" } ?? "echo \"/dev/disk3s1 on / (apfs, local, read-only)\"",
            "sudo": "echo \"sudo $*\" >> \"\(calls)\"\n\(sudo)",
        ]
        if let mountVirtiofs {
            scripts["mount_virtiofs"] = "echo \"mount_virtiofs $*\" >> \"\(calls)\"\n\(mountVirtiofs)"
        }
        for (name, body) in scripts {
            let url = tools.appendingPathComponent(name)
            try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
            chmod(url.path, 0o755)
        }
        return tools
    }

    private func calls(_ tools: URL) -> [String] {
        ((try? String(contentsOf: tools.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func runOwnTag(_ tools: URL, share: String, mountPoint: String) throws -> ScriptRun {
        let path = tools.path + ":/usr/bin:/bin"
        return try runScript(
            RunnerShare.assembleCommand(guest: .macos, sharePath: mountPoint, path: path),
            environment: ["HOME": try home().path, "PATH": path, "TREE": share]
        )
    }

    @Test func theOwnTagScriptMountsTheTagReadOnlyWithoutRootAndLinksTheRunner() throws {
        let share = try makeShareTree()
        let mountPoint = TemporaryFolders.path("mount").appendingPathComponent("runner-cache").path
        let tools = try standIns(mountVirtiofs: "cp -pR \"$TREE/.\" \"$3\"")

        let path = tools.path + ":/usr/bin:/bin"
        let home = try home()
        let run = try runScript(RunnerShare.assembleCommand(guest: .macos, sharePath: mountPoint, path: path), environment: ["HOME": home.path, "PATH": path, "TREE": share])

        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout == "Runner assembled from the share\n")
        #expect(calls(tools) == ["mount_virtiofs -r sand-actions-runner \(mountPoint)"])
        try expectLinkedRunner(home.appendingPathComponent("actions-runner").path, share: mountPoint)
    }

    @Test func aMountedShareIsNotMountedAgain() throws {
        let share = try makeShareTree()
        let tools = try standIns(mounted: share, mountVirtiofs: "exit 1")

        let run = try runOwnTag(tools, share: share, mountPoint: share)

        #expect(run.status == 0, "\(run.stderr)")
        #expect(calls(tools) == [])
    }

    @Test func aTagThatIsNotAttachedExitsSeven() throws {
        let share = try makeShareTree()
        let tools = try standIns(mountVirtiofs: "echo \"mount_virtiofs: fs_tag sand-actions-runner not found\"; exit 1", sudo: "shift; exec \"$@\"")

        let mountPoint = TemporaryFolders.path("mount").path

        let run = try runOwnTag(tools, share: share, mountPoint: mountPoint)

        #expect(run.status == 7)
        #expect(run.stderr == "mount_virtiofs: fs_tag sand-actions-runner not found\n")
        #expect(calls(tools) == ["mount_virtiofs -r sand-actions-runner \(mountPoint)"])
    }

    @Test func aMountThatNeedsRootWithoutPasswordlessSudoExitsEight() throws {
        let share = try makeShareTree()
        let tools = try standIns(mountVirtiofs: "echo \"mount_virtiofs: Operation not permitted\"; exit 1")

        let run = try runOwnTag(tools, share: share, mountPoint: TemporaryFolders.path("mount").path)

        #expect(run.status == 8)
        #expect(run.stderr == "mount_virtiofs: Operation not permitted\n")
        #expect(calls(tools).map { $0.split(separator: " ").prefix(2).joined(separator: " ") } == ["mount_virtiofs -r", "sudo -n"])
    }

    @Test func aMountThatNeedsRootIsMountedWithSudo() throws {
        let share = try makeShareTree()
        let mountPoint = TemporaryFolders.path("mount").appendingPathComponent("runner-cache").path
        let tools = try standIns(mountVirtiofs: "[ -n \"$AS_ROOT\" ] || { echo \"mount_virtiofs: Operation not permitted\"; exit 1; }; cp -pR \"$TREE/.\" \"$3\"", sudo: "shift; AS_ROOT=1 exec \"$@\"")

        let run = try runOwnTag(tools, share: share, mountPoint: mountPoint)

        #expect(run.status == 0, "\(run.stderr)")
        #expect(calls(tools) == [
            "mount_virtiofs -r sand-actions-runner \(mountPoint)",
            "sudo -n true",
            "sudo -n mount_virtiofs -r sand-actions-runner \(mountPoint)",
            "mount_virtiofs -r sand-actions-runner \(mountPoint)",
        ])
    }

    @Test func aMountThatFailsAsRootExitsSix() throws {
        let share = try makeShareTree()
        let tools = try standIns(mountVirtiofs: "echo \"mount_virtiofs: Invalid argument\"; exit 1", sudo: "shift; exec \"$@\"")

        let run = try runOwnTag(tools, share: share, mountPoint: TemporaryFolders.path("mount").path)

        #expect(run.status == 6)
    }

    @Test func aGuestWithoutMountVirtiofsExits127() throws {
        let share = try makeShareTree()
        let tools = try standIns(mountVirtiofs: nil)

        let run = try runOwnTag(tools, share: share, mountPoint: TemporaryFolders.path("mount").path)

        #expect(run.status == 127)
        #expect(run.stderr == "mount_virtiofs: command not found\n")
    }

    @Test func eachExitCodeHasItsReason() {
        #expect(RunnerShare.reason(exitCode: 7, stderr: "mount_virtiofs: fs_tag sand-actions-runner not found\n") == "the guest does not see the device sand-actions-runner (mount_virtiofs: fs_tag sand-actions-runner not found)")
        #expect(RunnerShare.reason(exitCode: 8, stderr: "mount_virtiofs: Operation not permitted\n") == "mounting the runner share needs root in this guest, and it has no passwordless sudo (mount_virtiofs: Operation not permitted)")
        #expect(RunnerShare.reason(exitCode: 127, stderr: "mount_virtiofs: command not found\n") == "the guest has no mount_virtiofs (mount_virtiofs: command not found)")
        #expect(RunnerShare.reason(exitCode: 6, stderr: "") == "the guest could not mount the runner share")
    }

    @Test func theTagsComeFromIoreg() {
        let output = """
            |   |   "AppleVirtIOFSTag" = "sand-actions-runner"
            |   |   "AppleVirtIOFSTag" = "com.apple.virtio-fs.automount"
            |   |   "AppleVirtIOFSTag" = "sand-actions-runner"
            """
        #expect(RunnerShare.tags(ioregOutput: output) == ["sand-actions-runner", "com.apple.virtio-fs.automount"])
        #expect(RunnerShare.tags(ioregOutput: "") == [])
    }

    // Another VM's unpack during this VM's clone lists VMs before the clone exists; the tree stays reserved then, the
    // file is written once the clone exists, and it goes with the VM.
    @Test func aLinkedBootKeepsItsTreeThroughItsCloneAndItsFileGoesWithTheVM() async throws {
        let host = Mutex<FakeVMHost?>(nil)
        let trees = RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) {
            guard let host = host.withLock({ $0 }) else {
                return nil
            }
            return (try? await Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical)).list()).map { Set($0.map(\.name)) }
        }
        let cache = try await bothArchives()
        let f = try await OnDemandFixture(cache: cache, runnerCache: .linked, guest: "macos", trees: trees)
        host.withLock { $0 = f.host }
        let tree = (try treePath(cache, platform: "osx-arm64") as NSString).lastPathComponent
        let file = trees.directory.appendingPathComponent("\(Self.vm).json")
        let duringClone = Mutex<(inUse: Set<String>, written: Bool)?>(nil)
        f.host.onTart("clone") { _ in
            let inUse = await trees.inUse()
            duringClone.withLock { $0 = (inUse, FileManager.default.fileExists(atPath: file.path)) }
        }

        let task = await f.start()
        try await f.waitFor("run.sh") { [log = f.log] in log.count("run.sh started") == 1 }

        #expect(duringClone.withLock { $0?.inUse } == [tree])
        #expect(duringClone.withLock { $0?.written } == false)
        #expect(try JSONDecoder().decode(RunnerTreeFiles.Record.self, from: Data(contentsOf: file)).tree == tree)
        #expect(await trees.inUse() == [tree])

        f.listener.end(exitCode: 0)
        await task.value
        try await f.waitFor("the tree file to go with the VM") { !FileManager.default.fileExists(atPath: file.path) }
        #expect(f.host.callCount("tart delete") >= 1)
    }

    @Test func wrongPlatformFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), runnerCache: .linked, guest: "macos", uname: Self.linux, logSink: lines.sink)

        try await runUntilListening(f)

        #expect(!f.host.remoteCommands.contains { $0.contains("sand-actions-runner") })
        expectCopyAndUnpack(f.host)
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: the share holds the osx-arm64 runner but the guest is linux-arm64; copying the runner in instead") == 1)
    }

    @Test func anUnreadableShareFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), runnerCache: .linked, guest: "macos", logSink: lines.sink)
        f.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: 3, stdout: "", stderr: "head: /Users/admin/.sand/runner-cache/bin/Runner.Listener: No such file or directory\n", command: ["ssh"])
        }

        try await runUntilListening(f)

        let remote = f.host.remoteCommands
        let assembly = try #require(remote.firstIndex { $0.contains(RunnerShare.name) })
        #expect(assembly < (remote.firstIndex(of: Self.copied) ?? -1))
        expectCopyAndUnpack(f.host)
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: VM \(Self.vm) cannot use the runner cache (the runner share is not readable in the guest (head: /Users/admin/.sand/runner-cache/bin/Runner.Listener: No such file or directory)); copying the runner in") == 1)
    }

    @Test(arguments: [(Int32(5), "mounting the runner share needs passwordless sudo in the guest (sudo: a password is required)"), (6, "the guest could not mount the runner share (mount: unknown filesystem type 'virtiofs'.)")])
    func aRefusedLinuxMountFallsBack(exitCode: Int32, reason: String) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), runnerCache: .linked, guest: "linux", uname: Self.linux, logSink: lines.sink)
        let stderr = exitCode == 5 ? "sudo: a password is required\n" : "mount: unknown filesystem type 'virtiofs'.\n"
        f.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: exitCode, stdout: "", stderr: stderr, command: ["ssh"])
        }

        try await runUntilListening(f)

        expectCopyAndUnpack(f.host)
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: VM \(Self.vm) cannot use the runner cache (\(reason)); copying the runner in") == 1)
        #expect(!f.host.remoteCommands.contains { $0.contains("ioreg") })
    }

    @Test func anUnknownGuestFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), runnerCache: .linked, logSink: lines.sink)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        expectCopyAndUnpack(f.host)
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: sand cannot tell whether \(Self.vm) boots macOS or Linux before it starts; copying the runner in instead. Set vm.guest to use the runner cache.") == 1)
    }

    @Test func anArchiveThatDoesNotUnpackFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let cache = try verifiedRunnerCache(in: try TemporaryFolders.make("cache"))
        let f = try await OnDemandFixture(cache: cache, runnerCache: .linked, guest: "macos", logSink: lines.sink)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        expectCopyAndUnpack(f.host)
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: cannot unpack the runner archive \(cache.path)/actions-runner-osx-arm64-2.330.0.tar.gz") == 1)
    }

    @Test func aFailedAssemblyFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), runnerCache: .linked, guest: "macos", logSink: lines.sink)
        f.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: 4, stdout: "", stderr: "cp: /Users/admin/actions-runner/externals: Operation not permitted\n", command: ["ssh"])
        }

        try await runUntilListening(f)

        let remote = f.host.remoteCommands
        let assembly = try #require(remote.firstIndex(of: "/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'"))
        #expect(assembly < (remote.firstIndex(of: Self.copied) ?? -1))
        expectCopyAndUnpack(f.host)
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: VM \(Self.vm) cannot use the runner cache (putting the runner together from the share failed (cp: /Users/admin/actions-runner/externals: Operation not permitted)); copying the runner in") == 1)
    }

    @Test func anAssembledRunnerSkipsTheExtract() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let cache = try await bothArchives()
        let f = try await OnDemandFixture(cache: cache, runnerCache: .linked, guest: "macos", logSink: lines.sink)

        try await runUntilListening(f)

        #expect(f.host.remoteCommands == [
            "/bin/bash -lc 'true'",
            "/bin/bash -lc 'uname -s; uname -m'",
            "/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'",
            #"/bin/bash -lc '~/actions-runner/run.sh --jitconfig '"'"'jit-config-secret'"'"''"#
        ])
        #expect(lines.count("runner 2.330.0 shared read-only with \(Self.vm) from \(try treePath(cache, platform: "osx-arm64")) (own tag)") == 1)
        #expect(lines.count("VM \(Self.vm) runner linked from the runner cache (own tag) in ") == 1)
        #expect(lines.count("runner cache:") == 0)
    }

    @Test func aWarmRunnerWithAnAssembledRunnerSkipsTheExtract() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onExec("uname -s") { _ in succeeded(Self.macOS) }
        host.onStart("--jitconfig") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }

        try await warmRunner(host: host, cache: try await bothArchives(), share: true).run()

        #expect(host.tartRunArguments.first?.last?.hasSuffix(":ro,tag=sand-actions-runner") == true)
        #expect(Array(host.remoteCommands.suffix(2)) == [
            "/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'",
            #"/bin/bash -lc '~/actions-runner/run.sh --jitconfig '"'"'jit-config-secret'"'"''"#
        ])
        #expect(!host.remoteCommands.contains(Self.copied))
        #expect(!host.remoteCommands.contains(Self.unpacked))
    }

    @Test func aWarmRunnerWithTheKeyOffCopiesAsBefore() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onExec("uname -s") { _ in succeeded(Self.macOS) }
        host.onStart("--jitconfig") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }

        try await warmRunner(host: host, cache: try await bothArchives(), share: nil).run()

        #expect(host.tartRunArguments == [["run", "slot", "--no-graphics"]])
        #expect(Array(host.remoteCommands.suffix(6)) == [
            "/bin/bash -lc 'uname -s; uname -m'",
            "admin@10.0.0.2:actions-runner.tar.gz",
            "/bin/bash -lc 'rm -rf ~/actions-runner && mkdir ~/actions-runner'",
            "/bin/bash -lc 'tar xzf ~/actions-runner.tar.gz -C ~/actions-runner'",
            #"/bin/bash -lc 'echo "Runner extracted"'"#,
            #"/bin/bash -lc '~/actions-runner/run.sh --jitconfig '"'"'jit-config-secret'"'"''"#
        ])
    }

    private func warmRunner(host: FakeVMHost, cache: URL, share: Bool?) throws -> Runner {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: logger)
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: [],
                runnerCache: share == true ? .linked : .copy, runnerCacheFolder: cache.path,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard,
                guest: "macos"
            ),
            provisioner: .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "slot", extraLabels: nil)),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        return Runner(
            tart: tart,
            github: GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom),
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .critical,
            logSink: nil,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            guestDetector: GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        )
    }

    @Test(arguments: ["macos", "linux"])
    func userMountsAreUntouched(guest: String) async throws {
        let data = try TemporaryFolders.make("data")
        let tools = try TemporaryFolders.make("tools")
        let dataMode: Config.DirectoryMount.Mode = guest == "macos" ? .ro : .rw
        let mounts: [Config.DirectoryMount] = [.init(hostPath: data.path, name: "data", mode: dataMode), .init(hostPath: tools.path, name: "tools", mode: .ro)]
        let cache = try await bothArchives()
        let uname = guest == "macos" ? Self.macOS : Self.linux
        let off = try await OnDemandFixture(cache: cache, runnerCache: .copy, guest: guest, mounts: mounts, uname: uname)
        let on = try await OnDemandFixture(cache: cache, runnerCache: .linked, guest: guest, mounts: mounts, uname: uname)

        try await runUntilListening(off)
        try await runUntilListening(on)

        let without = try #require(off.host.tartRunArguments.first)
        let with = try #require(on.host.tartRunArguments.first)
        #expect(without == ["run", Self.vm, "--no-graphics", "--dir", guest == "macos" ? "data:\(data.path):ro" : "data:\(data.path)", "--dir", "tools:\(tools.path):ro"])
        #expect(Array(with.prefix(without.count)) == without)
        #expect(with.count == without.count + 2)
        if guest == "linux" {
            #expect(!with.contains { $0.contains("\(RunnerShare.name):") })
        }
    }

    @Test func doctorNeedsTarOnlyWithTheShareOn() throws {
        func config(share: Bool?) -> Config {
            Config(runners: [Config.RunnerConfig(
                name: "runner-1",
                vm: Config.VM(
                    source: .init(type: .local, image: nil, name: "golden"),
                    hardware: nil,
                    mounts: [],
                    runnerCache: share == true ? .linked : .copy, runnerCacheFolder: "/tmp/sand-cache",
                    run: .default,
                    diskSizeGb: nil,
                    ssh: .standard
                ),
                provisioner: .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "runner-1", extraLabels: nil)),
                preRun: nil,
                postRun: nil,
                stopAfter: 1,
                healthCheck: nil
            )])
        }

        #expect(Doctor.checkRunnerShare(config(share: true), tar: "/nonexistent/tar") == [
            .init(severity: .error, message: "vm.runnerCache: linked unpacks the runner on this Mac with /nonexistent/tar, which is missing or not executable.")
        ])
        #expect(Doctor.checkRunnerShare(config(share: false), tar: "/nonexistent/tar").isEmpty)
        #expect(Doctor.checkRunnerShare(config(share: true)).isEmpty)
    }
}
