import Foundation
import Testing
@testable import sand

private let widgetSHA = "c0ffee" + String(repeating: "3", count: 34)
private let script = "make tools"
private let actionsOutput = "SAND_TCB actions repositories=2 archives=2\n"
private let finishOutput = "SAND_TCB size hostedtoolcache 2000000\nSAND_TCB size Library 500000\nSAND_TCB size actionarchivecache 300000\nSAND_TCB foreign 0\nSAND_TCB used 4000000\nSAND_TCB unmounted\n"
private let prepareOutput = "SAND_TCB macos 26.1\nSAND_TCB user admin uid=501 gid=20\n"

private func stepsReport() -> String {
    "SAND_TCB stepsreport \(Data(#"{"steps":[],"kept":[],"nodeOptions":[],"notes":[],"candidates":[]}"#.utf8).base64EncodedString())\n"
}

private func job(_ id: Int) -> QueuedJob {
    QueuedJob(
        id: id, runId: id, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci", labels: ["self-hosted", "macos-27"], runnerGroupId: nil,
        runnerGroupName: nil, createdAt: Date(timeIntervalSince1970: 1_800_000_000), htmlUrl: nil
    )
}

private let waiting = ToolCacheBuildPlacer.Demand(jobs: [job(1)], waitingForSlot: [job(1)])

/// Which builder ran as a step started.
private struct Seen: Sendable, Equatable {
    let first: Bool
    let sealer: Bool
    let firstListed: Bool
}

/// Records which builder runs as each step whose text holds match starts, then answers with stdout.
private func watch(_ rig: CycleRig, _ match: String, answer stdout: String) -> Box<[Seen]> {
    let seen = Box<[Seen]>([])
    rig.answers.update { $0[match] = { [host = rig.host, builder = rig.builderVM, sealer = rig.sealerVM] _ in
        seen.update { $0.append(Seen(first: host.isRunning(builder), sealer: host.isRunning(sealer), firstListed: host.isListed(builder))) }
        return succeeded(stdout)
    } }
    return seen
}

/// The call of the step whose text holds match runs until the gate opens; every call answers with stdout.
private func hold(_ rig: CycleRig, _ match: String, call held: Int = 1, answer stdout: String) -> (reached: Box<Bool>, gate: Box<Bool>) {
    let reached = Box(false)
    let gate = Box(false)
    rig.answers.update { $0[match] = { call in
        if call == held {
            reached.set(true)
            while !gate.get {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        return succeeded(stdout)
    } }
    return (reached, gate)
}

/// The variables sand put before the builder script in a step's text.
private func header(_ text: String) -> String {
    text.components(separatedBy: "set -u\n").first ?? ""
}

private func value(_ run: [String], _ flag: String) -> String? {
    run.firstIndex(of: flag).map { run[$0 + 1] }
}

/// The folder on the Mac of the share a builder's tart run mounted.
private func sharePath(_ run: [String]?) -> String? {
    value(run ?? [], "--dir").map { String($0.dropFirst("\(ToolCacheBuilderGuest.shareName):".count).dropLast(":ro".count)) }
}

/// A cache named widget of one setup action whose input defaults to the token.
private struct Widget {
    let rig: CycleRig
    let spec: ToolCacheBuildSpec

    init(token: String, platform: ToolCachePlatform = .macOS) async throws {
        rig = try CycleRig()
        let tokenFile = try TemporaryFolders.make("token").appendingPathComponent("dotcom")
        try Data((token + "\n").utf8).writeUnsynced(to: tokenFile)
        let definition = Config.ToolCacheDefinition(steps: [.init(uses: "widget-org/setup-widget@v2", with: ["widget-version": "2.x"])])
        rig.data.http.answer("https://api.github.com/repos/widget-org/setup-widget/commits/v2", text: widgetSHA)
        let files = ["action.yml": ActionFixtures.setupWidget, "dist/setup/index.js": "", "dist/pre/index.js": ""]
        rig.data.http.answer("https://api.github.com/repos/widget-org/setup-widget/tarball/\(widgetSHA)", body: try await ActionFixtures.tarball(files))
        spec = try #require(ToolCacheBuildSpec(Config.ToolCache(name: "widget", definition: definition, image: rig.image, dotComTokenPath: tokenFile.path), platform: platform))
    }

    var cycle: ToolCacheBuildCycle {
        var environment = rig.environment()
        environment.runner = ActionFixtures.runner()
        let sources = spec.platform == .macOS ? rig.sources.get : [CycleRig.noble]
        return ToolCacheBuildCycle(target: ToolCacheBuildTarget(spec: spec, sources: sources), environment: environment)
    }

    func inputs(_ file: String) -> [String] {
        rig.host.standardInputs.filter { $0.remote.contains("\(file).tmp") }.map { String(decoding: $0.data, as: UTF8.self) }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheSealTests {
    enum Kind: String, CaseIterable, Sendable {
        case steps
        case script
    }

    // MARK: Two builders

    @Test(arguments: Kind.allCases)
    func aCacheWithStepsOrAScriptIsSealedInAFreshBuilderThatBootsOnceTheFirstIsGone(kind: Kind) async throws {
        let token = "ghp_sealTok3n"
        var widget: Widget?
        if kind == .steps {
            widget = try await Widget(token: token)
        }
        let rig = try widget?.rig ?? CycleRig(toolCache: .init(script: script))
        let cycle = widget?.cycle ?? rig.cycle()
        let clones = Box<[[String]]>([])
        rig.host.onTart("clone") { arguments in clones.update { $0.append(arguments) } }
        let filling = kind == .steps ? watch(rig, "SAND_TCB_STEP=steps", answer: stepsReport()) : watch(rig, "export SAND_TOOL_CACHE_VOLUME=", answer: "")
        let ends = [
            watch(rig, "SAND_TCB_STEP=actions", answer: actionsOutput), watch(rig, "SAND_TCB_STEP=checks", answer: ""),
            watch(rig, "SAND_TCB_STEP=finish", answer: finishOutput),
        ]

        let prepared = try await cycle.prepare(previous: nil)
        _ = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")

        let builder = rig.builderVM
        let sealer = rig.sealerVM
        let events = rig.events.entries
        let firstRuns = try #require(events.firstIndex(of: "tart run \(builder)"))
        let firstGoes = try #require(events.lastIndex(of: "tart delete \(builder)"))
        let sealerCloned = try #require(events.firstIndex(of: "tart clone \(sealer)"))
        let sealerRuns = try #require(events.firstIndex(of: "tart run \(sealer)"))
        #expect(firstRuns < firstGoes && firstGoes < sealerCloned && sealerCloned < sealerRuns)
        #expect(events.filter { $0.hasPrefix("tart clone ") } == ["tart clone \(builder)", "tart clone \(sealer)"])
        #expect(clones.get.map { $0.dropFirst().first } == ["golden", "golden"])

        let first = try #require(rig.host.runArguments(builder))
        let second = try #require(rig.host.runArguments(sealer))
        #expect(value(second, "--disk") == value(first, "--disk"))
        let share = try #require(value(second, "--dir"))
        #expect(share != value(first, "--dir"))
        #expect(share.hasPrefix("sand-tool-cache-build:\(rig.files.folder.path)/\(rig.files.stem).share-") && share.hasSuffix(":ro"))
        #expect(second.filter { $0 == "--dir" }.count == 1)
        #expect(!second.contains("--suspendable"))

        #expect(rig.stepNames.suffix(5) == [kind == .steps ? "steps" : "script", "prepare", "actions", "checks", "finish"])
        let prepares = rig.guest.texts.filter { $0.contains("SAND_TCB_STEP=prepare") }.map(header)
        #expect(prepares.count == 2)
        #expect(prepares.first?.contains("SAND_TCB_SEAL") == false)
        #expect(prepares.last?.contains("SAND_TCB_SEAL=1\n") == true && prepares.last?.contains("SAND_TCB_PICKUP") == false)
        #expect(filling.get == [Seen(first: true, sealer: false, firstListed: true)])
        for end in ends {
            #expect(end.get == [Seen(first: false, sealer: true, firstListed: false)])
        }
        #expect(rig.lines.count("tool cache build: sealing builder VM \(sealer) from golden in a free macOS slot, with ") == 1)
        #expect(rig.lines.count("tool cache build: guest shut down cleanly; builder VM \(builder) deleted") == 1)
        #expect(rig.lines.count("tool cache build: guest shut down cleanly; builder VM \(sealer) deleted") == 1)
        #expect(!rig.host.isListed(builder) && !rig.host.isListed(sealer))
        #expect(rig.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        if let widget {
            // The token goes to the steps alone; the sealing builder gets only the scan's patterns.
            #expect(widget.inputs("token") == [token])
            #expect(widget.inputs("scan") == [ToolCacheBuildCycle.tokenPatterns(token)])
            let inputs = rig.host.standardInputs.map(\.remote)
            #expect(try #require(inputs.firstIndex { $0.contains("token.tmp") }) < (try #require(inputs.firstIndex { $0.contains("scan.tmp") })))
        }
    }

    @Test func aCacheOfToolsAndActionsKeepsOneBuilder() async throws {
        let rig = try CycleRig()
        _ = try await rig.build()
        #expect(rig.events.entries.filter { $0.hasPrefix("tart clone ") } == ["tart clone \(rig.builderVM)"])
        #expect(!rig.events.entries.contains { $0.contains(rig.sealerVM) })
        #expect(rig.guest.texts.filter { $0.contains("SAND_TCB_STEP=prepare") }.count == 1)
        #expect(!rig.guest.texts.contains { header($0).contains("SAND_TCB_SEAL") })
    }

    // MARK: What the sealing builder checks against

    // The first share stands for the first builder's copy of sand's files: the only copy sand could read back.
    @Test func theSealingBuilderChecksAgainstAShareSandWritesAgainNotTheFirstBuildersCopy() async throws {
        let rig = try CycleRig(toolCache: .init(script: script, commands: ["make": "${volume}/bin/make"]))
        let cycle = rig.cycle()
        let prepared = try await cycle.prepare(previous: nil)
        let lists = [ToolCacheBuilderGuest.actionsList, ToolCacheBuilderGuest.archivesList, ToolCacheBuilderGuest.checksList]
        let original = try Dictionary(uniqueKeysWithValues: lists.map { ($0, try Data(contentsOf: prepared.share.appendingPathComponent($0))) })
        rig.answers.update { $0["export SAND_TOOL_CACHE_VOLUME="] = { _ in
            for list in lists {
                let url = prepared.share.appendingPathComponent(list)
                try (try Data(contentsOf: url) + Data("changed\tby\tthe\tfirst\tbuilder\n".utf8)).writeUnsynced(to: url)
            }
            try Data("planted".utf8).writeUnsynced(to: prepared.share.appendingPathComponent("actions_checkout-0123.tar.gz"))
            return succeeded()
        } }
        let sealing = Box<(share: URL, names: [String], lists: [String: Data], sums: [String: String], matches: Bool, check: String?, filesSum: String)?>(nil)
        rig.answers.update { $0["SAND_TCB_STEP=actions"] = { [files = rig.files, host = rig.host, sealer = rig.sealerVM] _ in
            let record = try #require(ToolCacheBuildRecord.read(files.buildRecord))
            let share = URL(fileURLWithPath: try #require(sharePath(host.runArguments(sealer))))
            let names = try FileManager.default.contentsOfDirectory(atPath: share.path).sorted()
            let listed = try String(contentsOf: share.appendingPathComponent(ToolCacheBuilderGuest.filesList), encoding: .utf8).split(separator: "\n")
            let sums = Dictionary(uniqueKeysWithValues: listed.map { (String($0.dropFirst(66)), String($0.prefix(64))) })
            let matches = try sums.allSatisfy { GitHubToolData.sha(try Data(contentsOf: share.appendingPathComponent($0.key))) == $0.value }
            let contents = try Dictionary(uniqueKeysWithValues: lists.map { ($0, try Data(contentsOf: share.appendingPathComponent($0))) })
            let filesSum = GitHubToolData.sha(try Data(contentsOf: share.appendingPathComponent(ToolCacheBuilderGuest.filesList)))
            sealing.set((share, names, contents, sums, matches, record.shareCheck, filesSum))
            return succeeded(actionsOutput)
        } }

        _ = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")

        let seen = try #require(sealing.get)
        #expect(seen.share.standardizedFileURL != prepared.share.standardizedFileURL)
        let sealerPrepare = header(try #require(rig.guest.texts.last { $0.contains("SAND_TCB_STEP=prepare") }))
        #expect(sealerPrepare.contains("SAND_TCB_FILES_SHA=\(seen.filesSum)\n"))
        #expect(rig.guest.texts.filter { $0.contains("SAND_TCB_FILES_SHA=") }.count == 1)
        #expect(seen.names == ["action-versions.tar.gz", "actions.tsv", "archives.sha256", "candidates", "checks.list", "files.sha256", "share-check"])
        #expect(seen.lists == original)
        #expect(Set(seen.sums.keys) == Set(seen.names).subtracting([ToolCacheBuilderGuest.filesList]))
        #expect(seen.matches)
        #expect(seen.sums[ToolCacheBuilderGuest.actionsList] == GitHubToolData.sha(try #require(original[ToolCacheBuilderGuest.actionsList])))
        #expect(seen.check != prepared.shareCheck)
        let actions = try #require(rig.guest.texts.first { $0.contains("SAND_TCB_STEP=actions") })
        let actionsSum = GitHubToolData.sha(try #require(original[ToolCacheBuilderGuest.actionsList]))
        let archivesSum = GitHubToolData.sha(try #require(original[ToolCacheBuilderGuest.archivesList]))
        #expect(actions.contains("SAND_TCB_ACTIONS_SHA=\(actionsSum)\nSAND_TCB_ARCHIVES_SHA=\(archivesSum)\n"))
        #expect(!FileManager.default.fileExists(atPath: prepared.share.path))
        #expect(!FileManager.default.fileExists(atPath: seen.share.path))
    }

    // The steps' report comes from the builder they ran in, so only a plain id and an absolute path go into the share.
    @Test func theCandidatesAreThePathsTheStepsAskedForAsSandReadThem() {
        let report = ToolCacheStepReport(candidates: [
            .init(id: "c1", step: 1, kind: "env", name: "DOTNET_ROOT", value: "/Volumes/SandToolCache-widget/dotnet"),
            .init(id: "c2", step: 1, kind: "path", value: "/Volumes/SandToolCache-widget/dotnet/tools"),
            .init(id: "c3 x", step: 1, kind: "path", value: "/usr/bin"),
            .init(id: "c4\n", step: 1, kind: "path", value: "/usr/bin"),
            .init(id: "c5", step: 1, kind: "path", value: "dotnet"),
            .init(id: "c6", step: 1, kind: "other", value: "/usr/bin"),
        ])
        #expect(ToolCacheBuildCycle.candidateLines(report) == [
            "c1 \(Data("/Volumes/SandToolCache-widget/dotnet".utf8).base64EncodedString()) 0",
            "c2 \(Data("/Volumes/SandToolCache-widget/dotnet/tools".utf8).base64EncodedString()) 1",
        ])
        #expect(ToolCacheBuildCycle.candidateLines(nil).isEmpty)
    }

    // A Linux builder's steps install under the bind at GitHub's tool folder, which the sealing builder, with no bind,
    // finds on the volume.
    @Test func aLinuxCandidateUnderTheToolFolderIsCheckedOnTheVolume() {
        let report = ToolCacheStepReport(candidates: [
            .init(id: "c1", step: 1, kind: "env", name: "JAVA_HOME", value: "/opt/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64"),
            .init(id: "c2", step: 1, kind: "path", value: "/usr/local/bin"),
        ])
        let lines = ToolCacheBuildCycle.candidateLines(report) { ToolCacheSuggestions.onVolume($0, mountPoint: "/mnt/sand-tool-cache/widget", linux: true) }
        #expect(lines == [
            "c1 \(Data("/mnt/sand-tool-cache/widget/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64".utf8).base64EncodedString()) 0",
            "c2 \(Data("/usr/local/bin".utf8).base64EncodedString()) 1",
        ])
    }

    // On Ubuntu the steps install under the bind at GitHub's tool folder, so what they add there is checked by the
    // sealing builder, and suggested, as the volume's path.
    @Test func anUbuntuBuildChecksAndSuggestsWhatTheStepsAddedUnderTheToolFolderAsTheVolumes() async throws {
        let widget = try await Widget(token: "ghp_ubuntuTok3n", platform: .ubuntu("24.04"))
        let rig = widget.rig
        try rig.serveUbuntu()
        let java = "/opt/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64"
        let onVolume = "/mnt/sand-tool-cache/widget/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64"
        var step = ToolCacheStepReport.Step(number: 1, result: "success")
        step.additions = .init(path: [java + "/bin"], env: ["JAVA_HOME": java])
        let report = ToolCacheStepReport(steps: [step], candidates: [
            .init(id: "c1", step: 1, kind: "env", name: "JAVA_HOME", value: java), .init(id: "c2", step: 1, kind: "path", value: java + "/bin"),
        ])
        let encoded = try JSONEncoder().encode(report).base64EncodedString()
        let sealer = ToolCacheBuildSpec.sealerVM(builder: ToolCacheBuildSpec.builderVM(image: widget.spec.image))
        let candidates = Box<String?>(nil)
        let home = Data(onVolume.utf8).base64EncodedString()
        let bin = Data((onVolume + "/bin").utf8).base64EncodedString()
        rig.answers.update {
            $0["SAND_TCB_STEP=steps"] = { _ in succeeded("SAND_TCB stepsreport \(encoded)\n") }
            $0["SAND_TCB_STEP=checks"] = { [host = rig.host] _ in
                let share = try #require(sharePath(host.runArguments(sealer)))
                candidates.set(try String(contentsOfFile: "\(share)/\(ToolCacheBuilderGuest.candidatesList)", encoding: .utf8))
                return succeeded("SAND_TCB checked c1 1 1 \(home)\nSAND_TCB checked c2 1 1 \(bin)\nSAND_TCB exec c2 1 \(Data("java".utf8).base64EncodedString())\n")
            }
        }

        let cycle = widget.cycle
        let lock = try await cycle.build(try await cycle.prepare(previous: nil), base: rig.ubuntuBase, slot: "in room in the host budget")

        #expect(candidates.get == "c1 \(home) 0\nc2 \(bin) 1\n")
        #expect(lock.suggested == .init(env: ["JAVA_HOME": "${volume}/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64"]))
        #expect(lock.executables == [.init(step: 1, folder: "${volume}/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64/bin", names: ["java"])])
        #expect(lock.notSuggested == [])
    }

    // MARK: A stop between the builders

    @Test func aStopAfterTheFirstBuilderEndedIsPickedUpAtTheSealing() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let (reached, gate) = hold(rig, "SAND_TCB_STEP=prepare", call: 2, answer: prepareOutput)
        defer { gate.set(true) }
        let task = Task { try await rig.build() }
        try await waitUntil("the sealing builder's prepare") { reached.get }
        task.cancel()
        _ = try? await task.value
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(record.sealerVM == rig.sealerVM)
        #expect(record.stepRunning == "sealer prepare")
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(!rig.host.isListed(rig.sealerVM))
        // A first builder whose delete failed is deleted before the sealing builder boots.
        rig.host.place(rig.builderVM, running: false)
        let before = rig.events.entries.count

        _ = try await rig.build()

        let events = Array(rig.events.entries.dropFirst(before))
        #expect(events.filter { $0.hasPrefix("tart clone ") } == ["tart clone \(rig.sealerVM)"])
        #expect(try #require(events.firstIndex(of: "tart delete \(rig.builderVM)")) < (try #require(events.firstIndex(of: "tart clone \(rig.sealerVM)"))))
        #expect(rig.stepNames.filter { $0 == "script" }.count == 1)
        #expect(rig.guest.steps.filter { $0.id == "actions" }.count == 1)
        let prepare = header(try #require(rig.guest.texts.last { $0.contains("SAND_TCB_STEP=prepare") }))
        #expect(prepare.contains("SAND_TCB_PICKUP=1\n") && prepare.contains("SAND_TCB_SEAL=1\n"))
        #expect(rig.lines.count("tool cache build: picks up the build stopped part way at sealer prepare on \(record.newImage), after the builder that ran the script ended; a fresh builder seals it without running the script again") == 1)
        #expect(rig.lines.count("starts again from an empty image") == 0)
        #expect(!rig.host.isListed(rig.builderVM) && !rig.host.isListed(rig.sealerVM))
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        #expect(FileManager.default.fileExists(atPath: rig.image))
    }

    // The sealing builder boots only once the first is gone, so a first builder that cannot be deleted fails the build.
    @Test func aFirstBuilderThatCannotBeDeletedFailsTheBuildBeforeASealingBuilderIsCloned() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let failed = Box(false)
        rig.host.onTart("delete") { [host = rig.host, guest = rig.guest, builder = rig.builderVM] arguments in
            guest.endRunningSteps()
            if arguments.contains(builder), host.runCount(builder) > 0, !failed.get {
                failed.set(true)
                host.failTart("delete", times: 1)
            }
        }

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.build()
        }

        #expect(failure?.step == "shutdown")
        #expect(failure?.reason.contains("the sealing builder boots only once it is gone") == true)
        #expect(!rig.events.entries.contains("tart clone \(rig.sealerVM)"))
    }

    @Test func aLeftoverFirstBuilderThatCannotBeDeletedFailsTheSealingBeforeItsClone() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let (reached, gate) = hold(rig, "SAND_TCB_STEP=prepare", call: 2, answer: prepareOutput)
        let task = Task { try await rig.build() }
        try await waitUntil("the sealing builder's prepare") { reached.get }
        task.cancel()
        _ = try? await task.value
        gate.set(true)
        rig.host.place(rig.builderVM, running: false)
        rig.host.onTart("delete") { [host = rig.host, guest = rig.guest, builder = rig.builderVM] arguments in
            guest.endRunningSteps()
            if arguments.contains(builder) {
                host.failTart("delete", times: 1)
            }
        }
        let before = rig.events.entries.count

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.build()
        }

        #expect(failure?.step == "sealer clone")
        #expect(!rig.events.entries.dropFirst(before).contains("tart clone \(rig.sealerVM)"))
    }

    // The pick-up's own share stays until the sealing builder's prepare passes, since a damaged volume starts the build
    // again from an empty image in a first builder that mounts it.
    @Test func aPickUpWhoseSealingPrepareFindsTheVolumeDamagedStartsAgainWithItsShare() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let (reached, gate) = hold(rig, "SAND_TCB_STEP=prepare", call: 2, answer: prepareOutput)
        let task = Task { try await rig.build() }
        try await waitUntil("the sealing builder's prepare") { reached.get }
        task.cancel()
        _ = try? await task.value
        gate.set(true)
        // Each prepare finds the share its builder mounted: the pick-up's sealing builder, then the first builder and the
        // sealing builder of the build that starts again.
        let shares = Box<[Bool]>([])
        rig.answers.update { $0["SAND_TCB_STEP=prepare"] = { [host = rig.host, builder = rig.builderVM, sealer = rig.sealerVM] call in
            let mounted = sharePath(host.runArguments(call == 4 ? builder : sealer))
            shares.update { $0.append(mounted.map { FileManager.default.fileExists(atPath: $0) } ?? false) }
            return call == 3 ? ProcessResult(stdout: "", stderr: "error: invalid extent\n", exitCode: ToolCacheBuilderGuest.Exit.unverified.rawValue) : succeeded(prepareOutput)
        } }

        _ = try await rig.build()

        #expect(shares.get == [true, true, true])
        #expect(rig.lines.count("did not pass diskutil verifyVolume (error: invalid extent); the build starts again from an empty image") == 1)
        #expect(rig.stepNames.filter { $0 == "script" }.count == 2)
        #expect(FileManager.default.fileExists(atPath: rig.image))
        #expect(rig.leftovers.isEmpty)
    }

    /// The first clone of the sealing builder fails, or its first run ends at once.
    private func failSealer(_ rig: CycleRig, at subcommand: String, always: Bool = false) {
        let failed = Box(false)
        let first: @Sendable ([String]) -> Bool = { [sealer = rig.sealerVM] arguments in
            guard arguments.contains(sealer), always || !failed.get else {
                return false
            }
            failed.set(true)
            return true
        }
        if subcommand == "run" {
            rig.host.endTartRun(stderr: "The virtual machine failed to start", when: first)
        } else {
            rig.host.onTart(subcommand) { [host = rig.host] arguments in
                if first(arguments) {
                    host.failTart(subcommand, times: 1)
                }
            }
        }
    }

    @Test(arguments: ["clone", "run"])
    func aSealingBuilderThatDoesNotStartKeepsTheBuildAndTheNextTrySealsIt(at subcommand: String) async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        failSealer(rig, at: subcommand)

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.build()
        }

        #expect(failure?.step == (subcommand == "clone" ? "sealer clone" : "sealer boot"))
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(record.sealerVM == rig.sealerVM)
        #expect(record.sealImage != nil && record.sealImage == ToolCacheDisk.stamp(of: record.newImage))
        #expect(rig.lines.count("[info] host.slot tool cache build: \(record.newImage) and its build record stay, so the next try seals it in a fresh builder without running the script again") == 1)

        _ = try await rig.build()

        #expect(rig.stepNames.filter { $0 == "script" }.count == 1)
        #expect(rig.lines.count("a fresh builder seals it without running the script again") == 1)
        #expect(ToolCacheBuildRecord.read(rig.files.buildRecord) == nil)
        #expect(FileManager.default.fileExists(atPath: rig.image))
    }

    @Test func aKeptBuildWhoseImageChangedSinceStartsAgainFromAnEmptyImage() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        failSealer(rig, at: "clone")
        _ = try? await rig.build()
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        let handle = try #require(FileHandle(forWritingAtPath: record.newImage))
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()

        _ = try await rig.build()

        #expect(rig.lines.count("starts again from an empty image: its image changed after its sealing builder did not start") == 1)
        #expect(rig.stepNames.filter { $0 == "script" }.count == 2)
        #expect(ToolCacheBuildRecord.read(rig.files.buildRecord) == nil)
    }

    @Test func aSealingFailureThatParksTheCacheRemovesTheKeptBuild() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        failSealer(rig, at: "clone", always: true)
        let builds = ToolCacheBuilds(targets: [rig.target], environment: rig.environment(), root: rig.root, status: ToolCacheBuildStatus(), mode: .prepare)
        await builds.cleanForPrepare()
        var kept: ToolCacheBuildRecord?
        for _ in 0..<ToolCacheAttempt.parkAfter {
            kept = ToolCacheBuildRecord.read(rig.files.buildRecord) ?? kept
            #expect(await builds.prepareNow(rig.image) == .ready)
            let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
            await builds.build(claim, base: rig.base, slot: "in a free macOS slot")
        }

        let attempt = try #require(ToolCacheAttempt.read(rig.directory))
        #expect(attempt.parked && attempt.step == "sealer clone")
        let newImage = try #require(kept?.newImage)
        #expect(rig.stepNames.filter { $0 == "script" }.count == 1)
        #expect(ToolCacheBuildRecord.read(rig.files.buildRecord) == nil)
        #expect(!FileManager.default.fileExists(atPath: newImage))
        #expect(rig.leftovers.isEmpty)
        #expect(rig.lines.count("\(newImage) and its build record are removed, since sand tries this build again only once GitHub's list or the config changes, and then from an empty image") == 1)
    }

    // A stop of a build past its first builder, for warm runners or at Apple's limit, leaves only the sealing to do.
    @Test func aBuildPastItsFirstBuilderIsSaidToBePickedUpRatherThanStartedAgain() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let builds = ToolCacheBuilds(targets: [rig.target], environment: SuspendBuild(rig).environment(), root: rig.root)
        #expect(await builds.startsAgain("github") == rig.spec.halfWritten)
        var record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: rig.files.newImage("x"), startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        try record.write(to: rig.files.buildRecord)
        #expect(await builds.startsAgain("github") == rig.spec.halfWritten)

        record.sealerVM = rig.sealerVM
        try record.write(to: rig.files.buildRecord)
        #expect(await builds.startsAgain("github") == nil)
    }

    // MARK: A job during the sealing

    // A request that waits as the first builder shuts down is answered at the change of builder, not refused for a
    // reason the placer would hold on to through the sealing.
    @Test func aRequestWaitingAsTheScriptEndsStopsTheBuildAtTheChangeOfBuilder() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let reached = Box(false)
        let gate = Box(false)
        defer { gate.set(true) }
        rig.guest.groupStopping.withLock { $0 = {
            reached.set(true)
            while !gate.get {
                await pauseIgnoringCancellation(for: .milliseconds(5))
            }
        } }
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the script has ended") { reached.get }
        let answer = Task { await control.requestSuspend() }
        try await waitUntil("the request waits") { control.hasRequest }
        gate.set(true)

        #expect(await answer.value == .stopped(ToolCacheBuildCycle.sealingStop))
        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }
        #expect(rig.lines.count("sand stops the build part way at the change of builder to free its place") == 1)
        #expect(rig.lines.count("it is shutting down") == 0)
        #expect(build.record?.sealerVM == rig.sealerVM)
        #expect(!rig.events.entries.contains("tart clone \(rig.sealerVM)"))
    }

    // A clone and a boot can take minutes with no poll to see a request.
    @Test(arguments: ["clone", "ip"])
    func aRequestDuringTheSealingBuildersCloneOrBootStopsTheBuildRightAfter(at subcommand: String) async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let reached = Box(false)
        let gate = Box(false)
        defer { gate.set(true) }
        rig.host.onTart(subcommand) { [sealer = rig.sealerVM] arguments in
            guard arguments.contains(sealer) else {
                return
            }
            reached.set(true)
            while !gate.get {
                await pauseIgnoringCancellation(for: .milliseconds(5))
            }
        }
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the sealing builder's \(subcommand)") { reached.get }
        let answer = Task { await control.requestSuspend() }
        try await waitUntil("the request waits") { control.hasRequest }
        gate.set(true)

        #expect(await answer.value == .stopped(ToolCacheBuildCycle.sealingStop))
        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }
        let step = subcommand == "clone" ? "sealer clone" : "sealer boot"
        #expect(rig.lines.count("[info] host.slot tool cache build of github: a sealing builder is never suspended, so sand stops the build part way at \(step) to free its place") == 1)
        #expect(rig.lines.count("stopped part way at") == 0)
        #expect(!rig.guest.texts.contains { $0.contains("SAND_TCB_SEAL=1") })
        #expect(!rig.host.isListed(rig.sealerVM))
    }

    @Test func aJobArrivingDuringTheSealingStopsItAndTheSealingIsDoneAgain() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let (reached, gate) = hold(rig, "SAND_TCB_STEP=actions", answer: actionsOutput)
        defer { gate.set(true) }
        let placed = try ToolCacheSuspendBuildTests.Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the sealing builder lays the archive folder out") { reached.get }
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        // No new host work starts after the stop, so the attempt stays as the stop left it.
        await placed.builds.hold()

        try await waitUntil("the build stops part way") {
            await placed.pass(waiting)
            return await placed.slots.holders().isEmpty
        }

        #expect(rig.lines.count("[info] host.slot tool cache build of github: a sealing builder is never suspended, so sand stops the build part way at actions to free its place; the next build seals the image again in a fresh builder") == 1)
        #expect(rig.lines.count("stopped part way at") == 0)
        #expect(rig.lines.count("waits for the macOS slot of the tool cache build of github while sand stops the sealing part way") >= 1)
        #expect(rig.lines.count("while sand suspends the build") == 0)
        #expect(rig.lines.count("tool cache build failed") == 0)
        #expect(!rig.host.isSuspended(rig.sealerVM) && !rig.host.isListed(rig.sealerVM))
        #expect(!rig.host.execCommands.contains { $0.contains("kill -STOP") || $0.contains("lsof") })
        let attempt = try #require(ToolCacheAttempt.read(ToolCacheGuard.directory(root: rig.root, image: rig.image)))
        #expect(attempt.state == .cancelled && attempt.retryAt == nil)
        let record = try #require(build.record)
        #expect(record.sealerVM == rig.sealerVM && record.stepRunning == "actions")
        await placed.builds.cancelAll(reason: "the stop")
        gate.set(true)

        _ = try await build.build(nil).value

        #expect(rig.stepNames.filter { $0 == "script" }.count == 1)
        #expect(rig.guest.steps.filter { $0.id == "actions" }.count == 2)
        #expect(build.record == nil)
    }

    // MARK: The place and the limits

    @Test func thePlaceAndTheLimitsAreHeldAcrossTheChangeOfBuilder() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let (atScript, scriptGate) = hold(rig, "export SAND_TOOL_CACHE_VOLUME=", answer: "")
        let (atActions, actionsGate) = hold(rig, "SAND_TCB_STEP=actions", answer: actionsOutput)
        defer {
            scriptGate.set(true)
            actionsGate.set(true)
        }
        let placed = try ToolCacheSuspendBuildTests.Placed(build)
        let seen = Box<[[MacOSSlots.Holder]]>([])
        rig.host.onTart("delete") { [guest = rig.guest, slots = placed.slots, builder = rig.builderVM] arguments in
            guest.endRunningSteps()
            if arguments.dropFirst().first == builder {
                let holders = await slots.holders()
                seen.update { $0.append(holders) }
            }
        }
        rig.host.onTart("clone") { [slots = placed.slots, sealer = rig.sealerVM] arguments in
            if arguments.last == sealer {
                let holders = await slots.holders()
                seen.update { $0.append(holders) }
            }
        }
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the script runs") { atScript.get }
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        let free = await placed.memory.view().freeMb
        scriptGate.set(true)

        try await waitUntil("the sealing builder runs") { atActions.get }

        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        #expect(await placed.memory.view().freeMb == free)
        #expect(seen.get.count >= 3)
        #expect(seen.get.allSatisfy { $0 == [.builder(rig.builderVM)] })
        // A count of the VMs sand did not start takes the sealing builder for the build's own.
        let slotsFree = await placed.slots.freeForOnDemand()
        await placed.slots.setForeign([rig.sealerVM])
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        #expect(await placed.slots.freeForOnDemand() == slotsFree)
        await placed.memory.setForeign([rig.sealerVM: 4_096])
        #expect(await placed.memory.view().freeMb == free)
        actionsGate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
    }

    @Test func theTimeLimitCountsBothBuilders() async throws {
        let rig = try CycleRig(toolCache: .init(script: script, buildTimeout: "10m"))
        let build = SuspendBuild(rig)
        let (atScript, scriptGate) = hold(rig, "export SAND_TOOL_CACHE_VOLUME=", answer: "")
        let (atChecks, checksGate) = hold(rig, "SAND_TCB_STEP=checks", answer: "")
        defer { checksGate.set(true) }
        let task = build.build(nil)
        try await waitUntil("the script runs") { atScript.get }
        build.ahead.set(.seconds(360))
        scriptGate.set(true)
        try await waitUntil("the sealing builder checks the volume") { atChecks.get }
        #expect(build.record?.sealerVM == rig.sealerVM)
        #expect((build.record?.runningSeconds ?? 0) >= 360)

        build.ahead.set(.seconds(601))
        try await waitUntil("the build passes its limit") { rig.lines.count("passed its 10m limit") == 1 }

        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await task.value
        }
        #expect(failure?.step == "checks")
        #expect(rig.lines.count("tool cache build of github (\(rig.files.stem)) passed its 10m limit at checks and was ended") == 1)
        #expect(!rig.host.isListed(rig.sealerVM))
    }
}
