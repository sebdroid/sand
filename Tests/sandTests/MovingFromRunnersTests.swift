import Foundation
import Testing
@testable import sand

// Each scenario of a runners section beside the same setup in runner types, github and script entries, as
// docs/moving-from-runners.md shows them. A newer file has to give the same Actions runners and the same warm loops,
// so a change that takes away the newer form's way of saying one of them fails here.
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
            try Data("key".utf8).write(to: key)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            yaml = yaml.replacingOccurrences(of: "~/.config/sand/\(name)", with: key.path)
        }
        return try Config.load(data: Data(yaml.utf8))
    }

    static func errors(_ config: Config) -> [String] {
        ConfigValidator().validate(config).filter { $0.severity == .error }.map(\.message)
    }

    // One warm VM, or the room a route has to boot VMs on demand, as sand would register it.
    struct ActionsRunner: CustomStringConvertible {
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
        let warm = plan(config).warm.filter { $0.config.stopAfter != 0 }.compactMap { loop -> ActionsRunner? in
            guard let github = loop.config.provisioner.github else {
                return nil
            }
            let typeName = loop.routeIndex.flatMap { index -> String? in
                guard case .runnerType = routes[index].source else {
                    return nil
                }
                return routes[index].name
            }
            return ActionsRunner(
                warm: true, server: github.serverUrl ?? "https://github.com", app: github.app,
                targets: [github.repository.map { "\(github.organization)/\($0)" } ?? github.organization].map { $0.lowercased() },
                runnerGroup: github.runnerGroup, labels: labels(github.extraLabels, vm: loop.config.vm), typeName: typeName, source: loop.config.vm.source,
                registration: github.resolvedRegistration, runnerName: github.runnerName, room: nil, idleTimeout: nil
            )
        }
        let onDemand = try ScheduledRoute.routes(config: config).filter(\.onDemand).map { route in
            let typeName: String? = if case .runnerType = route.type { route.typeName } else { nil }
            return ActionsRunner(
                warm: false, server: route.apiURL, app: route.app, targets: routes[route.index].targets.map { $0.lowercased() }.sorted(),
                runnerGroup: route.runnerGroup, labels: labels(route.extraLabels, vm: route.runnerConfig.vm), typeName: typeName, source: route.source,
                registration: route.runnerConfig.provisioner.github?.resolvedRegistration ?? .jit, runnerName: route.nameBase,
                room: [route.maxRunners, route.typeMaxRunners, route.serverMaxRunners].compactMap { $0 }.min().map { $0 - route.warm }, idleTimeout: route.idleTimeout
            )
        }
        return warm + onDemand
    }

    // What a warm loop runs in each VM, whichever section it comes from. A loop with stopAfter: 0 runs nothing.
    struct Loop: Equatable {
        let run: String?
        let source: Config.VMSource
        let preRun: String?
        let postRun: String?
        let healthCheck: Config.HealthCheck?
        let parkAfter: String?
        let parkFor: String?
    }

    static func plan(_ config: Config) -> RunPlan {
        RunPlan(config: config, only: [], guest: { $0.guestOverride })
    }

    static func loops(_ plan: RunPlan) -> [Loop] {
        plan.warm.map(\.config).filter { $0.stopAfter != 0 }.map {
            Loop(run: $0.provisioner.script?.run, source: $0.vm.source, preRun: $0.preRun, postRun: $0.postRun, healthCheck: $0.healthCheck, parkAfter: $0.parkAfter, parkFor: $0.parkFor)
        }
    }

    // An entry counts its own runs and a type counts those of all its loops, so the totals are what must agree.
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
    }

    @Test(arguments: moves)
    func theNewerFilesServeWhatTheRunnersFileServed(_ move: Move) throws {
        let old = try Self.load(move.runners + ".runners.yml")
        #expect(!old.runners.isEmpty)
        #expect(Self.errors(old).isEmpty, "\(Self.errors(old))")
        let oldPlan = Self.plan(old)

        for name in move.new {
            let new = try Self.load(name + ".new.yml")
            #expect(new.runners.isEmpty)
            #expect(Self.errors(new).isEmpty, "\(name): \(Self.errors(new))")
            let left = Self.unmatched(try Self.actionsRunners(old), try Self.actionsRunners(new)) { $0.isMoved(to: $1, keepingNames: move.keepsNames) }
            #expect(left.old.isEmpty && left.new.isEmpty, "\(name): runners only before \(left.old), only after \(left.new)")
            let newPlan = Self.plan(new)
            let loops = Self.unmatched(Self.loops(oldPlan), Self.loops(newPlan), ==)
            #expect(loops.old.isEmpty && loops.new.isEmpty, "\(name): loops only before \(loops.old), only after \(loops.new)")
            #expect(Self.boundedRuns(oldPlan) == Self.boundedRuns(newPlan), "\(name)")
        }
    }

    @Test(arguments: refused.keys.sorted())
    func aNewerFileWrittenAsTheOlderFormAllowedIsRefused(_ name: String) throws {
        let config = try Self.load(name + ".refused.yml")
        let expected = try #require(Self.refused[name])
        #expect(config.runners.isEmpty)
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

    // The section keeps working, and each command that checks a config says once, however many entries it has, which
    // page moves it. A reload takes such a config, since only a warning that names an unknown key refuses one.
    @Test func aRunnersSectionGetsOneWarningThatNamesThePage() async throws {
        let page = Self.folder.appendingPathComponent("../../docs/moving-from-runners.md").standardizedFileURL
        #expect(ConfigValidator.runnersSectionWarning.contains("docs/moving-from-runners.md"))
        #expect(FileManager.default.fileExists(atPath: page.path))
        #expect(!ConfigKeys.namesAnUnknownKey(ConfigValidator.runnersSectionWarning))

        let yaml = try String(contentsOf: Self.folder.appendingPathComponent("04-script-stop-after.runners.yml"), encoding: .utf8) + "host: { memory: unlimited }\n"
        let path = try writeTempFile(contents: yaml, suffix: ".yml").path
        let config = try Config.load(path: path)
        func count(_ issues: [ConfigValidationIssue]) -> Int {
            issues.filter { $0 == .runnersSection }.count
        }
        #expect(config.runners.count == 2)
        #expect(count(ConfigValidator().validate(config)) == 1)
        #expect(count(try Validate.parse(["--config", path]).issues(config, path: path, detector: GuestOSDetector())) == 1)
        #expect(count(StartCheck(config, only: [], validator: ConfigValidator()).warnings) == 1)
        let doctor = try Doctor.parse(["--config", path])
        #expect(count(await doctor.checkConfig(.given(path))) == 1)
        #expect(count(ConfigValidator().validate(try Self.load("04-script-stop-after.new.yml"))) == 0)

        guard case .valid = ReloadCheck.fileChecks(ConfigSnapshot(path: path, data: Data(yaml.utf8)), only: [], validator: ConfigValidator()) else {
            Issue.record("a reload refused a config with a runners section")
            return
        }
    }

    @Test func aScriptEntrysTypeIsLeftOutOfAServerWithoutOffersAndNoted() throws {
        let config = try Self.load("06b-github-and-script-without-offers.new.yml")
        #expect(config.github.allSatisfy { $0.offers == nil })
        #expect(!config.routes().contains { $0.name == "linux-agent" })
        #expect(Validate.notes(config).count == 1)
    }

    @Test func aTypesRunnerNameKeepsTheEntrysRunnerName() throws {
        for (file, name) in [("01-warm-repository-runner", "mac-runner"), ("15-host-prefix", "ec2-1-mac")] {
            let old = try Self.actionsRunners(try Self.load(file + ".runners.yml"))
            let new = try Self.actionsRunners(try Self.load(file + ".new.yml"))
            #expect(old.map(\.runnerName) == [name] && new.map(\.runnerName) == [name], "\(file)")
            #expect(new.allSatisfy { $0.typeName != name }, "\(file)")
        }
    }
}
