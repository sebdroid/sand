import Foundation
import Synchronization
import Testing
@testable import sand

final class Box<Value: Sendable>: Sendable {
    private let value: Mutex<Value>

    init(_ value: Value) {
        self.value = Mutex(value)
    }

    var get: Value {
        value.withLock { $0 }
    }

    func set(_ new: Value) {
        value.withLock { $0 = new }
    }

    func update(_ change: (inout Value) -> Void) {
        value.withLock { change(&$0) }
    }
}

/// A host for one tool cache build: an image folder, sand's state folder, a Tart home the fake host fills, GitHub's
/// data, diskutil, and a builder guest whose detached steps answer as the real script does. A test replaces a step's
/// answer through `answers`, keyed by what the step's text holds, which gets the step's call number for that key.
final class CycleRig: Sendable {
    let image: String
    let root: URL
    let tartHome: URL
    let jobFolder: URL
    let host: FakeVMHost
    let diskutil: FakeDiskutil
    let data: GitHubToolData
    let lines: LogLines
    let free = Box<Int64>(1_000_000_000_000)
    let answers = Box<[String: FakeVMHost.ExecHandler]>([:])
    let guest: DetachedGuest
    // Every tart command the fake host ran, in order, as `tart <subcommand> <vm>`.
    let events = EventLog()
    let steps = Box<[String]>([])
    let renamings = Box<[String]>([])
    let facts: ImageFactsStore
    // The minimum macOS each download's binary declares, by the end of its file name.
    let minimums = Box<[String: String]>([
        "node-22.23.5-darwin-arm64.tar.gz": "11.0", "node-24.23.0-darwin-arm64.tar.gz": "13.5",
        "go-1.27.4-darwin-arm64.tar.gz": "13.0", "ruby-3.4.7-darwin-arm64.tar.gz": "15.0",
    ])
    let golden = Config.VMSource(type: .local, image: nil, name: "golden")
    // The UUID a Linux builder's prepare step was given, and one its finish step says instead.
    let linuxUUID = Box<String?>(nil)
    let linuxFinishUUID = Box<String?>(nil)

    var builderVM: String {
        ToolCacheBuildSpec.builderVM(image: image)
    }

    var sealerVM: String {
        ToolCacheBuildSpec.sealerVM(builder: builderVM)
    }

    // host.caches.tools, under which the built-in github's image is this rig's image.
    let toolsRoot: String

    // What makes a config's VMs take this rig's image as the github cache sand builds.
    var hostCaches: String {
        "host: { caches: { tools: \(toolsRoot) } }"
    }

    var files: ToolCacheFiles {
        ToolCacheFiles(image: image)
    }

    init(toolCache: Config.ToolCacheDefinition = .init(), imagePath: String? = nil) throws {
        toolsRoot = try TemporaryFolders.make("tool-cache").path
        let image = imagePath ?? "\(toolsRoot)/github/macos-arm64.img"
        try FileManager.default.createDirectory(atPath: (image as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        self.image = image
        root = try TemporaryFolders.make("state").appendingPathComponent("tool-cache")
        tartHome = try TemporaryFolders.make("tart")
        jobFolder = try TemporaryFolders.make("jobfolder")
        facts = ImageFactsStore(directory: try TemporaryFolders.make("images"), sandVersion: "test")
        host = FakeVMHost(vmName: "slot", tracksClones: true, tartHome: tartHome, log: events)
        diskutil = FakeDiskutil(next: host)
        data = GitHubToolData()
        data.answerDownloads()
        lines = try LogLines()
        let guestAnswers: [(String, String)] = [
            ("SAND_TCB_STEP=prepare", "SAND_TCB volume mounted=by-itself waited=3s\nSAND_TCB user admin uid=501 gid=20\nSAND_TCB macos 26.1\nSAND_TCB spotlight Indexing disabled.\n"),
            ("SAND_TCB_STEP=cleanup", ""),
            ("SAND_TCB_STEP=tool", "SAND_TCB installed Tool 1.0 4\n"),
            ("SAND_TCB_STEP=python", "SAND_TCB python 3.12.10 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.15\n"),
            ("SAND_TCB_STEP=steps", "SAND_TCB stepsreport \(Data(#"{"steps":[],"kept":[],"nodeOptions":[],"notes":[],"candidates":[]}"#.utf8).base64EncodedString())\n"),
            ("SAND_TCB_STEP=checks", ""),
            ("SAND_TCB_STEP=actions", "SAND_TCB actions repositories=2 archives=2\n"),
            ("SAND_TCB_STEP=finish", "SAND_TCB size hostedtoolcache 2000000\nSAND_TCB size Library 500000\nSAND_TCB size actionarchivecache 300000\nSAND_TCB foreign 0\nSAND_TCB used 4000000\nSAND_TCB unmounted\n"),
            ("export SAND_TOOL_CACHE_VOLUME=", ""),
        ]
        let calls = Box<[String: Int]>([:])
        guest = DetachedGuest(host: host) { [answers, linuxUUID, linuxFinishUUID] text in
            guard let (match, stdout) = guestAnswers.first(where: { text.contains($0.0) }) else {
                return succeeded()
            }
            calls.update { $0[match, default: 0] += 1 }
            if let answer = answers.get[match] {
                return try await answer(calls.get[match, default: 0])
            }
            // A Linux builder's step reports what formatting and checking its disk found.
            if text.contains("LSBLK=${SAND_TCB_LSBLK") {
                if let line = text.split(separator: "\n").first(where: { $0.hasPrefix("SAND_TCB_UUID=") }) {
                    linuxUUID.set(String(line.dropFirst("SAND_TCB_UUID=".count)))
                }
                if match == "SAND_TCB_STEP=prepare" {
                    return succeeded("SAND_TCB volume mounted=formatted disk=/dev/vdb\nSAND_TCB user admin uid=1000 gid=1000\nSAND_TCB os ubuntu 24.04\nSAND_TCB share /home/admin/.sand-tcb/share\nSAND_TCB interface enp0s1\n")
                }
                if match == "SAND_TCB_STEP=finish" {
                    return succeeded("SAND_TCB size hostedtoolcache 2000000\nSAND_TCB size actionarchivecache 300000\nSAND_TCB foreign 0\nSAND_TCB used 4000000\nSAND_TCB uuid \(linuxFinishUUID.get ?? linuxUUID.get ?? "")\nSAND_TCB unmounted\n")
                }
            }
            return succeeded(stdout)
        }
        host.onExec("shutdown -h now") { [host, answers, image] call in
            if let answer = answers.get["shutdown -h now"] {
                return try await answer(call)
            }
            let builders = [image, CycleRig.ubuntuImage(beside: image)].map { ToolCacheBuildSpec.builderVM(image: $0) }
            for vm in builders + builders.map({ ToolCacheBuildSpec.sealerVM(builder: $0) }) where host.isRunning(vm) {
                host.place(vm, running: false)
            }
            return succeeded()
        }
        spec = ToolCacheBuildSpec(.built(image, definition: toolCache))!
        definition = toolCache
        try serve(golden, macOS: "26.1")
    }

    let spec: ToolCacheBuildSpec
    let definition: Config.ToolCacheDefinition

    // The images whose macOS versions the build covers, golden at first.
    let sources = Box<[Config.VMSource]>([.init(type: .local, image: nil, name: "golden")])

    var target: ToolCacheBuildTarget {
        ToolCacheBuildTarget(spec: spec, sources: sources.get)
    }

    // A local image of that name in the rig's Tart home, whose facts give its macOS version, or none.
    @discardableResult
    func serve(_ source: Config.VMSource, macOS: String?) throws -> String {
        let folder = tartHome.appendingPathComponent("vms").appendingPathComponent(source.name ?? "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.json").path) {
            try Data("{\"os\":\"darwin\"}".utf8).writeUnsynced(to: folder.appendingPathComponent("config.json"))
        }
        let key = try #require(ImageFactsStore.key(for: source, detector: GuestOSDetector(tartHome: tartHome)))
        _ = facts.update(key) { $0.macOS = macOS; $0.sudo = macOS == nil ? nil : true }
        if !sources.get.contains(where: { $0.resolvedSource == source.resolvedSource }) {
            sources.update { $0.append(source) }
        }
        return key
    }

    // The release archive's files, as hashArchive reads them.
    static let releaseArchives = [
        "actions_checkout/a1.tar.gz": GitHubToolData.sha(Data("a1".utf8)), "actions_cache/b1.tar.gz": GitHubToolData.sha(Data("b1".utf8)),
        "github_codeql-action/c1.tar.gz": GitHubToolData.sha(Data("c1".utf8)),
    ]

    /// Steps are polled every few milliseconds rather than seconds, and a fake SSH command is never cut short by a limit
    /// in real seconds, which a loaded machine can pass: the suite's own time limit ends a test that hangs.
    func environment(limits: ToolCacheLimits = ToolCacheLimits()) -> ToolCacheBuildEnvironment {
        var limits = limits
        limits.poll = min(limits.poll, 0.002)
        limits.command = max(limits.command, 3_600)
        return ToolCacheBuildEnvironment(
            processRunner: diskutil,
            guestDetector: GuestOSDetector(tartHome: tartHome),
            http: data.http,
            attachment: .flockOnly,
            capacity: { [free] _ in free.get },
            listArchive: { _ in [] },
            hashArchive: { path in path.hasSuffix("action-versions.tar.gz") ? CycleRig.releaseArchives : [:] },
            limits: limits,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            configPath: "/etc/sand.yml",
            now: { Date(timeIntervalSince1970: 1_000_000) },
            facts: facts,
            readMinimum: { [minimums] path, _ in
                guard let minimum = minimums.get.first(where: { path.hasSuffix($0.key) })?.value else {
                    throw MachOMinimum.Failure(reason: "no binary")
                }
                return minimum
            },
            logger: Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
        )
    }

    func cycle(limits: ToolCacheLimits = ToolCacheLimits()) -> ToolCacheBuildCycle {
        ToolCacheBuildCycle(
            target: target,
            environment: environment(limits: limits),
            step: { [steps] name in steps.update { $0.append(name) } },
            renaming: { [renamings, image, files] path, inode in
                let lockExists = FileManager.default.fileExists(atPath: files.lockFile)
                renamings.update { $0.append("\(path) \(inode) lock=\(lockExists) image=\(FileManager.default.fileExists(atPath: image))") }
            }
        )
    }

    var base: Config.RunnerConfig {
        Config.RunnerConfig(
            name: "slot",
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: [Config.DirectoryMount(hostPath: jobFolder.path, name: "jobfolder", mode: .rw)],
                run: .default,
                diskSizeGb: 80,
                ssh: Config.SSH(user: "admin", password: "admin", port: 22, verify: .off),
                guest: "macos",
                toolCache: .built(image)
            ),
            provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: nil
        )
    }

    func build(limits: ToolCacheLimits = ToolCacheLimits()) async throws -> ToolCacheLock {
        let cycle = cycle(limits: limits)
        let prepared = try await cycle.prepare(previous: nil)
        return try await cycle.build(prepared, base: base, slot: "in the macOS slot of slot")
    }

    func oldImage() throws {
        try Data("old image".utf8).writeUnsynced(to: URL(fileURLWithPath: image))
        try Data("old lock".utf8).writeUnsynced(to: URL(fileURLWithPath: files.lockFile))
    }

    /// The steps the builder started, in order: each builder step by its name and plan line, and the script as script.
    var stepNames: [String] {
        guest.texts.map { text in
            guard let range = text.range(of: "SAND_TCB_STEP=") else {
                return "script"
            }
            let line = text.range(of: "SAND_TCB_LINE=").map { text[$0.upperBound...].prefix { $0 != "\n" } } ?? ""
            return String(text[range.upperBound...].prefix { $0 != "\n" } + line)
        }
    }

    var leftovers: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
        return names.filter { files.isNewImage($0) || files.isShare($0) }.sorted()
    }
}

extension CycleRig {
    static let noble = Config.VMSource(type: .local, image: nil, name: "noble")

    static func ubuntuImage(beside image: String) -> String {
        ((image as NSString).deletingLastPathComponent as NSString).appendingPathComponent(ToolCachePlatform.ubuntu("24.04").imageName)
    }

    // The github image for Ubuntu 24.04 beside this rig's macOS one.
    var ubuntuImage: String {
        Self.ubuntuImage(beside: image)
    }

    // A served Ubuntu 24.04 image, noble, whose facts say passwordless sudo works, and GitHub's arm64 toolset for it
    // with one Node version, whose Linux build it serves beside the darwin ones.
    @discardableResult
    func serveUbuntu(_ source: Config.VMSource = CycleRig.noble, os: String? = "ubuntu 24.04", sudo: Bool? = true) throws -> String {
        let folder = tartHome.appendingPathComponent("vms").appendingPathComponent(source.name ?? "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"os\":\"linux\",\"memorySize\":4294967296,\"cpuCount\":2}".utf8).writeUnsynced(to: folder.appendingPathComponent("config.json"))
        let key = try #require(ImageFactsStore.key(for: source, detector: GuestOSDetector(tartHome: tartHome)))
        _ = facts.update(key) { $0.os = os; $0.sudo = sudo }
        let raw = "https://raw.githubusercontent.com/actions/runner-images/\(GitHubToolData.commit)/images/ubuntu/toolsets"
        data.http.answer("https://api.github.com/repos/actions/runner-images/contents/images/ubuntu/toolsets?ref=\(GitHubToolData.commit)", json: [["name": "toolset-2404.json"], ["name": "toolset-2404-arm64.json"]])
        data.http.answer("\(raw)/toolset-2404-arm64.json", json: ["toolcache": [
            ["name": "Node", "url": "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", "platform": "linux", "arch": "arm64", "versions": ["24.*"]],
        ]])
        let linux = "node-24.23.0-linux-arm64.tar.gz"
        let url = "https://github.com/actions/node-versions/releases/download/24.23.0/\(linux)"
        data.http.answer("https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", json: [
            ["version": "24.23.0", "files": [GitHubToolData.manifestFile("node", "24.23.0"), ["filename": linux, "arch": "arm64", "platform": "linux", "download_url": url]]],
            ["version": "22.23.5", "files": [GitHubToolData.manifestFile("node", "22.23.5")]],
            ["version": "20.19.0", "files": [GitHubToolData.manifestFile("node", "20.19.0")]],
        ])
        data.http.answer(url, body: GitHubToolData.fileBody(linux))
        return key
    }

    var ubuntuSpec: ToolCacheBuildSpec {
        ToolCacheBuildSpec(.built(image, definition: definition), platform: .ubuntu("24.04"))!
    }

    var ubuntuTarget: ToolCacheBuildTarget {
        ToolCacheBuildTarget(spec: ubuntuSpec, sources: [Self.noble])
    }

    // A Linux VM of noble that takes github.
    var ubuntuBase: Config.RunnerConfig {
        Config.RunnerConfig(
            name: "noble",
            vm: Config.VM(
                source: Self.noble, hardware: nil, mounts: [], run: .default, diskSizeGb: 80, ssh: Config.SSH(user: "admin", password: "admin", port: 22, verify: .off),
                guest: "linux", toolCache: .built(image)
            ),
            provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )
    }

    func fail(_ match: String, exitCode: Int32, stderr: String) {
        answers.update { $0[match] = { _ in throw ProcessRunnerError.failed(exitCode: exitCode, stdout: "", stderr: stderr, command: ["ssh"]) } }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheBuildCycleTests {
    // MARK: The download line

    @Test func theDownloadLineCountsTheFilesAndTheirKnownSizes() async throws {
        let rig = try CycleRig()
        _ = try await rig.cycle().prepare(previous: nil)
        #expect(rig.lines.count("[info] host.slot tool cache build: downloading 6 files (0.0 GB and 4 not known yet), 0 already on disk") == 1)
    }

    @Test(arguments: [
        ([nil] as [Int64?], 0, "downloading 1 file (size not known yet), 0 already on disk"),
        ([nil, nil], 1, "downloading 2 files (sizes not known yet), 1 already on disk"),
        ([1_700_000_000], 0, "downloading 1 file (1.7 GB), 0 already on disk"),
        ([1_700_000_000, nil, 300_000_000], 2, "downloading 3 files (2.0 GB and 1 not known yet), 2 already on disk"),
        ([], 3, "downloading 0 files (0.0 GB), 3 already on disk"),
    ])
    func theDownloadLineShowsNoLimitAsASize(sizes: [Int64?], kept: Int, line: String) {
        #expect(ToolCacheBuildCycle.downloadLine(sizes, kept: kept) == line)
    }

    // MARK: A whole build

    @Test func aBuildClonesBootsFillsShutsDownAndRenamesTheImageIntoPlace() async throws {
        let rig = try CycleRig()

        let lock = try await rig.build()

        let vm = rig.builderVM
        #expect(rig.host.callCount("tart clone") == 1)
        let run = try #require(rig.host.runArguments(vm))
        let share = try #require(run.firstIndex(of: "--dir").map { run[$0 + 1] })
        #expect(share.hasPrefix("sand-tool-cache-build:\(rig.files.folder.path)/\(rig.files.stem).share-") && share.hasSuffix(":ro"))
        let disk = try #require(run.firstIndex(of: "--disk").map { run[$0 + 1] })
        #expect(disk.hasPrefix("\(rig.files.folder.path)/\(rig.files.stem).new-") && disk.hasSuffix(".img"))
        #expect(!run.contains { $0.contains("sync=none") || $0.contains("jobfolder") })
        #expect(rig.diskutil.calls.count == 1)

        #expect(rig.stepNames == ["prepare", "tool1", "tool2", "tool3", "tool4", "tool5", "python", "actions", "checks", "finish"])
        #expect(rig.guest.steps.map(\.id) == ["prepare", "tool-1", "tool-2", "tool-3", "tool-4", "tool-5", "python", "actions", "checks", "finish"])
        #expect(rig.host.execCommands.last?.contains("shutdown -h now") == true)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        #expect(!rig.host.isListed(vm))

        let identity = try #require(toolCacheFileIdentity(rig.image))
        #expect(lock.image.inode == identity.inode)
        #expect(ToolCacheLock.read(rig.files.lockFile) == .lock(lock))
        var info = stat()
        stat(rig.image, &info)
        #expect(info.st_mode & 0o777 == 0o444)
        #expect(rig.leftovers.isEmpty)
        #expect(rig.renamings.get.count == 1)
        #expect(rig.renamings.get.first?.hasSuffix("\(identity.inode) lock=false image=false") == true)

        #expect(lock.tools.map { "\($0.tool.rawValue) \($0.version)" } == ["node 22.23.5", "node 24.23.0", "go 1.27.4", "python 3.12.10", "ruby 3.4.7"])
        #expect(lock.tools.first { $0.tool == .ruby }?.digestChecked == true)
        #expect(lock.tools.first { $0.tool == .node }?.digestChecked == false)
        #expect(lock.actions.release?.tag == "v1.0.60")
        #expect(lock.actions.release?.digestChecked == true)
        #expect(lock.builder == .init(source: "golden", vm: vm, macOS: "26.1", user: "admin", uid: 501))
        #expect(lock.python == .init(pip: "25.1", certifi: "2025.1.31"))
        #expect(lock.writer.config == "/etc/sand.yml")
        #expect(rig.lines.count("tool cache build: builder VM \(vm) from golden in the macOS slot of slot") == 1)
        #expect(rig.lines.count("tool cache build: guest shut down cleanly; builder VM \(vm) deleted") == 1)
        #expect(!rig.events.entries.contains { $0.contains(rig.sealerVM) })
        #expect(rig.lines.count("tool cache build: done in ") == 1)
    }

    // MARK: Linux

    @Test func anUbuntuBuildFormatsTheMarkedDiskWithAFreshUUIDAndRecordsIt() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let cycle = ToolCacheBuildCycle(target: rig.ubuntuTarget, environment: rig.environment())

        let prepared = try await cycle.prepare(previous: nil)
        let lock = try await cycle.build(prepared, base: rig.ubuntuBase, slot: "in room in the host budget")

        let vm = ToolCacheBuildSpec.builderVM(image: rig.ubuntuImage)
        let run = try #require(rig.host.runArguments(vm))
        let disk = try #require(run.firstIndex(of: "--disk").map { run[$0 + 1] })
        #expect(disk.hasPrefix("\(rig.files.folder.path)/linux-arm64-ubuntu24.04.new-") && disk.hasSuffix(".img:caching=cached"))
        #expect(!run.contains("--suspendable"))
        let uuid = try #require(rig.linuxUUID.get)
        #expect(UUID(uuidString: uuid) != nil && uuid == uuid.lowercased())
        let prepare = try #require(rig.guest.texts.first { $0.hasPrefix("SAND_TCB_STEP=prepare\n") })
        let mark = try #require(prepare.split(separator: "\n").first { $0.hasPrefix("SAND_TCB_DISK_MARK=") }).dropFirst("SAND_TCB_DISK_MARK=".count)
        #expect(prepare.contains("\nSAND_TCB_DISK_BYTES=68719476736\n"))
        let image = try FileHandle(forReadingFrom: URL(fileURLWithPath: rig.ubuntuImage))
        #expect(try image.read(upToCount: 54) == Data("SAND-TOOL-CACHE-EMPTY \(mark)".utf8))
        try image.close()
        #expect(lock.uuid == uuid)
        #expect(lock.platform == "linux-arm64-ubuntu24.04")
        #expect(lock.builder.os == "ubuntu 24.04" && lock.builder.macOS == nil)
        #expect(lock.toolset == "toolset-2404-arm64.json")
        #expect(lock.majors == [] && lock.toolsets == [:])
        #expect(lock.tools.map { "\($0.tool.rawValue) \($0.version)" } == ["node 24.23.0"])
        #expect(lock.exported?.volume == "/mnt/sand-tool-cache/github")
        #expect(rig.guest.texts.allSatisfy { !$0.contains("SAND_TCB_STEP=") || $0.contains("LSBLK=${SAND_TCB_LSBLK") })
        #expect(rig.diskutil.calls.isEmpty)
        #expect(rig.lines.count("tool cache build: plan for Ubuntu 24.04 (toolset-2404-arm64.json): Node 24.23.0; action archives v1.0.60") == 1)
        #expect(lock.sizes?.volume == 4_000_000)
        #expect(rig.lines.count("tool cache build: done in ") == 1)
        #expect(rig.lines.count(": github linux-arm64-ubuntu24.04 (4.1 GB used); VMs that boot from now on get it") == 1)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
    }

    @Test func anUbuntuBuildWhoseFinishReadsAnotherUUIDFailsAndLeavesNoImage() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        rig.linuxFinishUUID.set("0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d")
        let cycle = ToolCacheBuildCycle(target: rig.ubuntuTarget, environment: rig.environment())
        let prepared = try await cycle.prepare(previous: nil)

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(prepared, base: rig.ubuntuBase, slot: "in room in the host budget")
        }

        let uuid = try #require(rig.linuxUUID.get)
        #expect(failure?.step == "finish")
        #expect(failure?.reason == "the volume's UUID reads 0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d at the end, and sand formatted it with \(uuid)")
        #expect(!FileManager.default.fileExists(atPath: rig.ubuntuImage))
        #expect(rig.leftovers.isEmpty)
    }

    // The macOS image and each Ubuntu image of a cache share its downloads folder, so a build keeps what the others
    // recorded.
    @Test func aBuildKeepsTheDownloadsOfTheCachesOtherImages() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        func names() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: rig.files.downloads.path))
        }
        _ = try await rig.build()
        let macOS = try names()
        let ubuntu = ToolCacheBuildCycle(target: rig.ubuntuTarget, environment: rig.environment())
        _ = try await ubuntu.build(try await ubuntu.prepare(previous: nil), base: rig.ubuntuBase, slot: "in room in the host budget")
        let both = try names()
        #expect(both.isSuperset(of: macOS))
        #expect(both.contains { $0.hasSuffix("-node-24.23.0-linux-arm64.tar.gz") })

        _ = try await rig.build()
        #expect(try names() == both)
    }

    // While another image of the cache downloads into the folder, a build that ends removes nothing from it.
    @Test(arguments: [true, false])
    func aBuildPrunesNothingWhileAnotherImageOfTheCacheDownloads(downloading: Bool) async throws {
        let rig = try CycleRig()
        try FileManager.default.createDirectory(at: rig.files.downloads, withIntermediateDirectories: true)
        let part = rig.files.downloads.appendingPathComponent("0123456789abcdef-python-3.13.5-linux-24.04-arm64.tar.gz.part")
        try Data("part".utf8).writeUnsynced(to: part)
        var cycle = rig.cycle()
        cycle.otherDownloads = { downloading ? nil : [] }

        _ = try await cycle.build(try await cycle.prepare(previous: nil), base: rig.base, slot: "in the macOS slot of slot")

        #expect(FileManager.default.fileExists(atPath: part.path) == downloading)
    }

    @Test func aLinuxProofThatRefusesTheDiskFailsTheBuildAndRemovesTheFile() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        rig.fail("SAND_TCB_STEP=prepare", exitCode: 22, stderr: "found 2 disks besides the one that holds /: /dev/vdb /dev/vdc; the builder takes one only when exactly one is attached")
        let cycle = ToolCacheBuildCycle(target: rig.ubuntuTarget, environment: rig.environment())
        let prepared = try await cycle.prepare(previous: nil)

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(prepared, base: rig.ubuntuBase, slot: "in room in the host budget")
        }

        #expect(failure?.step == "prepare")
        #expect(failure?.reason == "the attached disk is not provably the image sand made for this build, so the builder wrote nothing to it (found 2 disks besides the one that holds /: /dev/vdb /dev/vdc; the builder takes one only when exactly one is attached)")
        #expect(rig.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
    }

    @Test(arguments: [true, false])
    func aRenameThatFailsPutsTheOldLockFileBack(hadLock: Bool) async throws {
        let rig = try CycleRig()
        if hadLock {
            try rig.oldImage()
        }
        let image = rig.image
        // A folder that is not empty in the image's place makes rename() fail after the lock file is written.
        let cycle = ToolCacheBuildCycle(target: rig.target, environment: rig.environment(), renaming: { _, _ in
            try? FileManager.default.removeItem(atPath: image)
            try FileManager.default.createDirectory(atPath: image + "/blocker", withIntermediateDirectories: true)
        })
        let prepared = try await cycle.prepare(previous: nil)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")
        }
        #expect(failure?.step == "rename")
        if hadLock {
            #expect(try String(contentsOfFile: rig.files.lockFile, encoding: .utf8) == "old lock")
        } else {
            #expect(!FileManager.default.fileExists(atPath: rig.files.lockFile))
        }
        #expect(rig.leftovers.isEmpty)
    }

    @Test func theImagesFolderIsMadeWhenItIsMissing() async throws {
        let folder = TemporaryFolders.path("default").appendingPathComponent("tool-cache")
        let rig = try CycleRig(imagePath: folder.appendingPathComponent("macos-arm64.img").path)
        _ = try await rig.build()
        #expect(FileManager.default.fileExists(atPath: rig.image))
    }

    @Test func theSharedFolderHoldsOnlyTheDownloadsAndThePlan() async throws {
        let rig = try CycleRig(toolCache: .init(actions: .init(remove: ["github/codeql-action"])))
        let prepared = try await rig.cycle().prepare(previous: nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: prepared.share.path).sorted()
        #expect(names == ["action-versions.tar.gz", "actions.tsv", "archives.sha256", "checks.list", "files.sha256", "go-1.27.4-darwin-arm64.tar.gz", "node-22.23.5-darwin-arm64.tar.gz", "node-24.23.0-darwin-arm64.tar.gz", "plan.tsv", "python-3.12.10-darwin-arm64.tar.gz", "ruby-3.4.7-darwin-arm64.tar.gz", "share-check"])
        let planText = try String(contentsOf: prepared.share.appendingPathComponent("plan.tsv"), encoding: .utf8)
        #expect(planText.split(separator: "\n").first == "setup\tnode\t22.23.5\tnode-22.23.5-darwin-arm64.tar.gz\tNode")
        #expect(planText.split(separator: "\n").last == "ruby\tRuby\t3.4.7\truby-3.4.7-darwin-arm64.tar.gz\tRuby")
        let actions = try String(contentsOf: prepared.share.appendingPathComponent("actions.tsv"), encoding: .utf8)
        #expect(actions == "release\taction-versions.tar.gz\nremove\tgithub_codeql-action\n")
        let archives = try String(contentsOf: prepared.share.appendingPathComponent("archives.sha256"), encoding: .utf8)
        #expect(archives == "\(CycleRig.releaseArchives["actions_cache/b1.tar.gz"]!)  actions_cache/b1.tar.gz\n\(CycleRig.releaseArchives["actions_checkout/a1.tar.gz"]!)  actions_checkout/a1.tar.gz\n")
        let listed = try String(contentsOf: prepared.share.appendingPathComponent("files.sha256"), encoding: .utf8).split(separator: "\n")
        #expect(listed.map { String($0.dropFirst(66)) } == names.filter { $0 != "files.sha256" })
        let plan = try Data(contentsOf: prepared.share.appendingPathComponent("plan.tsv"))
        #expect(listed.contains("\(GitHubToolData.sha(plan))  plan.tsv"))
        var info = stat()
        stat(prepared.share.path, &info)
        #expect(info.st_mode & 0o777 == 0o700)
        rig.cycle().discard(prepared)
    }

    // sand's archive step lays the archive folder out after the script, so nothing a script writes there stays.
    @Test func aScriptRunsAfterTheToolsAndBeforeTheArchiveStepWithTheVolumesFolders() async throws {
        let rig = try CycleRig(toolCache: .init(script: "brew install something"))
        _ = try await rig.build()
        #expect(rig.stepNames.suffix(6) == ["python", "script", "prepare", "actions", "checks", "finish"])
        let script = try #require(rig.guest.texts.first { $0.contains("brew install something") })
        #expect(script.contains("export RUNNER_TOOL_CACHE="))
        #expect(script.contains("/Volumes/SandToolCache-github/hostedtoolcache"))
    }

    // The archive step checks the copied lists against sums in its own text, and nothing the script left in its process
    // group runs on into the archive step.
    @Test func theArchiveStepGetsTheListsSumsAndTheScriptsGroupIsStoppedBeforeIt() async throws {
        let rig = try CycleRig(toolCache: .init(script: "brew install something"))
        let stopsAtScript = Box<[Int32]?>(nil)
        let stopsAtActions = Box<[Int32]?>(nil)
        rig.answers.update { $0["export SAND_TOOL_CACHE_VOLUME="] = { [guest = rig.guest] _ in
            stopsAtScript.set(guest.groupStops)
            return succeeded()
        } }
        rig.answers.update { $0["SAND_TCB_STEP=actions"] = { [guest = rig.guest] _ in
            stopsAtActions.set(guest.groupStops)
            return succeeded("SAND_TCB actions repositories=2 archives=2\n")
        } }
        let cycle = rig.cycle()
        let prepared = try await cycle.prepare(previous: nil)
        let actionsSum = GitHubToolData.sha(try Data(contentsOf: prepared.share.appendingPathComponent(ToolCacheBuilderGuest.actionsList)))
        let archivesSum = GitHubToolData.sha(try Data(contentsOf: prepared.share.appendingPathComponent(ToolCacheBuilderGuest.archivesList)))
        _ = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")

        let actions = try #require(rig.guest.texts.first { $0.contains("SAND_TCB_STEP=actions") })
        #expect(actions.contains("SAND_TCB_ACTIONS_SHA=\(actionsSum)\nSAND_TCB_ARCHIVES_SHA=\(archivesSum)\n"))
        #expect(stopsAtScript.get == [])
        #expect(stopsAtActions.get == [DetachedGuest.pid])
        #expect(rig.guest.groupStops == [DetachedGuest.pid])
    }

    @Test func aRubyTheBuilderLeftOutIsSkippedInTheLockFile() async throws {
        let rig = try CycleRig()
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in succeeded(call == 5 ? "SAND_TCB skipped Ruby 3.4.7 needs Homebrew openssl@4, which this builder does not have\n" : "SAND_TCB installed Tool 1.0 4\n") } }
        let lock = try await rig.build()
        #expect(!lock.tools.contains { $0.tool == .ruby })
        #expect(lock.skipped.contains(.init(what: "Ruby 3.4.7", reason: "needs Homebrew openssl@4, which this builder does not have", minimumOS: "15.0")))
    }

    @Test func aNodeTheBuilderLeftOutIsSkippedInTheLockFile() async throws {
        let rig = try CycleRig()
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            succeeded(call == 2 ? "SAND_TCB skipped Node 24.23.0 needs libatomic.so.1, which this builder does not have\n" : "SAND_TCB installed Tool 1.0 4\n")
        } }
        let lock = try await rig.build()
        #expect(lock.tools.filter { $0.tool == .node }.map(\.version) == ["22.23.5"])
        #expect(lock.skipped.contains { $0.what == "Node 24.23.0" && $0.reason == "needs libatomic.so.1, which this builder does not have" })
    }

    @Test func aKeptRubyRecordsTheHomebrewFormulasItNeeds() async throws {
        let rig = try CycleRig()
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in succeeded(call == 5 ? "SAND_TCB needs Ruby 3.4.7 gmp libyaml openssl@4\nSAND_TCB installed Ruby 3.4.7 4\n" : "SAND_TCB installed Tool 1.0 4\n") } }
        let lock = try await rig.build()
        #expect(lock.tools.first { $0.tool == .ruby }?.homebrew == ["gmp", "libyaml", "openssl@4"])
        #expect(lock.tools.filter { $0.tool != .ruby }.allSatisfy { $0.homebrew == nil })
    }

    // MARK: Detached steps

    @Test func eachStepStartsDetachedInItsOwnProcessGroupAndIsPolledUntilItLeavesItsExitStatus() async throws {
        let rig = try CycleRig()
        let release = Latch()
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            if call == 1 {
                await release.wait()
                return succeeded("SAND_TCB installed Node 22.23.5 7\n")
            }
            return succeeded("SAND_TCB installed Tool 1.0 4\n")
        } }
        let building = Task { try await rig.build() }
        try await waitUntil("polls that find the step running") { rig.guest.polls("tool-1") >= 3 }
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        release.open()
        let lock = try await building.value

        #expect(record.stepRunning == "tool 1")
        #expect(record.stepPid == DetachedGuest.pid)
        #expect(record.stepOwnGroup == true)
        #expect(record.suspendable)
        #expect(rig.lines.count("tool cache build: installed Node 22.23.5 (7s)") == 1)
        #expect(lock.tools.first?.seconds != nil)
        #expect(!rig.host.execCommands.contains { $0.contains("SAND_TCB_STEP=") })
    }

    @Test func aStepWithoutAProcessGroupOfItsOwnMakesTheBuildNotSuspendableUntilItEnds() async throws {
        let rig = try CycleRig()
        let releases = [Latch(), Latch()]
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            if call <= releases.count {
                await releases[call - 1].wait()
            }
            return succeeded("SAND_TCB installed Tool 1.0 4\n")
        } }
        rig.answers.update { $0["SAND_TCB_STEP=prepare"] = { [guest = rig.guest] _ in
            guest.startExits(ToolCacheBuilderGuest.noGroupExit)
            return succeeded("SAND_TCB user admin uid=501 gid=20\n")
        } }
        let building = Task { try await rig.build() }
        try await waitUntil("the first tool step to be polled") { rig.guest.polls("tool-1") >= 1 }
        let first = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        rig.guest.startExits(nil)
        releases[0].open()
        try await waitUntil("the second tool step to be polled") { rig.guest.polls("tool-2") >= 1 }
        let second = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        releases[1].open()
        _ = try await building.value

        #expect(first.stepOwnGroup == false && !first.suspendable)
        #expect(second.stepOwnGroup == true && second.suspendable)
        #expect(rig.lines.count("tool cache build of github: step tool 1 did not get a process group of its own, so this build cannot be suspended until it ends") == 1)
        #expect(rig.lines.count("did not get a process group of its own") == 1)
    }

    @Test func aStepThatEndsWithoutItsExitStatusFailsTheBuild() async throws {
        let rig = try CycleRig()
        try rig.oldImage()
        rig.answers.update { $0["SAND_TCB_STEP=python"] = { [guest = rig.guest] _ in
            guest.endRunningSteps()
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.build()
        }
        #expect(failure?.step == "python")
        #expect(failure?.reason == "the step ended without leaving its exit status")
        #expect(rig.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        #expect(try String(contentsOfFile: rig.image, encoding: .utf8) == "old image")
    }

    @Test func aStepPastItsLimitFailsTheBuild() async throws {
        let rig = try CycleRig()
        let ahead = Box(Duration.zero)
        rig.answers.update { $0["SAND_TCB_STEP=actions"] = { _ in
            ahead.set(.seconds(901))
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        var environment = rig.environment()
        environment.clock = { ContinuousClock.now + ahead.get }
        let cycle = ToolCacheBuildCycle(target: rig.target, environment: environment)
        let prepared = try await cycle.prepare(previous: nil)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")
        }
        #expect(failure?.step == "actions")
        #expect(failure?.reason == "did not finish within 15m")
        #expect(rig.leftovers.isEmpty)
    }

    @Test(arguments: [(2, true), (9, false)])
    func pollsThatSSHDoesNotAnswerEndTheStepOnlyWhenTheyComeInARow(unanswered: Int, builds: Bool) async throws {
        let rig = try CycleRig()
        rig.guest.failPolls(unanswered)
        var limits = ToolCacheLimits()
        limits.pollFailures = 3
        do {
            _ = try await rig.build(limits: limits)
            #expect(builds)
        } catch let failure as ToolCacheBuildFailure {
            #expect(!builds)
            #expect(failure.step == "prepare")
            #expect(failure.reason.hasPrefix("SSH to the builder did not answer 3 polls in a row"))
        }
    }

    // Starts and reads are safe to send again, so SSH that drops on one costs no more than on a poll.
    @Test func aStartOrAReadThatSSHDoesNotAnswerIsSentAgainAndTheStepRunsOnce() async throws {
        let rig = try CycleRig()
        rig.guest.failStartsAfterTheyBegin(2)
        rig.guest.failReads(2)
        var limits = ToolCacheLimits()
        limits.pollFailures = 3
        _ = try await rig.build(limits: limits)
        #expect(rig.guest.steps.map(\.id) == ["prepare", "tool-1", "tool-2", "tool-3", "tool-4", "tool-5", "python", "actions", "checks", "finish"])
    }

    @Test func readsThatSSHDoesNotAnswerAsOftenAsPollsMayEndTheStep() async throws {
        let rig = try CycleRig()
        rig.guest.failReads(3)
        var limits = ToolCacheLimits()
        limits.pollFailures = 3
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.build(limits: limits)
        }
        #expect(failure?.step == "prepare")
        #expect(failure?.reason.hasPrefix("SSH to the builder did not answer 3 times in a row") == true)
    }

    // MARK: Downloads

    @Test func keptDownloadsAreHashedAgainAndATamperedOneIsFetchedAgain() async throws {
        let rig = try CycleRig()
        let first = try await rig.cycle().prepare(previous: nil)
        rig.cycle().discard(first)
        let node = try #require(first.verified[GitHubToolData.downloadURL("node", "24.23.0")])
        try Data("tampered".utf8).writeUnsynced(to: URL(fileURLWithPath: node.path))
        let before = rig.data.http.requests.count

        let second = try await rig.cycle().prepare(previous: nil)

        let refetched = rig.data.http.requests.dropFirst(before).compactMap(\.url?.absoluteString).filter { $0.hasPrefix("https://github.com/") }
        #expect(refetched == [GitHubToolData.downloadURL("node", "24.23.0")])
        #expect(second.verified[GitHubToolData.downloadURL("node", "24.23.0")]?.reused == false)
        #expect(second.verified[GitHubToolData.downloadURL("go", "1.27.4")]?.reused == true)
        var info = stat()
        stat(rig.files.downloads.path, &info)
        #expect(info.st_mode & 0o777 == 0o700)
        rig.cycle().discard(second)
    }

    @Test func aKeptFileIsUsedOnlyWhileItMatchesItsSidecarItsDigestAndTheLastLockFile() throws {
        let folder = try TemporaryFolders.make("downloads")
        let downloads = ToolCacheDownloads(folder: folder, fetcher: ToolCacheFetcher(http: FakeToolCacheHTTP()))
        var item = ToolCacheDownloads.Item(url: "https://github.com/actions/node-versions/releases/download/1/node.tar.gz", fileName: "node.tar.gz", digest: nil, tokenRoot: nil)
        let body = Data("node".utf8)
        try body.writeUnsynced(to: downloads.path(item))
        try Data((GitHubToolData.sha(body) + "\n").utf8).writeUnsynced(to: downloads.path(item).appendingPathExtension("sha256"))
        #expect(downloads.kept(item)?.sha256 == GitHubToolData.sha(body))
        item.previousSHA256 = String(repeating: "0", count: 64)
        #expect(downloads.kept(item) == nil)
        item.previousSHA256 = nil
        let withDigest = ToolCacheDownloads.Item(url: item.url, fileName: item.fileName, digest: String(repeating: "1", count: 64), tokenRoot: nil)
        #expect(downloads.kept(withDigest) == nil)
    }

    @Test func aDownloadWhoseDigestDiffersFailsAndLeavesNoPart() async throws {
        let rig = try CycleRig()
        rig.data.http.answer("https://github.com/ruby/ruby-builder/releases/download/ruby-3.4.7/ruby-3.4.7-darwin-arm64.tar.gz", text: "not ruby")
        do {
            _ = try await rig.cycle().prepare(previous: nil)
            Issue.record("expected a failure")
        } catch let failure as ToolCacheBuildFailure {
            #expect(failure.step == "download ruby-3.4.7-darwin-arm64.tar.gz")
            #expect(failure.reason.contains("is not the published \(GitHubToolData.rubyDigest)"))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.files.downloads.path)
        #expect(!names.contains { $0.hasSuffix(".part") || $0.contains("ruby") })
        #expect(rig.leftovers.isEmpty)
    }

    @Test func anAddedActionThatIsNotAnActionIsSkipped() async throws {
        let rig = try CycleRig(toolCache: .init(from: "none", actions: .init(add: ["acme/notes@v1"])))
        let sha = String(repeating: "f", count: 40)
        rig.data.http.answer("https://api.github.com/repos/acme/notes/commits/v1", text: sha)
        rig.data.http.answer("https://api.github.com/repos/acme/notes/tarball/\(sha)", text: "tar")
        let prepared = try await rig.cycle().prepare(previous: nil)
        #expect(prepared.plan.added.isEmpty)
        #expect(prepared.plan.skippedActions == [.init(what: "acme/notes@v1", reason: "the tarball does not hold one folder")])
        rig.cycle().discard(prepared)
    }

    @Test func freeSpaceOfAFolderNotMadeYetIsReadFromTheNearestFolderThatExists() throws {
        let made = try TemporaryFolders.make("cache")
        let reading = FakeDiskReading(freeBytes: 234_000_000_000)
        let free = ToolCacheBuildEnvironment.freeBytes(made.appendingPathComponent("tool-cache/github"), reading: reading)
        #expect(free == 234_000_000_000)
        #expect(reading.freeReads == 1)
    }

    @Test func freeSpaceIsTheFigureTheHostLimitsRead() throws {
        let made = try TemporaryFolders.make("cache")
        let limits = try #require(SystemDiskReading().freeBytes(at: made))
        let build = try #require(ToolCacheBuildEnvironment.freeBytes(made.appendingPathComponent("tool-cache/github")))
        #expect(abs(build - Int64(limits)) < 256 << 20)
    }

    @Test func tooLittleFreeSpaceStopsTheBuildBeforeAnyDownload() async throws {
        let rig = try CycleRig()
        rig.free.set(5_000_000_000)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.cycle().prepare(previous: nil)
        }
        #expect(failure?.step == "free space")
        #expect(rig.data.http.requested("https://github.com/").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.files.downloads.path))
    }

    // The estimate keeps the larger of the build's own margin and host.disk.reserve free, so one rule decides.
    @Test func aHostDiskReserveLargerThanTheBuildsMarginIsKeptFreeToo() async throws {
        let rig = try CycleRig()
        rig.free.set(20_000_000_000)
        var environment = rig.environment()
        environment.diskReserve = 5_000_000_000
        let prepared = try await ToolCacheBuildCycle(target: rig.target, environment: environment).prepare(previous: nil)
        ToolCacheBuildCycle(target: rig.target, environment: environment).discard(prepared)

        environment.diskReserve = 25_000_000_000
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await ToolCacheBuildCycle(target: rig.target, environment: environment).prepare(previous: nil)
        }
        #expect(failure?.step == "free space")
        #expect(failure?.reason == "not enough free space for \(rig.files.folder.path): 20.0 GB free, the build needs about 27.4 GB")
    }

    @Test func theBuildersPullGoesThroughTheHostDisksPullGate() async throws {
        let rig = try CycleRig()
        var environment = rig.environment()
        environment.pullGate = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes), tartHome: rig.tartHome)
        let cycle = ToolCacheBuildCycle(target: rig.target, environment: environment)
        let local = rig.base
        let base = Config.RunnerConfig(
            name: local.name,
            vm: Config.VM(
                source: .init(type: .oci, image: "ghcr.io/acme/macos:latest", name: nil), hardware: nil, mounts: [], run: .default,
                diskSizeGb: 80, ssh: local.vm.ssh, guest: "macos", toolCaches: local.vm.toolCaches, resolvedToolCaches: local.vm.resolvedToolCaches
            ),
            provisioner: local.provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )
        let prepared = try await cycle.prepare(previous: nil)

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(prepared, base: base, slot: "in the macOS slot of slot")
        }
        #expect(failure?.step == "pull")
        #expect(failure?.reason.hasPrefix("not pulling ghcr.io/acme/macos:latest yet") == true)
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.leftovers.isEmpty)
    }

    // The builder holds a macOS slot from its clone on, so it takes its base as it is on disk, whatever the base's
    // refresh says; the pull that refresh asks for is the runners' own.
    @Test func aBuilderTakesItsBaseAsItIsWithoutTheRefreshPull() async throws {
        let rig = try CycleRig()
        let source = Config.VMSource(type: .oci, image: "ghcr.io/acme/macos:latest", name: nil, refresh: "always")
        rig.host.cacheOCI(["ghcr.io/acme/macos:latest"])
        var environment = rig.environment()
        environment.imageRefresh = ImageRefreshCoordinator(sources: [source])
        let cycle = ToolCacheBuildCycle(target: rig.target, environment: environment)
        let local = rig.base
        let base = Config.RunnerConfig(
            name: local.name,
            vm: Config.VM(
                source: source, hardware: nil, mounts: [], run: .default,
                diskSizeGb: 80, ssh: local.vm.ssh, guest: "macos", toolCaches: local.vm.toolCaches, resolvedToolCaches: local.vm.resolvedToolCaches
            ),
            provisioner: local.provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )
        let prepared = try await cycle.prepare(previous: nil)
        _ = try await cycle.build(prepared, base: base, slot: "in a free macOS slot")
        #expect(rig.host.callCount("tart pull") == 0)
        #expect(rig.host.callCount("tart clone") == 1)
    }

    // MARK: Failures

    enum FailurePoint: String, CaseIterable, Sendable {
        case resolve, space, emptyImage, clone, boot, prepare, tool, python, actions, finish, shutdown
    }

    @Test(arguments: FailurePoint.allCases)
    func aFailureAtAnyStepLeavesNoBuilderNoNewImageAndTheOldImageAsItWas(point: FailurePoint) async throws {
        let rig = try CycleRig()
        try rig.oldImage()
        var limits = ToolCacheLimits()
        var expectedStep = ""
        switch point {
        case .resolve:
            rig.data.http.answer("https://api.github.com/repos/actions/runner-images/commits/main", status: 500, text: "")
            expectedStep = "resolve"
        case .space:
            rig.free.set(5_000_000_000)
            expectedStep = "free space"
        case .emptyImage:
            rig.diskutil.behaviour = .fails(exitCode: 1, stderr: "permission denied")
            expectedStep = "empty image"
        case .clone:
            rig.host.failTart("clone", times: 1)
            expectedStep = "clone"
        case .boot:
            rig.host.endTartRun(stderr: "Error: unsupported disk image") { $0.contains("--disk") }
            expectedStep = "boot"
        case .prepare:
            rig.fail("SAND_TCB_STEP=prepare", exitCode: 3, stderr: "SandToolCache did not mount")
            expectedStep = "prepare"
        case .tool:
            rig.fail("SAND_TCB_STEP=tool", exitCode: 8, stderr: "Node 22.23.5: setup.sh failed: boom")
            expectedStep = "install Node 22.23.5"
        case .python:
            rig.fail("SAND_TCB_STEP=python", exitCode: 9, stderr: "Python 3.12.10 does not run from the volume")
            expectedStep = "python"
        case .actions:
            rig.fail("SAND_TCB_STEP=actions", exitCode: 10, stderr: "cannot unpack")
            expectedStep = "actions"
        case .finish:
            rig.fail("SAND_TCB_STEP=finish", exitCode: 12, stderr: "SandToolCache would not unmount")
            expectedStep = "finish"
        case .shutdown:
            rig.answers.update { $0["shutdown -h now"] = { _ in succeeded() } }
            limits.shutdown = 0.05
            expectedStep = "shutdown"
        }
        do {
            _ = try await rig.build(limits: limits)
            Issue.record("expected the build to fail")
        } catch let failure as ToolCacheBuildFailure {
            #expect(failure.step == expectedStep)
        }
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(rig.leftovers.isEmpty)
        #expect(try String(contentsOfFile: rig.image, encoding: .utf8) == "old image")
        #expect(try String(contentsOfFile: rig.files.lockFile, encoding: .utf8) == "old lock")
    }

    @Test func aDiskutilFailureCarriesTheTemplateHint() async throws {
        let rig = try CycleRig()
        rig.diskutil.behaviour = .fails(exitCode: 1, stderr: "Operation not permitted")
        do {
            _ = try await rig.build()
        } catch let failure as ToolCacheBuildFailure {
            #expect(failure.reason == "diskutil image create failed (exit status 1: Operation not permitted)")
            #expect(failure.hint == ToolCacheImageMaker.templateCommand(rig.files, name: "github"))
        }
    }

    @Test func aGuestFailureSaysWhyInWords() async throws {
        let rig = try CycleRig()
        rig.fail("SAND_TCB_STEP=tool", exitCode: 8, stderr: "Node 22.23.5: setup.sh failed: boom")
        do {
            _ = try await rig.build()
        } catch let failure as ToolCacheBuildFailure {
            #expect(failure.reason == "an install failed (Node 22.23.5: setup.sh failed: boom)")
        }
    }

    @Test func aTartRunThatEndsWithAnErrorAfterTheShutdownFailsTheBuild() async throws {
        let rig = try CycleRig()
        try rig.oldImage()
        var environment = rig.environment()
        environment = ToolCacheBuildEnvironment(
            processRunner: FailingRunEnd(next: rig.diskutil), guestDetector: environment.guestDetector, http: environment.http, attachment: .flockOnly,
            capacity: environment.capacity, listArchive: environment.listArchive, hashArchive: environment.hashArchive, limits: environment.limits,
            sshRetryDelays: [0.01], sshWaitInterval: 0.001, facts: rig.facts,
            readMinimum: environment.readMinimum, logger: environment.logger
        )
        let cycle = ToolCacheBuildCycle(target: rig.target, environment: environment)
        let prepared = try await cycle.prepare(previous: nil)
        do {
            _ = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")
            Issue.record("expected the build to fail")
        } catch let failure as ToolCacheBuildFailure {
            #expect(failure.step == "shutdown")
            #expect(failure.reason.hasPrefix("the guest did not shut down cleanly"))
        }
        #expect(try String(contentsOfFile: rig.image, encoding: .utf8) == "old image")
        #expect(rig.leftovers.isEmpty)
    }

    // MARK: Cancel and the host's disk

    @Test func aStopInTheMiddleKeepsTheNewImageAndItsRecordAndRemovesTheRest() async throws {
        let rig = try CycleRig()
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { _ in
            reached.set(true)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let cycle = rig.cycle()
        let base = rig.base
        let prepared = try await cycle.prepare(previous: nil)
        let task = Task { try await cycle.build(prepared, base: base, slot: "in a free macOS slot") }
        try await waitUntil("the build to reach the tools") { reached.get }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(rig.leftovers == [URL(fileURLWithPath: record.newImage).lastPathComponent])
        #expect(record.stepsDone == ["prepare"])
        #expect(record.stepRunning == "tool 1")
        #expect(!FileManager.default.fileExists(atPath: rig.image))
        #expect(rig.lines.count("tool cache build: stopped part way at tool 1; \(record.newImage) and its build record stay, so the next build picks it up") == 1)
    }

    // MARK: buildTimeout

    // A clock that stands still until the test moves it from inside a step, so the build's limit passes without
    // waiting for it and a slow machine adds nothing to the times.
    private func movableClock(_ rig: CycleRig, limit: String? = nil, script: String? = nil) -> (cycle: ToolCacheBuildCycle, ahead: Box<Duration>) {
        let ahead = Box(Duration.zero)
        var environment = rig.environment()
        let start = ContinuousClock.now
        environment.clock = { start + ahead.get }
        var target = rig.target
        target = ToolCacheBuildTarget(
            spec: ToolCacheBuildSpec(.built(rig.image, definition: .init(script: script, buildTimeout: limit)))!, sources: target.sources
        )
        return (ToolCacheBuildCycle(target: target, environment: environment), ahead)
    }

    @Test func aBuildPastItsBuildTimeoutIsEndedAndRecordedWithItsLine() async throws {
        let rig = try CycleRig()
        try rig.oldImage()
        let (cycle, ahead) = movableClock(rig, limit: "10m")
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { _ in
            ahead.set(.seconds(601))
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let prepared = try await cycle.prepare(previous: nil)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")
        }
        #expect(failure?.step == "install Node 22.23.5")
        #expect(failure?.reason == "passed its 10m limit")
        #expect(rig.lines.count("[warning] host.slot tool cache build of github (macos-arm64) passed its 10m limit at install Node 22.23.5 and was ended; raise toolCaches.github.buildTimeout if the build is healthy but slow") == 1)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(rig.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        #expect(try String(contentsOfFile: rig.image, encoding: .utf8) == "old image")
    }

    // The downloads hold no place, so the limit counts only from the empty image on.
    @Test func theDownloadsBeforeThePlaceDoNotCountTowardTheLimit() async throws {
        let rig = try CycleRig()
        let (cycle, ahead) = movableClock(rig, limit: "10m")
        let prepared = try await cycle.prepare(previous: nil)
        ahead.set(.seconds(3_600))

        let lock = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")

        #expect(lock.buildTimeout == 600)
        #expect((lock.runningSeconds ?? 0) < 600)
    }

    // A build picked up from its record goes on with the running time the stopped one left.
    @Test func aPickedUpBuildCountsTheRunningTimeItsRecordLeft() async throws {
        let rig = try CycleRig()
        let (cycle, ahead) = movableClock(rig, limit: "10m")
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            guard call == 1 else {
                return succeeded("SAND_TCB installed Tool 1.0 4\n")
            }
            reached.set(true)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let prepared = try await cycle.prepare(previous: nil)
        let base = rig.base
        let first = Task { try await cycle.build(prepared, base: base, slot: "in a free macOS slot") }
        try await waitUntil("the first build at its first tool") { reached.get }
        ahead.set(.seconds(500))
        first.cancel()
        _ = try? await first.value
        let left = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(left.runningSeconds >= 500)

        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { _ in
            ahead.set(.seconds(500 + 101))
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let again = try await cycle.prepare(previous: nil)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await cycle.build(again, base: base, slot: "in a free macOS slot")
        }
        #expect(failure?.reason == "passed its 10m limit")
    }

    // The fixed 30 minute script limit is gone: a script has what is left of buildTimeout.
    @Test func aScriptHasNoLimitOfItsOwnBeyondBuildTimeout() async throws {
        let rig = try CycleRig()
        let (cycle, ahead) = movableClock(rig, limit: "3h", script: "sleep 3600")
        rig.answers.update { $0["export SAND_TOOL_CACHE_VOLUME="] = { _ in
            ahead.set(.seconds(3_600))
            return succeeded()
        } }
        let prepared = try await cycle.prepare(previous: nil)

        let lock = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")

        #expect(lock.buildTimeout == 10_800)
        #expect(rig.lines.count("tool cache build: script finished") == 1)
    }

    @Test func aGoodBuildSaysItsTimeAgainstItsLimitAndWarnsPastThreeQuarters() async throws {
        let rig = try CycleRig()
        let (cycle, ahead) = movableClock(rig, limit: "10m")
        rig.answers.update { $0["SAND_TCB_STEP=finish"] = { _ in
            ahead.set(.seconds(451))
            return succeeded("SAND_TCB size hostedtoolcache 0\nSAND_TCB size Library 0\nSAND_TCB size actionarchivecache 0\nSAND_TCB foreign 0\nSAND_TCB used 3000000\nSAND_TCB unmounted\n")
        } }
        let prepared = try await cycle.prepare(previous: nil)

        _ = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")

        #expect(rig.lines.count("tool cache build: done in 7m 31s of its 10m limit: github macos-arm64 (3.1 GB used); VMs that boot from now on get it") == 1)
        #expect(rig.lines.count("tool cache build: downloads took ") == 1)
        #expect(rig.lines.count("[warning] host.slot tool cache build of github took 7m 31s of its 10m limit; raise toolCaches.github.buildTimeout before a slower build reaches it") == 1)

        let quick = try CycleRig()
        _ = try await quick.build()
        #expect(quick.lines.count("of its 90m limit: github macos-arm64") == 1)
        #expect(quick.lines.count("raise toolCaches.github.buildTimeout before") == 0)
    }

    @Test func aFinishStepThatMeasuresNoVolumeFallsBackToItsFoldersAndSaysSo() async throws {
        let rig = try CycleRig()
        rig.answers.update { $0["SAND_TCB_STEP=finish"] = { _ in
            succeeded("SAND_TCB size hostedtoolcache 2000000\nSAND_TCB size Library 500000\nSAND_TCB size actionarchivecache 300000\nSAND_TCB foreign 0\nSAND_TCB used \nSAND_TCB unmounted\n")
        } }

        let lock = try await rig.build()

        #expect(lock.sizes?.volume == nil)
        #expect(rig.lines.count(": github macos-arm64 (2.9 GB used); VMs that boot from now on get it") == 1)
        #expect(rig.lines.lines.filter { $0.contains("[debug]") && $0.contains("tool cache build: the finish step reported no space used on the volume") }.count == 1)

        let measured = try CycleRig()
        _ = try await measured.build()
        #expect(measured.lines.count("the finish step reported no space used") == 0)
    }

    @Test func theBuilderIsStoppedWhenTheHostsDiskRunsLow() async throws {
        let rig = try CycleRig()
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { [free = rig.free] _ in
            free.set(1_000_000_000)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        var limits = ToolCacheLimits()
        limits.monitorInterval = 0.01
        do {
            _ = try await rig.build(limits: limits)
            Issue.record("expected the build to fail")
        } catch let failure as ToolCacheBuildFailure {
            #expect(failure.step == "free space")
            #expect(failure.reason.hasPrefix("the host's disk has 1.0 GB free"))
        }
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(rig.leftovers.isEmpty)
    }
}

/// A tart run that ends with an error once its VM stops, as one Tart forced off does.
private final class FailingRunEnd: ProcessRunning, @unchecked Sendable {
    let next: ProcessRunning

    init(next: ProcessRunning) {
        self.next = next
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await next.run(executable: executable, arguments: arguments, wait: wait)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        let inner = try next.start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines)
        guard executable == "tart", arguments.first == "run" else {
            return inner
        }
        return ProcessHandle(
            waitAsync: {
                _ = try await inner.waitAsync()
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "VM stopped with an error", command: ["tart", "run"])
            },
            terminate: { Task { await inner.terminate() } }
        )
    }
}
