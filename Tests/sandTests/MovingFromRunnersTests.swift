import Foundation
import Testing
@testable import sand

// Each scenario of the runners section that older versions of sand read, beside the same setup in runner types, github
// and script entries, as docs/moving-from-runners.md shows them. sand refuses each older file with one error, and a
// newer file has to give the Actions runners and warm loops the older file gave, so a change that takes away the
// newer form's way of saying one of them fails here.
@Suite(.removesTemporaryFolders)
struct MovingFromRunnersTests {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures/moving-from-runners")

    struct Move: Sendable, CustomTestStringConvertible {
        let runners: String
        let new: [String]
        // Two entries that become one type give their runners the type's name.
        var keepsNames = true

        var testDescription: String {
            runners
        }
    }

    static let moves: [Move] = [
        Move(runners: "01-warm-repository-runner", new: ["01-warm-repository-runner"]),
        Move(runners: "02-two-warm-entries", new: ["02-two-warm-entries"], keepsNames: false),
        Move(runners: "03-runner-group", new: ["03-runner-group"]),
        Move(runners: "04-script-stop-after", new: ["04-script-stop-after", "04b-script-stop-after-shared"]),
        Move(runners: "05-script-every-vm-key", new: ["05-script-every-vm-key"]),
        Move(runners: "06-github-and-script", new: ["06-github-and-script", "06b-github-and-script-without-offers"]),
        Move(runners: "07-stop-after-zero", new: ["07-stop-after-zero"]),
        Move(runners: "08-ghe-key-command", new: ["08-ghe-key-command"]),
        Move(runners: "09-on-demand", new: ["09-on-demand"]),
        Move(runners: "10-on-demand-default-cap", new: ["10-on-demand-default-cap"]),
        Move(runners: "11-warm-plus-on-demand", new: ["11-warm-plus-on-demand"]),
        Move(runners: "12-park-after", new: ["12-park-after"]),
        Move(runners: "13-vm-keys", new: ["13-vm-keys"]),
        Move(runners: "14-stop-after-beside-on-demand", new: ["14-stop-after-beside-on-demand"]),
        Move(runners: "15-host-prefix", new: ["15-host-prefix"]),
        Move(runners: "16-two-apps-one-org", new: ["16-two-apps-one-org"]),
        Move(runners: "17-org-and-repository", new: ["17-org-and-repository"]),
        Move(runners: "18-token-beside-on-demand", new: ["18-token-beside-on-demand", "18b-token-beside-on-demand-two-entries"]),
        Move(runners: "19-two-label-sets", new: ["19-two-label-sets"]),
        Move(runners: "20-full-entry", new: ["20-full-entry"]),
        Move(runners: "21-names", new: ["21-names"]),
        Move(runners: "22-two-runner-groups", new: ["22-two-runner-groups"]),
    ]

    // A newer file written the way the older form allowed, and what sand validate says about it.
    static let refused: [String: String] = [
        "07-stop-after-zero": "runnerType ubuntu-off: stopAfter must be greater than 0.",
        "10-on-demand-default-cap": "github github.com: lin: an on-demand Linux route needs a cap",
        "14-stop-after-beside-on-demand": "runnerType mac: stopAfter cannot be combined with on-demand VMs",
        "17-org-and-repository": "github github.com: lin: an on-demand Linux route needs a cap",
        "21-names": "runnerType @RUNNER_PREFIX@ mac: name may only contain letters, digits, '-', '_' and '.'",
        "22-two-runner-groups": "my-org is already covered by overrides[0]; two lines for one type must not cover the same target.",
    ]

    static func load(_ file: String) throws -> Config {
        let directory = try TemporaryFolders.make("moving-from-runners")
        var yaml = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
        for name in ["github-app.pem", "other-app.pem"] {
            let key = directory.appendingPathComponent(name)
            try Data("key".utf8).writeUnsynced(to: key)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            yaml = yaml.replacingOccurrences(of: "~/.config/sand/\(name)", with: key.path)
        }
        return try Config.load(data: Data(yaml.utf8))
    }

    static func errors(_ config: Config) -> [String] {
        ConfigValidator().validate(config).filter { $0.severity == .error }.map(\.message)
    }

    // One warm VM, or the room a route has to boot VMs on demand, as sand would register it.
    struct ActionsRunner: Sendable, CustomStringConvertible {
        let warm: Bool
        let server: String
        let app: GitHubApp?
        let targets: [String]
        let runnerGroup: String?
        let labels: Set<String>
        // The type's name, the one label the newer form adds.
        let typeName: String?
        let source: Config.VMSource
        let registration: GitHubProvisionerConfig.Registration
        let runnerName: String
        let room: Int?
        let idleTimeout: Duration?

        init(
            warm: Bool,
            server: String = "https://github.com",
            app: GitHubApp?,
            targets: [String],
            runnerGroup: String? = nil,
            labels: Set<String>,
            typeName: String? = nil,
            source: Config.VMSource,
            registration: GitHubProvisionerConfig.Registration = .jit,
            runnerName: String,
            room: Int? = nil,
            idleTimeout: Duration? = nil
        ) {
            self.warm = warm
            self.server = server
            self.app = app
            self.targets = targets
            self.runnerGroup = runnerGroup
            self.labels = labels
            self.typeName = typeName
            self.source = source
            self.registration = registration
            self.runnerName = runnerName
            self.room = room
            self.idleTimeout = idleTimeout
        }

        func isMoved(to new: ActionsRunner, keepingNames: Bool) -> Bool {
            warm == new.warm && server == new.server && app == new.app && targets == new.targets && runnerGroup == new.runnerGroup
                && labels.isSubset(of: new.labels) && new.labels.subtracting(labels).isSubset(of: Set([new.typeName?.lowercased()].compactMap { $0 }))
                && source == new.source && registration == new.registration && (!keepingNames || runnerName == new.runnerName)
                && room == new.room && idleTimeout == new.idleTimeout
        }

        var description: String {
            "\(warm ? "warm" : "on demand") \(runnerName) \(server) \(app.map(String.init(describing:)) ?? "-") \(targets) group \(runnerGroup ?? "-") labels \(labels.sorted()) \(registration) room \(room.map(String.init) ?? "-")"
        }
    }

    // GitHub compares labels ignoring case, and registration drops a label that repeats one before it.
    static func labels(_ extras: [String]?, vm: Config.VM) -> Set<String> {
        Set(GitHubProvisioner.labels(platform: RunnerRoute.platform(vm.guestOverride), extraLabels: extras).map { $0.lowercased() })
    }

    static func actionsRunners(_ config: Config) throws -> [ActionsRunner] {
        let routes = config.routes()
        let warm = plan(config).warm.compactMap { loop -> ActionsRunner? in
            guard let github = loop.config.provisioner.github else {
                return nil
            }
            let typeName = loop.routeIndex.map { routes[$0].name }
            return ActionsRunner(
                warm: true, server: github.serverUrl ?? "https://github.com", app: github.app,
                targets: [github.repository.map { "\(github.organization)/\($0)" } ?? github.organization].map { $0.lowercased() },
                runnerGroup: github.runnerGroup, labels: labels(github.extraLabels, vm: loop.config.vm), typeName: typeName, source: loop.config.vm.source,
                registration: github.resolvedRegistration, runnerName: github.runnerName, room: nil, idleTimeout: nil
            )
        }
        let onDemand = try ScheduledRoute.routes(config: config).filter(\.onDemand).map { route in
            ActionsRunner(
                warm: false, server: route.apiURL, app: route.app, targets: routes[route.index].targets.map { $0.lowercased() }.sorted(),
                runnerGroup: route.runnerGroup, labels: labels(route.extraLabels, vm: route.runnerConfig.vm), typeName: route.typeName, source: route.source,
                registration: route.runnerConfig.provisioner.github?.resolvedRegistration ?? .jit, runnerName: route.nameBase,
                room: [route.maxRunners, route.typeMaxRunners, route.serverMaxRunners].compactMap { $0 }.min().map { $0 - route.warm }, idleTimeout: route.idleTimeout
            )
        }
        return warm + onDemand
    }

    // What a warm loop runs in each VM.
    struct Loop: Equatable, Sendable {
        let run: String?
        let source: Config.VMSource
        var preRun: String? = nil
        var postRun: String? = nil
        var healthCheck: Config.HealthCheck? = nil
        var parkAfter: String? = nil
        var parkFor: String? = nil
    }

    // What the runners file of a pair served while sand still read it, which each newer file of the pair has to serve.
    struct Served: Sendable {
        let runners: [ActionsRunner]
        let loops: [Loop]
        let boundedRuns: Int
    }

    static func plan(_ config: Config) -> RunPlan {
        RunPlan(config: config, only: [], guest: { $0.guestOverride })
    }

    static func loops(_ plan: RunPlan) -> [Loop] {
        plan.warm.map(\.config).map {
            Loop(run: $0.provisioner.script?.run, source: $0.vm.source, preRun: $0.preRun, postRun: $0.postRun, healthCheck: $0.healthCheck, parkAfter: $0.parkAfter, parkFor: $0.parkFor)
        }
    }

    // A type counts the runs of all its loops, and an older entry counted its own, so the totals are what must agree.
    static func boundedRuns(_ plan: RunPlan) -> Int {
        Dictionary(grouping: plan.warm.filter { $0.config.stopAfter != nil }) { $0.budgetType ?? $0.config.name }
            .values.compactMap { $0.first?.config.stopAfter }.reduce(0, +)
    }

    static func unmatched<T>(_ old: [T], _ new: [T], _ same: (T, T) -> Bool) -> (old: [T], new: [T]) {
        var left = new
        var missing: [T] = []
        for item in old {
            if let index = left.firstIndex(where: { same(item, $0) }) {
                left.remove(at: index)
            } else {
                missing.append(item)
            }
        }
        return (missing, left)
    }

    @Test func everyFileIsAScenarioOrARefusal() throws {
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: Self.folder.path))
        let listed = Self.moves.flatMap { [$0.runners + ".runners.yml"] + $0.new.map { $0 + ".new.yml" } } + Self.refused.keys.map { $0 + ".refused.yml" }
        #expect(files == Set(listed))
        #expect(listed.count == Set(listed).count)
        #expect(Set(Self.served.keys) == Set(Self.moves.map(\.runners)))
    }

    @Test(arguments: moves)
    func theNewerFilesServeWhatTheRunnersFileServed(_ move: Move) throws {
        let served = try #require(Self.served[move.runners])
        for name in move.new {
            let config = try Self.load(name + ".new.yml")
            #expect(Self.errors(config).isEmpty, "\(name): \(Self.errors(config))")
            let left = Self.unmatched(served.runners, try Self.actionsRunners(config)) { $0.isMoved(to: $1, keepingNames: move.keepsNames) }
            #expect(left.old.isEmpty && left.new.isEmpty, "\(name): runners only before \(left.old), only after \(left.new)")
            let plan = Self.plan(config)
            let loops = Self.unmatched(served.loops, Self.loops(plan), ==)
            #expect(loops.old.isEmpty && loops.new.isEmpty, "\(name): loops only before \(loops.old), only after \(loops.new)")
            #expect(Self.boundedRuns(plan) == served.boundedRuns, "\(name)")
        }
    }

    @Test(arguments: moves.map(\.runners))
    func everyOlderFileGetsTheOneError(_ name: String) throws {
        let path = try writeTempFile(contents: try String(contentsOf: Self.folder.appendingPathComponent(name + ".runners.yml"), encoding: .utf8), suffix: ".yml").path
        #expect(throws: RunnersSectionRemoved()) { try Self.load(name + ".runners.yml") }
        #expect(throws: CommandFailure(problems: ["\(path): \(RunnersSectionRemoved.message)"])) { try Config.loadForCommand(path: path) }
    }

    @Test(arguments: refused.keys.sorted())
    func aNewerFileWrittenAsTheOlderFormAllowedIsRefused(_ name: String) throws {
        let config = try Self.load(name + ".refused.yml")
        let expected = try #require(Self.refused[name])
        #expect(Self.errors(config).contains { $0.contains(expected) }, "\(Self.errors(config))")
    }

    @Test func thePageShowsOnlyThesePairsAsTheyAreAndNamesFilesThatExist() throws {
        let page = try String(contentsOf: Self.folder.appendingPathComponent("../../docs/moving-from-runners.md").standardizedFileURL, encoding: .utf8)
        let blocks = page.components(separatedBy: "```yaml\n").dropFirst().map { $0.components(separatedBy: "```\n")[0] }
        let shown = try Self.moves.flatMap { [$0.runners + ".runners.yml"] + $0.new.map { $0 + ".new.yml" } }.map {
            try String(contentsOf: Self.folder.appendingPathComponent($0), encoding: .utf8)
        }
        #expect(blocks.count == 6)
        for block in blocks {
            #expect(shown.contains(block), "\(block)")
        }
        let named = page.matches(of: /`([0-9a-z-]+\.(?:runners|new|refused)\.yml)`/).map { String($0.1) }
        #expect(named.count >= 5)
        for file in named {
            #expect(FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(file).path), "\(file)")
        }
    }

    // sand no longer reads the section. Every command that reads the config stops on one line that names the page
    // moving it, whatever else the file holds, before any section is decoded or checked.
    @Test func aRunnersSectionGetsOneErrorThatNamesThePage() async throws {
        let page = Self.folder.appendingPathComponent("../../docs/moving-from-runners.md").standardizedFileURL
        #expect(RunnersSectionRemoved.message.contains("docs/moving-from-runners.md in the sand repository"))
        #expect(RunnersSectionRemoved.message.contains("remove the runners section"))
        #expect(FileManager.default.fileExists(atPath: page.path))
        #expect(!ConfigKeys.namesAnUnknownKey(RunnersSectionRemoved.message))

        let older = try String(contentsOf: Self.folder.appendingPathComponent("04-script-stop-after.runners.yml"), encoding: .utf8)
        let files = [
            older,
            older + ConfigYAML.script(),
            "runners: []\n",
            "runners:\n",
            "x-old: &old\n  runners: []\n<<: *old\n",
        ]
        for yaml in files {
            #expect(throws: RunnersSectionRemoved(), "\(yaml)") { try Config.load(data: Data(yaml.utf8)) }
        }
        #expect(ConfigKeys.writesRunners(yaml: "x-old:\n  runners: []\nscript: []\n") == false)
        #expect(throws: DecodingError.self) { try Config.load(data: Data("runners: [\n".utf8)) }

        let path = try writeTempFile(contents: older + ConfigYAML.script(), suffix: ".yml").path
        let line = "\(path): \(RunnersSectionRemoved.message)"
        #expect(throws: CommandFailure(problems: [line])) { try Config.loadForCommand(path: path) }
        #expect(throws: CommandFailure(problems: [line], exitCode: EXIT_FAILURE)) { try Validate.parse(["--config", path]).run() }
        #expect(try await Doctor.parse(["--config", path]).checkConfig(.given(path)) == [.init(severity: .error, message: line)])
        #expect(throws: CommandFailure(problems: [line])) {
            try Run.startConfig(path: path, only: [], validator: ConfigValidator(), carry: nil, logger: Logger(label: "test", minimumLevel: .critical))
        }
        guard case let .invalid(kind, problems) = ReloadCheck.fileChecks(ConfigSnapshot(path: path, data: Data((older + ConfigYAML.script()).utf8)), only: [], validator: ConfigValidator()) else {
            Issue.record("a reload took a config with a runners section")
            return
        }
        #expect(kind == .content)
        #expect(problems == [line])
    }

    @Test func aScriptEntrysTypeIsLeftOutOfAServerWithoutOffersAndNoted() throws {
        let config = try Self.load("06b-github-and-script-without-offers.new.yml")
        #expect(config.github.allSatisfy { $0.offers == nil })
        #expect(!config.routes().contains { $0.name == "linux-agent" })
        #expect(Validate.notes(config).count == 1)
    }

    @Test func aTypesRunnerNameKeepsTheEntrysRunnerName() throws {
        for (file, name) in [("01-warm-repository-runner", "mac-runner"), ("15-host-prefix", "ec2-1-mac")] {
            let new = try Self.actionsRunners(try Self.load(file + ".new.yml"))
            #expect(Self.served[file]?.runners.map(\.runnerName) == [name] && new.map(\.runnerName) == [name], "\(file)")
            #expect(new.allSatisfy { $0.typeName != name }, "\(file)")
        }
    }
}

extension MovingFromRunnersTests {
    static let served: [String: Served] = [
        "01-warm-repository-runner": Served(
            runners: [
                ActionsRunner(warm: true, app: .appId(2614375), targets: ["my-org/my-repo"], labels: ["arm64", "macos", "sand", "self-hosted", "xcode"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), registration: .token, runnerName: "mac-runner"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), healthCheck: .init(command: "pgrep -fl /Users/admin/actions-runner/run.sh")),
            ],
            boundedRuns: 0
        ),
        "02-two-warm-entries": Served(
            runners: [
                ActionsRunner(warm: true, app: .appId(2686837), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-tahoe-xcode:latest"), runnerName: "sandrunner-1"),
                ActionsRunner(warm: true, app: .appId(2686837), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-tahoe-xcode:latest"), runnerName: "sandrunner-2"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-tahoe-xcode:latest"), healthCheck: .init(command: "pgrep -fl Runner.Listener", delay: 360)),
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-tahoe-xcode:latest"), healthCheck: .init(command: "pgrep -fl Runner.Listener", delay: 360)),
            ],
            boundedRuns: 0
        ),
        "03-runner-group": Served(
            runners: [
                ActionsRunner(warm: true, app: .appId(1), targets: ["my-org"], runnerGroup: "ci-only", labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 0
        ),
        "04-script-stop-after": Served(
            runners: [],
            loops: [
                Loop(run: "echo \"Hello World from runner 1\"\n", source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), healthCheck: .init(command: "true")),
                Loop(run: "echo \"Hello World from runner 2\"\n", source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), healthCheck: .init(command: "true")),
            ],
            boundedRuns: 2
        ),
        "05-script-every-vm-key": Served(
            runners: [],
            loops: [
                Loop(run: "./agent start", source: .local("my-base-vm"), preRun: "echo pre", postRun: "echo post", healthCheck: .init(command: "pgrep agent", interval: 20, delay: 30), parkAfter: "5", parkFor: "30m"),
            ],
            boundedRuns: 0
        ),
        "06-github-and-script": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
                Loop(run: "./agent start", source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
            ],
            boundedRuns: 0
        ),
        "07-stop-after-zero": Served(
            runners: [],
            loops: [
                Loop(run: "./agent start", source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
            ],
            boundedRuns: 0
        ),
        "08-ghe-key-command": Served(
            runners: [
                ActionsRunner(warm: true, server: "https://example.ghe.com", app: .clientId("Iv23liExampleClient0"), targets: ["platform"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 0
        ),
        "09-on-demand": Served(
            runners: [
                ActionsRunner(warm: false, server: "https://api.github.com", app: .clientId("Iv23liExampleClient0"), targets: ["my-org/app"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac", room: 2, idleTimeout: .seconds(600)),
            ],
            loops: [],
            boundedRuns: 0
        ),
        "10-on-demand-default-cap": Served(
            runners: [
                ActionsRunner(warm: false, server: "https://api.github.com", app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin", room: 1, idleTimeout: .seconds(300)),
            ],
            loops: [],
            boundedRuns: 0
        ),
        "11-warm-plus-on-demand": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "big", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin"),
                ActionsRunner(warm: false, server: "https://api.github.com", app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "big", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin", room: 2, idleTimeout: .seconds(120)),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
            ],
            boundedRuns: 0
        ),
        "12-park-after": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), parkAfter: "never"),
            ],
            boundedRuns: 0
        ),
        "13-vm-keys": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe", refresh: "1d"), runnerName: "mac"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe", refresh: "1d")),
            ],
            boundedRuns: 0
        ),
        "14-stop-after-beside-on-demand": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac"),
                ActionsRunner(warm: false, server: "https://api.github.com", app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin", room: 2, idleTimeout: .seconds(300)),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 5
        ),
        "15-host-prefix": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "mac", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "ec2-1-mac"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 0
        ),
        "16-two-apps-one-org": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liAppA"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac-a"),
                ActionsRunner(warm: true, app: .clientId("Iv23liAppB"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac-b"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 0
        ),
        "17-org-and-repository": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac"),
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org/app"], labels: ["arm64", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
            ],
            boundedRuns: 0
        ),
        "18-token-beside-on-demand": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), registration: .token, runnerName: "mac"),
                ActionsRunner(warm: false, server: "https://api.github.com", app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin", room: 2, idleTimeout: .seconds(300)),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 0
        ),
        "19-two-label-sets": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["arm64", "ios", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac-a"),
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], labels: ["android", "arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "mac-b"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe")),
            ],
            boundedRuns: 0
        ),
        "20-full-entry": Served(
            runners: [
                ActionsRunner(warm: true, app: .appId(2614375), targets: ["my-org/my-repo"], labels: ["arm64", "macos", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), runnerName: "sandrunner-1"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/macos-runner:tahoe"), healthCheck: .init(command: "pgrep -fl /Users/admin/actions-runner/run.sh")),
            ],
            boundedRuns: 0
        ),
        "21-names": Served(
            runners: [],
            loops: [
                Loop(run: "./agent start", source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
            ],
            boundedRuns: 0
        ),
        "22-two-runner-groups": Served(
            runners: [
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], runnerGroup: "a", labels: ["arm64", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin-a"),
                ActionsRunner(warm: true, app: .clientId("Iv23liExampleClient0"), targets: ["my-org"], runnerGroup: "b", labels: ["arm64", "linux", "sand", "self-hosted"], source: .oci("ghcr.io/cirruslabs/ubuntu:latest"), runnerName: "lin-b"),
            ],
            loops: [
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
                Loop(run: nil, source: .oci("ghcr.io/cirruslabs/ubuntu:latest")),
            ],
            boundedRuns: 0
        ),
    ]
}

fileprivate extension Config.VMSource {
    static func oci(_ image: String, refresh: String? = nil) -> Config.VMSource {
        Config.VMSource(type: .oci, image: image, name: nil, refresh: refresh)
    }

    static func local(_ name: String) -> Config.VMSource {
        Config.VMSource(type: .local, image: nil, name: name)
    }
}
