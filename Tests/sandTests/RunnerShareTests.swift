import Foundation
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

    @Test(arguments: [nil, false])
    func keyOffChangesNoCommand(share: Bool?) async throws {
        let f = try await OnDemandFixture(cache: try await bothArchives(), share: share, guest: "macos")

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
    func theShareIsAttachedReadOnlyForTheTreeOnly(guest: String) async throws {
        let cache = try await bothArchives()
        let data = try TemporaryFolders.make("data")
        let f = try await OnDemandFixture(
            cache: cache,
            share: true,
            guest: guest,
            mounts: [.init(hostPath: data.path, name: "data", mode: guest == "macos" ? .ro : .rw)],
            uname: guest == "macos" ? Self.macOS : Self.linux
        )

        try await runUntilListening(f)

        let tree = try treePath(cache, platform: guest == "macos" ? "osx-arm64" : "linux-arm64")
        let share = guest == "macos" ? "sand-actions-runner:\(tree):ro" : "\(tree):ro,tag=sand-actions-runner"
        let user = guest == "macos" ? "data:\(data.path):ro" : "data:\(data.path)"
        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics", "--dir", user, "--dir", share]])
        #expect(tree != cache.path)
        let entries = try FileManager.default.subpathsOfDirectory(atPath: tree)
        #expect(entries.contains("bin/Runner.Listener"))
        #expect(!entries.contains { $0.hasSuffix(".tar.gz") || $0.hasSuffix(".sha256") })
    }

    @Test func linksIsTheDefaultLayout() {
        #expect(Config.Cache(hostPath: "/tmp/c", name: nil, share: true).runnerShareLayout == .links)
        #expect(Config.Cache(hostPath: "/tmp/c", name: nil, share: true, shareLayout: .mixed).runnerShareLayout == .mixed)
        #expect(Config.Cache(hostPath: "/tmp/c", name: nil, share: true, shareLayout: .copy).runnerShareLayout == .copy)
    }

    @Test func guestCommandsAreThoseThatWorkedInTesting() {
        let macOS = #"PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH; umask 022; S="/Volumes/My Shared Files/sand-actions-runner"; R=~/actions-runner; i=0; while [ ! -d "$S" ] && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done; "#
        let linux = #"PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH; umask 022; S="/mnt/sand-actions-runner"; R=~/actions-runner; if ! mount | grep -qF " on $S "; then sudo -n true || exit 5; sudo -n mkdir -p "$S" && sudo -n mount -t virtiofs -o ro sand-actions-runner "$S" || exit 6; fi; "#
        let check = #"head -c 1 "$S/bin/Runner.Listener" > /dev/null || exit 3; rm -rf "$R" && mkdir "$R" || exit 4; "#
        let top = #"for f in "$S"/* "$S"/.[!.]*; do [ -e "$f" ] || continue; n=${f##*/}; case $n in bin|externals) continue ;; esac; if [ -d "$f" ]; then ln -s "$f" "$R/$n" || exit 4; else cp -p "$f" "$R/$n" || exit 4; fi; done; "#
        let mixed = top + #"cp -pR "$S/bin" "$R/bin" && ln -s "$S/externals" "$R/externals" || exit 4; "#
        let links = top + #"mkdir "$R/bin" || exit 4; for f in "$S/bin"/*; do [ -f "$f" ] && [ -x "$f" ] && [ -f "$f.dll" ] || continue; n=${f##*/}; for x in "" .dll .deps.json .runtimeconfig.json; do [ ! -f "$f$x" ] || cp -p "$f$x" "$R/bin/$n$x" || exit 4; done; done; for f in "$S/bin"/* "$S/bin"/.[!.]*; do [ -e "$f" ] || continue; n=${f##*/}; [ -e "$R/bin/$n" ] || [ -L "$R/bin/$n" ] || ln -s "$f" "$R/bin/$n" || exit 4; done; ln -s "$S/externals" "$R/externals" || exit 4; "#

        #expect(RunnerShare.assembleCommand(guest: .macos, layout: .mixed) == macOS + check + mixed + #"echo "Runner assembled from the share (layout mixed) after ${i}s""#)
        #expect(RunnerShare.assembleCommand(guest: .linux, layout: .mixed) == linux + check + mixed + #"echo "Runner assembled from the share (layout mixed)""#)
        #expect(RunnerShare.assembleCommand(guest: .macos, layout: .copy) == macOS + check + #"cp -pRX "$S/." "$R" || exit 4; echo "Runner assembled from the share (layout copy) after ${i}s""#)
        #expect(RunnerShare.assembleCommand(guest: .linux, layout: .copy) == linux + check + #"cp -pR "$S/." "$R" || exit 4; echo "Runner assembled from the share (layout copy)""#)
        #expect(RunnerShare.assembleCommand(guest: .macos, layout: .links) == macOS + check + links + #"echo "Runner assembled from the share (layout links) after ${i}s""#)
        #expect(RunnerShare.assembleCommand(guest: .linux, layout: .links) == linux + check + links + #"echo "Runner assembled from the share (layout links)""#)
        for layout in RunnerShare.Layout.allCases {
            for guest in [GuestOS.macos, .linux] {
                #expect(!RunnerShare.assembleCommand(guest: guest, layout: layout).contains("'"))
            }
        }
    }

    // A tree in the runner's layout: the apphosts Runner.Listener and Runner.Worker, each next to a .dll of the same
    // name, other files in bin, and a file under externals that carries an extended attribute.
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
        let value = Array("from the share".utf8)
        try #require(setxattr(share.path + "/externals/node24/bin/node", Self.attribute, value, value.count, 0, 0) == 0)
        return share.path
    }

    private static let attribute = "com.example.sand-test"

    private func hasAttribute(_ path: String) -> Bool {
        getxattr(path, Self.attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    // The Linux commands need sudo and are never run here. After the mount they are this same text, except that the
    // copy layout's cp has no -X there. The second run puts tools that always fail first on PATH, as a Homebrew folder
    // in a login shell's PATH would be.
    @Test(arguments: RunnerShare.Layout.allCases, [false, true])
    func theMacOSAssemblyBuildsTheTestedLayout(layout: RunnerShare.Layout, shadowedTools: Bool) async throws {
        let share = try makeShareTree()
        let home = try TemporaryFolders.make("home")
        try #require(home.lastPathComponent.hasPrefix(TemporaryFolders.namePrefix))
        try #require(home.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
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

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", RunnerShare.assembleCommand(guest: .macos, layout: layout, sharePath: share, waitSeconds: 0)]
        process.environment = ["HOME": home.path, "PATH": path]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()

        let runner = home.appendingPathComponent("actions-runner").path
        #expect(process.terminationStatus == 0, "\(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
        #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "Runner assembled from the share (layout \(layout.rawValue)) after 0s\n")
        for file in ["run.sh", "config.sh", ".env"] {
            #expect(kind(runner + "/" + file) == S_IFREG, "\(file)")
        }
        #expect(FileManager.default.isExecutableFile(atPath: runner + "/run.sh"))
        #expect(kind(runner + "/bin") == S_IFDIR)
        let copied = ["Runner.Listener", "Runner.Listener.dll", "Runner.Listener.deps.json", "Runner.Listener.runtimeconfig.json", "Runner.Worker", "Runner.Worker.dll"]
        let rest = ["System.Private.CoreLib.dll", "createdump", ".marker", "sub"]
        for file in copied {
            #expect(kind(runner + "/bin/" + file) == S_IFREG, "\(file)")
        }
        #expect(FileManager.default.isExecutableFile(atPath: runner + "/bin/Runner.Listener"))
        // A stop now's pkill -x matches the process name, which is the name of the file the listener starts from. A
        // Linux process name keeps 15 bytes.
        let told = String(RunnerControl.tellCommand.split(separator: " ").last ?? "")
        #expect(kind(runner + "/bin/" + told) == S_IFREG)
        #expect(told.utf8.count <= 15)
        switch layout {
        case .mixed:
            for file in rest {
                #expect(kind(runner + "/bin/" + file) == (file == "sub" ? S_IFDIR : S_IFREG), "\(file)")
            }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: runner + "/externals") == share + "/externals")
        case .copy:
            for entry in try FileManager.default.subpathsOfDirectory(atPath: runner) {
                #expect(kind(runner + "/" + entry) != S_IFLNK, "\(entry)")
            }
            #expect(try snapshot(runner) == before)
            let node = runner + "/externals/node24/bin/node"
            #expect(kind(node) == S_IFREG)
            #expect(FileManager.default.isExecutableFile(atPath: node))
            #expect(hasAttribute(share + "/externals/node24/bin/node"))
            #expect(!hasAttribute(node))
        case .links:
            for file in rest {
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: runner + "/bin/" + file) == share + "/bin/" + file)
            }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: runner + "/externals") == share + "/externals")
        }
        #expect(try snapshot(share) == before)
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

    @Test func wrongPlatformFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), share: true, guest: "macos", uname: Self.linux, logSink: lines.sink)

        try await runUntilListening(f)

        #expect(!f.host.remoteCommands.contains { $0.contains("sand-actions-runner") })
        expectCopyAndUnpack(f.host)
        #expect(lines.count("vm.cache.share") == 1)
        #expect(lines.count("vm.cache.share: the share holds the osx-arm64 runner but the guest is linux-arm64; copying the runner in instead") == 1)
    }

    @Test func missingShareFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), share: true, guest: "macos", logSink: lines.sink)
        f.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: 3, stdout: "", stderr: "head: /Volumes/My Shared Files/sand-actions-runner/bin/Runner.Listener: No such file or directory\n", command: ["ssh"])
        }

        try await runUntilListening(f)

        let remote = f.host.remoteCommands
        let assembly = try #require(remote.firstIndex { $0.contains(RunnerShare.name) })
        #expect(assembly < (remote.firstIndex(of: Self.copied) ?? -1))
        expectCopyAndUnpack(f.host)
        #expect(lines.count("vm.cache.share") == 1)
        #expect(lines.count("vm.cache.share: the runner share is not readable in the guest (head: /Volumes/My Shared Files/sand-actions-runner/bin/Runner.Listener: No such file or directory); copying the runner in instead") == 1)
    }

    @Test(arguments: [(Int32(5), "mounting the runner share needs passwordless sudo in the guest (sudo: a password is required)"), (6, "the guest could not mount the runner share, because it has no virtiofs or the share is not attached (mount: unknown filesystem type 'virtiofs'.)")])
    func refusedMountFallsBack(exitCode: Int32, reason: String) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), share: true, guest: "linux", uname: Self.linux, logSink: lines.sink)
        let stderr = exitCode == 5 ? "sudo: a password is required\n" : "mount: unknown filesystem type 'virtiofs'.\n"
        f.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: exitCode, stdout: "", stderr: stderr, command: ["ssh"])
        }

        try await runUntilListening(f)

        expectCopyAndUnpack(f.host)
        #expect(lines.count("vm.cache.share") == 1)
        #expect(lines.count("vm.cache.share: \(reason); copying the runner in instead") == 1)
    }

    @Test func anUnknownGuestFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), share: true, logSink: lines.sink)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        expectCopyAndUnpack(f.host)
        #expect(lines.count("vm.cache.share") == 1)
        #expect(lines.count("vm.cache.share: sand cannot tell whether \(Self.vm) boots macOS or Linux before it starts; copying the runner in instead. Set vm.guest to use the share.") == 1)
    }

    @Test func anArchiveThatDoesNotUnpackFallsBack() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let cache = try verifiedRunnerCache(in: try TemporaryFolders.make("cache"))
        let f = try await OnDemandFixture(cache: cache, share: true, guest: "macos", logSink: lines.sink)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        expectCopyAndUnpack(f.host)
        #expect(lines.count("vm.cache.share") == 1)
        #expect(lines.count("vm.cache.share: cannot unpack the runner archive \(cache.path)/actions-runner-osx-arm64-2.330.0.tar.gz") == 1)
    }

    @Test(arguments: RunnerShare.Layout.allCases)
    func aFailedAssemblyFallsBackInEveryLayout(layout: RunnerShare.Layout) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await OnDemandFixture(cache: try await bothArchives(), share: true, shareLayout: layout, guest: "macos", logSink: lines.sink)
        f.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: 4, stdout: "", stderr: "cp: /Users/admin/actions-runner/externals: Operation not permitted\n", command: ["ssh"])
        }

        try await runUntilListening(f)

        let remote = f.host.remoteCommands
        let assembly = try #require(remote.firstIndex(of: "/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos, layout: layout))'"))
        #expect(assembly < (remote.firstIndex(of: Self.copied) ?? -1))
        expectCopyAndUnpack(f.host)
        #expect(lines.count("vm.cache.share") == 1)
        #expect(lines.count("vm.cache.share: putting the runner together from the share failed (cp: /Users/admin/actions-runner/externals: Operation not permitted); copying the runner in instead") == 1)
    }

    @Test(arguments: [nil, RunnerShare.Layout.mixed, .copy, .links])
    func anAssembledRunnerSkipsTheExtract(layout: RunnerShare.Layout?) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let cache = try await bothArchives()
        let f = try await OnDemandFixture(cache: cache, share: true, shareLayout: layout, guest: "macos", logSink: lines.sink)

        try await runUntilListening(f)

        let used = layout ?? .links
        #expect(f.host.remoteCommands == [
            "/bin/bash -lc 'true'",
            "/bin/bash -lc 'uname -s; uname -m'",
            "/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos, layout: used))'",
            #"/bin/bash -lc '~/actions-runner/run.sh --jitconfig '"'"'jit-config-secret'"'"''"#
        ])
        #expect(lines.count("runner 2.330.0 shared read-only with \(Self.vm) from \(try treePath(cache, platform: "osx-arm64")) (layout \(used.rawValue))") == 1)
        #expect(lines.count("vm.cache.share") == 0)
    }

    @Test func aWarmRunnerWithAnAssembledRunnerSkipsTheExtract() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onExec("uname -s") { _ in succeeded(Self.macOS) }
        host.onStart("--jitconfig") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }

        try await warmRunner(host: host, cache: try await bothArchives(), share: true).run()

        #expect(host.tartRunArguments.first?.last?.hasPrefix("sand-actions-runner:") == true)
        #expect(Array(host.remoteCommands.suffix(2)) == [
            "/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos, layout: .links))'",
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
                cache: Config.Cache(hostPath: cache.path, name: nil, share: share),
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

    // On a macOS guest the runner share and the user's folders are one virtiofs device, so a hard link from the
    // read-only runner into a writable folder might reach the runner's files. Nothing has shown that Tart's host side
    // refuses it, so such a VM gets no share.
    @Test(arguments: ["macos", "linux"])
    func aWritableMountKeepsTheShareOffOnlyOnMacOS(guest: String) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let data = try TemporaryFolders.make("data")
        let f = try await OnDemandFixture(
            cache: try await bothArchives(),
            share: true,
            guest: guest,
            mounts: [.init(hostPath: data.path, name: "data", mode: .rw)],
            uname: guest == "macos" ? Self.macOS : Self.linux,
            logSink: lines.sink
        )

        try await runUntilListening(f)

        let arguments = try #require(f.host.tartRunArguments.first)
        if guest == "macos" {
            #expect(arguments == ["run", Self.vm, "--no-graphics", "--dir", "data:\(data.path)"])
            expectCopyAndUnpack(f.host)
            #expect(lines.count("vm.cache.share") == 1)
            #expect(lines.count("vm.cache.share: \(Self.vm) has the writable mount \(data.path), which a macOS guest sees on the same shared device as the runner, so a job might link a runner file into it and change it; copying the runner in instead") == 1)
        } else {
            #expect(arguments.last?.hasSuffix(":ro,tag=sand-actions-runner") == true)
            #expect(!f.host.remoteCommands.contains(Self.copied))
            #expect(lines.count("vm.cache.share") == 0)
        }
    }

    @Test(arguments: ["macos", "linux"])
    func userMountsAreUntouched(guest: String) async throws {
        let data = try TemporaryFolders.make("data")
        let tools = try TemporaryFolders.make("tools")
        let dataMode: Config.DirectoryMount.Mode = guest == "macos" ? .ro : .rw
        let mounts: [Config.DirectoryMount] = [.init(hostPath: data.path, name: "data", mode: dataMode), .init(hostPath: tools.path, name: "tools", mode: .ro)]
        let cache = try await bothArchives()
        let uname = guest == "macos" ? Self.macOS : Self.linux
        let off = try await OnDemandFixture(cache: cache, share: false, guest: guest, mounts: mounts, uname: uname)
        let on = try await OnDemandFixture(cache: cache, share: true, guest: guest, mounts: mounts, uname: uname)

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
                    cache: Config.Cache(hostPath: "/tmp/sand-cache", name: nil, share: share),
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
            .init(severity: .error, message: "vm.cache.share unpacks the runner on this Mac with /nonexistent/tar, which is missing or not executable.")
        ])
        #expect(Doctor.checkRunnerShare(config(share: false), tar: "/nonexistent/tar").isEmpty)
        #expect(Doctor.checkRunnerShare(config(share: true)).isEmpty)
    }
}
