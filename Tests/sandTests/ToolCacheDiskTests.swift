import Darwin
import Foundation
import Synchronization
import Testing
@testable import sand

/// A Tart home whose VM folders the fake host makes and deletes, and a tool cache image beside it.
private struct ToolCacheHost {
    let tartHome: URL
    let image: String
    let lines: LogLines

    init(imageContents: String = "tool cache image") throws {
        tartHome = try TemporaryFolders.make("tart")
        let images = try TemporaryFolders.make("images")
        image = images.appendingPathComponent("tool-cache.img").path
        try Data(imageContents.utf8).write(to: URL(fileURLWithPath: image))
        lines = try LogLines()
    }

    var logger: Logger {
        Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
    }

    var disk: ToolCacheDisk {
        ToolCacheDisk(detector: GuestOSDetector(tartHome: tartHome))
    }

    func clone(_ vm: String) -> String {
        tartHome.appendingPathComponent("vms/\(vm)/\(ToolCacheDisk.cloneName)").path
    }

    func makeVMDirectory(_ vm: String, withClone: Bool = false) throws {
        let directory = tartHome.appendingPathComponent("vms/\(vm)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if withClone {
            try Data("clone".utf8).write(to: URL(fileURLWithPath: clone(vm)))
        }
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func vm(guest: String? = nil, toolCache: Config.ToolCache? = nil) -> Config.VM {
        Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard,
            guest: guest, toolCache: toolCache ?? Config.ToolCache(image: image)
        )
    }
}

private func coordinator(_ host: FakeVMHost) -> VMShutdownCoordinator {
    let logger = Logger(label: "test", minimumLevel: .critical)
    let tart = Tart(processRunner: host, logger: logger)
    return VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger)
}

private final class Calls: Sendable {
    private let count = Mutex(0)

    var value: Int {
        count.withLock { $0 }
    }

    func add() {
        count.withLock { $0 += 1 }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct ToolCacheDiskTests {
    // MARK: The clone

    @Test func theCloneLivesInTheVMsTartDirectoryWithAndWithoutTartHome() {
        let set = ToolCacheDisk(detector: GuestOSDetector(environment: ["TART_HOME": "/Volumes/vms/tart"]))
        #expect(set.clonePath(vm: "macos-od1") == "/Volumes/vms/tart/vms/macos-od1/sand-tool-cache.img")
        let unset = ToolCacheDisk(detector: GuestOSDetector(environment: [:]))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(unset.clonePath(vm: "slot") == "\(home)/.tart/vms/slot/sand-tool-cache.img")
    }

    @Test func aRelativeTartHomeGivesAnAbsoluteClonePath() {
        let disk = ToolCacheDisk(detector: GuestOSDetector(environment: ["TART_HOME": "tart"]))
        #expect(disk.clonePath(vm: "slot").hasPrefix("/"))
    }

    @Test func prepareClonesTheImageIntoTheVMDirectoryAndLogsTheSource() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")

        let clone = h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)

        #expect(clone == h.clone("slot"))
        #expect(try String(contentsOfFile: h.clone("slot"), encoding: .utf8) == "tool cache image")
        try Data("written by a job".utf8).write(to: URL(fileURLWithPath: h.clone("slot")))
        #expect(try String(contentsOfFile: h.image, encoding: .utf8) == "tool cache image")
        #expect(h.lines.count("[info] host.slot VM slot tool cache: \(h.clone("slot")) cloned from \(h.image)") == 1)
    }

    @Test func aMissingImageIsOneWarningThatTheCacheIsNotReady() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        try FileManager.default.removeItem(atPath: h.image)

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: the image \(h.image) is not ready (it does not exist yet)") == 1)
        #expect(h.lines.lines.count == 1)
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aCloneThatFailsIsOneWarningAndNeverACopy() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        chmod(h.image, 0)
        defer { chmod(h.image, 0o644) }

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.lines.count == 1)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: cannot clone \(h.image) to \(h.clone("slot")): Permission denied") == 1)
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func theReasonForAnotherVolumeOrNoCloneSupportIsSaid() {
        #expect(ToolCacheDisk.reason(EXDEV, vmsDirectory: "/t/vms") == "the image is not on the same volume as Tart's VMs in /t/vms, and sand never makes a full copy")
        #expect(ToolCacheDisk.reason(ENOTSUP, vmsDirectory: "/t/vms") == "the volume does not support copy-on-write clones, and sand never makes a full copy")
    }

    @Test func aMissingVMDirectoryIsNeverCreated() throws {
        let h = try ToolCacheHost()

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: its Tart directory \(h.tartHome.path)/vms/slot does not exist") == 1)
        #expect(!h.exists(h.tartHome.appendingPathComponent("vms/slot").path))
    }

    @Test func aTartHomeWithAColonIsOneWarningAndNoClone() throws {
        let h = try ToolCacheHost()
        let home = h.tartHome.appendingPathComponent("a:b")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: home)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(calls.value == 0)
        #expect(h.lines.count("contains ':', which Tart reads as the start of disk options; move TART_HOME") == 1)
    }

    @Test func aLinuxGuestOrAnOptOutGetsNoCloneAndNoLine() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(guest: "linux"), logger: h.logger) == nil)
        #expect(disk.prepare(vm: "slot", config: h.vm(toolCache: Config.ToolCache(image: h.image, enabled: false)), logger: h.logger) == nil)
        #expect(disk.prepare(vm: "slot", config: h.vm(toolCache: Config.ToolCache(image: nil)), logger: h.logger) == nil)
        #expect(disk.prepare(vm: "slot", config: h.vm(guest: "linux", toolCache: Config.ToolCache(image: h.image + ".missing")), logger: h.logger) == nil)
        let failing = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in EXDEV }
        #expect(failing.prepare(vm: "slot", config: h.vm(guest: "linux"), logger: h.logger) == nil)
        #expect(calls.value == 0)
        #expect(h.lines.lines.isEmpty)
    }

    @Test func aVMWhoseOwnConfigSaysLinuxGetsNoCloneAndNoLine() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        try Data(#"{"os": "linux"}"#.utf8).write(to: h.tartHome.appendingPathComponent("vms/slot/config.json"))

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(!h.exists(h.clone("slot")))
        #expect(h.lines.lines.isEmpty)
    }

    @Test func aReadOnlyImageGivesAWritableCloneAndTheImageStaysReadOnly() async throws {
        let h = try ToolCacheHost()
        chmod(h.image, 0o444)
        try h.makeVMDirectory("slot")

        let clone = try #require(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger))

        #expect(access(clone, W_OK) == 0)
        #expect(access(h.image, W_OK) != 0)

        let host = FakeVMHost(vmName: "warm", tartHome: h.tartHome)
        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: Config.ToolCache(image: h.image)).run()
        #expect(host.runArguments("warm")?.suffix(2) == ["--disk", "\(h.clone("warm")):sync=none"])
    }

    // MARK: tart run

    @Test func theDiskIsPassedAfterTheSharesWithoutSync() throws {
        let host = FakeVMHost(vmName: "slot")
        let tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
        var options = Tart.RunOptions(directoryMounts: [Tart.DirectoryMount(hostPath: "/src", name: "src", readOnly: true)], noAudio: false, noGraphics: true, noClipboard: false, nested: false)
        options.disks = ["/t/vms/slot/sand-tool-cache.img"]
        _ = try tart.run(name: "slot", options: options)
        #expect(host.runArguments("slot") == ["run", "slot", "--no-graphics", "--dir", "src:/src:ro", "--disk", "/t/vms/slot/sand-tool-cache.img:sync=none"])

        _ = try tart.run(name: "slot")
        #expect(host.runArguments("slot")?.contains("--disk") == false)
    }

    // MARK: Warm VMs

    @Test func aWarmMacOSVMBootsWithItsCloneAttached() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let seen = Mutex<String?>(nil)
        host.onStart("job.sh") { _ in
            seen.withLock { $0 = try? String(contentsOfFile: h.clone("slot"), encoding: .utf8) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: Config.ToolCache(image: h.image)).run()

        #expect(host.runArguments("slot") == ["run", "slot", "--no-graphics", "--disk", "\(h.clone("slot")):sync=none"])
        #expect(seen.withLock { $0 } == "tool cache image")
        #expect(h.lines.count("VM slot tool cache: \(h.clone("slot")) cloned from \(h.image)") == 1)
    }

    @Test func aLinuxWarmVMGetsNoCloneNoDiskAndNoWarning() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let cloned = Mutex(false)
        host.onStart("job.sh") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, guest: "linux", toolCache: Config.ToolCache(image: h.image)).run()

        #expect(host.runArguments("slot")?.contains("--disk") == false)
        #expect(!cloned.withLock { $0 })
        #expect(h.lines.count("tool cache") == 0)
    }

    @Test(arguments: [false, true])
    func aMissingImageOrAFailedCloneIsOneWarningAndANormalBoot(failClone: Bool) async throws {
        let h = try ToolCacheHost()
        if failClone {
            chmod(h.image, 0)
        } else {
            try FileManager.default.removeItem(atPath: h.image)
        }
        defer { chmod(h.image, 0o644) }
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let ran = Calls()
        host.onStart("job.sh") { _ in
            ran.add()
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        // With stopAfter 1, a run that charged a restart backoff ends run() with an error instead.
        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: Config.ToolCache(image: h.image)).run()

        #expect(ran.value == 1)
        #expect(host.runArguments("slot")?.contains("--disk") == false)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: ") == 1)
        #expect(h.lines.count("tool cache") == 1)
    }

    @Test func aLeftoverVMsOldCloneIsDeletedWithItBeforeTheNewCloneIsMade() async throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot", withClone: true)
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let seen = Mutex<String?>(nil)
        host.onStart("job.sh") { _ in
            seen.withLock { $0 = try? String(contentsOfFile: h.clone("slot"), encoding: .utf8) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: Config.ToolCache(image: h.image)).run()

        #expect(seen.withLock { $0 } == "tool cache image")
    }

    // MARK: Every teardown path removes the clone

    @Test func aWarmVMsNormalEndRemovesItsClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let cloned = Mutex(false)
        host.onStart("job.sh") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: Config.ToolCache(image: h.image)).run()

        #expect(cloned.withLock { $0 })
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aWarmVMWhoseBootFailsLosesItsClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let cloned = Mutex(false)
        host.onExec("true") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            throw sshFailure(exitCode: 255)
        }
        let runner = makeRunner(
            host: host, provisionerRun: "./job.sh",
            ssh: Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 1),
            toolCache: Config.ToolCache(image: h.image)
        )

        #expect(await earlyEndReason(runner) == .sshNotReady)
        #expect(cloned.withLock { $0 })
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aSignalShutdownRemovesTheClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        try h.makeVMDirectory("slot", withClone: true)
        let shutdown = coordinator(host)
        await shutdown.activate(name: "slot")

        await Run.stopRunners(Task {}, controls: [RunnerControl()], coordinators: [shutdown])

        #expect(!h.exists(h.clone("slot")))
    }

    @Test func theShutdownBeforeAReloadRestartRemovesTheClone() async throws {
        let h = try ToolCacheHost()
        let root = try TemporaryFolders.make("run")
        let key = root.appendingPathComponent("app.pem")
        try Data(testKeyPEM.utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: plain
                vm: { source: { type: local, name: golden }, toolCache: { image: \(h.image) } }
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyPath: \(key.path), runnerName: plain } }
            """).path)
        let host = FakeVMHost(vmName: "unused", tracksClones: true, tartHome: h.tartHome)
        let detector = GuestOSDetector(tartHome: h.tartHome)
        let setup = try await RunSetup.make(
            config: config,
            only: [],
            level: .critical,
            logSink: nil,
            processRunner: host,
            guestDetector: detector,
            stateDirectory: root.appendingPathComponent("state"),
            keys: try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: [], guest: { detector.guest(for: $0) })),
            demandSession: FakeGitHubSession(),
            logger: Logger(label: "sand", minimumLevel: .critical)
        )
        try h.makeVMDirectory("plain", withClone: true)
        await setup.coordinators[0].activate(name: "plain")

        // ServeLoop stops the setup this way before it replaces the process.
        await setup.stop(Task {})

        #expect(!h.exists(h.clone("plain")))
    }

    @Test func sandDestroyRemovesTheClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        try h.makeVMDirectory("slot", withClone: true)
        let config = Config(runners: [Config.RunnerConfig(
            name: "slot", vm: h.vm(), provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil),
            preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )])
        let logger = Logger(label: "test", minimumLevel: .critical)

        try await Destroy.destroy(
            config: config,
            validationErrors: [],
            tart: Tart(processRunner: host, logger: logger),
            stateDirectory: TemporaryFolders.path("state"),
            registrations: { FakeRegistrations(log: EventLog()) },
            logger: logger
        )

        #expect(!h.exists(h.clone("slot")))
    }

    // MARK: On-demand VMs

    @Test func anOnDemandMacOSVMBootsWithItsCloneAndItsNormalEndRemovesIt() async throws {
        let h = try ToolCacheHost()
        let f = try await OnDemandFixture(tartHome: h.tartHome, toolCache: Config.ToolCache(image: h.image))
        let vm = OnDemandFixture.vm

        try await f.startListening()
        #expect(f.host.runArguments(vm)?.suffix(2) == ["--disk", "\(h.clone(vm)):sync=none"])
        #expect(h.exists(h.clone(vm)))
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")

        #expect(!h.exists(h.clone(vm)))
    }

    @Test func anOnDemandVMStoppedAtShutdownLosesItsClone() async throws {
        let h = try ToolCacheHost()
        let f = try await OnDemandFixture(tartHome: h.tartHome, toolCache: Config.ToolCache(image: h.image))
        try await f.startListening()
        #expect(h.exists(h.clone(OnDemandFixture.vm)))

        // The scheduler's shutdown, for a signal or a reload, ends with this for every runner it tracks.
        await f.tracker.shutdownTeardown()

        #expect(!h.exists(h.clone(OnDemandFixture.vm)))
    }

    @Test func anOnDemandVMTheSchedulerBootsGetsItsCloneAndTheGuestStepAndLosesTheCloneWhenItEnds() async throws {
        let image = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img").path
        try Data("tool cache image".utf8).write(to: URL(fileURLWithPath: image))
        let types = SchedulerFixture.defaultTypes.replacingOccurrences(of: "cache: { host: CACHE }", with: "cache: { host: CACHE }\n      toolCache: { image: \(image) }")
        let f = try await SchedulerFixture(yaml: types + "\n" + SchedulerFixture.defaultGitHub)
        let vm = "macos-27-od1"
        let clone = try #require(f.host.vmDirectory(vm)).appendingPathComponent(ToolCacheDisk.cloneName).standardizedFileURL.path
        f.host.onExec("SAND_TC_ROOT") { [log = f.log] _ in
            log.append("tool cache step")
            return succeeded("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 failed=0\n")
        }
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.listen(session: 1, vm: vm)

        #expect(f.host.runArguments(vm)?.suffix(2) == ["--disk", "\(clone):sync=none"])
        #expect(FileManager.default.fileExists(atPath: clone))
        #expect(f.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
        #expect(try f.index("tart run \(vm)") < f.index("tool cache step"))
        #expect(try f.index("tool cache step") < f.index("run.sh started"))
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(vm, "busy")
        f.demand.setJobs([])
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(vm, nil)
        try await f.waitFor("the clone to go with the VM") { !FileManager.default.fileExists(atPath: clone) }
    }

    @Test func theCleanupOfARecordedVMAtStartRemovesItsClone() async throws {
        let od1 = "macos-27-od1"
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(od1)]))
        try await f.runVM(od1)
        let clone = try #require(f.host.vmDirectory(od1)).appendingPathComponent(ToolCacheDisk.cloneName)
        try Data("clone left by a killed sand".utf8).write(to: clone)
        await f.slots.addKept(od1)

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the record to go") { (try? f.recorded(od1)) == nil }
        work.cancel()
        await work.value

        #expect(!FileManager.default.fileExists(atPath: clone.path))
    }

    // MARK: sand doctor

    private func doctorLines(image: String, disk: ToolCacheDisk, guest: String = "macos") async throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        let path = try writeTempFile(contents: """
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, guest: \(guest), toolCache: { image: \(image) } }
                provisioner: { type: script, config: { run: ./job.sh } }
            """).path
        let lines = Mutex<[String]>([])
        let issues = try await Doctor.parse(["--config", path]).checkConfig(at: path, explicit: true, toolCacheDisk: disk) { line in
            lines.withLock { $0.append(line) }
        }
        return (lines.withLock { $0 }.filter { $0.contains("tool cache image") }, issues.filter { $0.message.contains("tool cache image") })
    }

    @Test func doctorSaysAnImageOnTartsVolumeCanBeCloned() async throws {
        let h = try ToolCacheHost()
        let checked = try await doctorLines(image: h.image, disk: h.disk)
        #expect(checked.lines == ["- tool cache image \(h.image): exists and can be cloned into \(h.tartHome.path)/vms"])
        #expect(checked.issues.isEmpty)
    }

    @Test func theVolumeOfAFolderNotMadeYetIsTheVolumeOfItsNearestParent() throws {
        let folder = try TemporaryFolders.make("volume")
        #expect(ToolCacheDisk.device(of: folder.path) != nil)
        #expect(ToolCacheDisk.device(of: folder.appendingPathComponent("vms/not-yet").path) == ToolCacheDisk.device(of: folder.path))
    }

    @Test func doctorSaysAMissingImageDoesNotExistYet() async throws {
        let h = try ToolCacheHost()
        try FileManager.default.removeItem(atPath: h.image)
        let checked = try await doctorLines(image: h.image, disk: h.disk)
        #expect(checked.lines == ["- tool cache image \(h.image): does not exist yet; macOS VMs boot without the tool cache until it does"])
        #expect(checked.issues.isEmpty)
    }

    @Test func doctorSaysNothingAboutAnImageOnlyALinuxVMNames() async throws {
        let h = try ToolCacheHost()
        try FileManager.default.removeItem(atPath: h.image)
        let checked = try await doctorLines(image: h.image, disk: h.disk, guest: "linux")
        #expect(checked.lines.isEmpty)
        #expect(checked.issues.isEmpty)
    }

    @Test func doctorSaysAnImageOnAnotherVolumeCannotBeClonedAndWarns() async throws {
        let h = try ToolCacheHost()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), volume: { path in
            path.hasPrefix(h.tartHome.path) ? 2 : 1
        })
        let checked = try await doctorLines(image: h.image, disk: disk)
        let line = "tool cache image \(h.image): exists, but it is not on the same volume as Tart's VMs in \(h.tartHome.path)/vms, so it cannot be cloned there"
        #expect(checked.lines == ["- \(line)"])
        #expect(checked.issues == [.init(severity: .warning, message: "\(line); macOS VMs boot without the tool cache.")])
    }
}
