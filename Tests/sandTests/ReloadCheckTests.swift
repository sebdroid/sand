import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders) struct ReloadCheckTests {
    private static func newRoot() -> URL {
        TemporaryFolders.path("reload-check")
    }

    private static let script = ConfigYAML.script()

    private func onDemand(_ root: URL) throws -> String {
        let key = root.appendingPathComponent("app.pem")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(testKeyPEM.utf8).writeUnsynced(to: key)
        return """
            runnerTypes:
              - name: macos-27
                vm: { source: { type: local, name: golden } }
            github:
              - appId: 1
                privateKeyPath: \(key.path)
                organizations: [ios]
            """
    }

    private func checker(_ root: URL = newRoot(), only: [String] = [], missing: [String] = []) -> ReloadCheck {
        ReloadCheck(
            only: only,
            guestDetector: GuestOSDetector(tartHome: root.appendingPathComponent("tart")),
            stateDirectory: root.appendingPathComponent("state/sand"),
            logger: Logger(label: "test", minimumLevel: .critical),
            missingCommands: { _ in missing }
        )
    }

    private func snapshot(_ yaml: String) -> ConfigSnapshot {
        ConfigSnapshot(path: "/etc/sand.yml", data: Data(yaml.utf8))
    }

    @Test func aValidCandidatePasses() async {
        guard case .valid(let config, _, _) = await checker().check(snapshot(Self.script), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
        #expect(config.script.map(\.name) == ["slot"])
    }

    @Test func aTypeLargerThanThisMacsMemoryStillPasses() async throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root).replacingOccurrences(of: "vm: { source: { type: local, name: golden } }", with: "vm: { source: { type: local, name: golden }, hardware: { ramGb: 4096 } }")
        #expect(yaml.contains("ramGb: 4096"))

        guard case .valid = await checker(root).check(snapshot(yaml), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
    }

    // A token rotated at the source is read again at each reload, so one that cannot be read keeps the running config.
    @Test func aCandidateWhoseSecretCannotBeReadIsRefusedAsAHostProblem() async throws {
        let root = Self.newRoot()
        let token = try writeTempFile(contents: "token\n")
        let yaml = """
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden } } }
            script:
              - { name: pool, runnerType: agent, run: x, secrets: { TOKEN: { command: [/usr/bin/false] }, FILE: { path: \(token.path) } } }
            """
        let verdict = await checker(root).check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected a host problem, got \(verdict)")
            return
        }
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("script pool: secrets.TOKEN.command: /usr/bin/false exited with status 1") == true)

        let fixed = yaml.replacingOccurrences(of: "[/usr/bin/false]", with: "[/bin/echo, rotated]")
        guard case .valid = await checker(root).check(snapshot(fixed), holdsStateLock: false) else {
            Issue.record("expected the fixed candidate to pass")
            return
        }
    }

    @Test func aCandidateWhoseSecretFileIsMissingIsRefusedAsAHostProblem() async throws {
        let yaml = """
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden } } }
            script:
              - { name: pool, runnerType: agent, run: x, secrets: { TOKEN: { path: /nonexistent/token } } }
            """
        let verdict = await checker(Self.newRoot()).check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected a host problem, got \(verdict)")
            return
        }
        #expect(problems == ["[error] script pool: Secret TOKEN not found at /nonexistent/token."])
    }

    @Test func validatorErrorsComeBackAsTheTextsValidatePrints() async {
        let verdict = await checker().check(snapshot(ConfigYAML.script(typeKeys: ["preRun: \" \""])), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(!problems.isEmpty)
        #expect(problems.allSatisfy { $0.hasPrefix("[error] ") })
    }

    @Test func anUnknownTopLevelKeyIsAContentProblemNamingTheKey() async {
        let verdict = await checker().check(snapshot(Self.script + "pollIntervall: 30s\n"), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[warning] unknown key 'pollIntervall'; did you mean 'pollInterval'? (a reload refuses a config with a key sand does not know)"])
    }

    @Test func theMemoryKeysTheHostSectionReplacedAreUnknownKeysThatARunningSandRefuses() async {
        let verdict = await checker().check(snapshot(Self.script + "hostMemoryReserveGb: 4\nmemoryCheck: false\nhost: { memory: { reserve: 4GB } }\n"), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["hostMemoryReserveGb", "memoryCheck"].map { "[warning] unknown key '\($0)'. (a reload refuses a config with a key sand does not know)" })
    }

    @Test func anUnknownKeyInARunnerTypeIsAContentProblemNamingTheType() async {
        let verdict = await checker().check(snapshot(ConfigYAML.script(typeKeys: ["stopafter: 3"])), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[error] runnerType box: unknown key 'stopafter'; did you mean 'stopAfter'?"])
    }

    @Test func aKeyWrittenWhereItMeansNothingIsAContentProblemThatSaysWhereItGoes() async {
        let verdict = await checker().check(snapshot(ConfigYAML.script(typeKeys: ["registration: token"])), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[error] runnerType box: registration is set per github entry; write it on the entry, or under its overrides.<type> for one type there."])
    }

    @Test func anUnknownKeyBelowARunnerTypeIsAContentProblemNamingItsPath() async {
        let yaml = ConfigYAML.script(vm: "{ source: { type: local, name: golden, nmae: x } }")
        let verdict = await checker().check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[error] runnerType box: unknown key 'vm.source.nmae'; did you mean 'vm.source.name'?"])
    }

    @Test func aTopLevelKeyThatStartsWithXDashIsNoProblem() async {
        let yaml = "x-golden: &golden { source: { type: local, name: golden } }\n" + ConfigYAML.script(vm: "*golden")
        guard case .valid(let config, _, _) = await checker().check(snapshot(yaml), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
        #expect(config.runnerTypes.first?.vm?.source?.name == "golden")
    }

    @Test func anUnparseableFileComesBackWithTheLoadText() async {
        let verdict = await checker().check(snapshot("runnerTypes: [\n"), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems.first?.hasPrefix("/etc/sand.yml: line 2, column 1: not valid YAML (") == true)
    }

    @Test func anOnlyNameTheCandidateLacksIsAProblem() async {
        let verdict = await checker(only: ["gone"]).check(snapshot(Self.script), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("[error] ") == true)
        #expect(problems.first?.contains("gone") == true)
    }

    @Test func aCandidateThatServesNothingIsAProblem() async throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root) + "\n    offers: []"
        let verdict = await checker(root).check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("[error] Nothing to serve: ") == true)
    }

    @Test func aMissingToolIsAnEnvironmentProblem() async {
        let verdict = await checker(missing: ["tart"]).check(snapshot(Self.script), holdsStateLock: false)
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected an environment problem, got \(verdict)")
            return
        }
        #expect(problems == ["required commands not found in PATH: tart"])
    }

    private static func keyCheck(_ root: URL, key: String, extra: String = "") async -> ReloadVerdict {
        let yaml = """
            runnerTypes:
              - name: macos-27
                vm: { source: { type: local, name: golden } }
            github:
              - appId: 1
                privateKeyPath: \(root.appendingPathComponent(key).path)
                organizations: [ios]\(extra)
            """
        let checker = ReloadCheck(
            only: [],
            guestDetector: GuestOSDetector(tartHome: root.appendingPathComponent("tart")),
            stateDirectory: root.appendingPathComponent("state/sand"),
            logger: Logger(label: "test", minimumLevel: .critical),
            missingCommands: { _ in [] }
        )
        return await checker.check(ConfigSnapshot(path: "/etc/sand.yml", data: Data(yaml.utf8)), holdsStateLock: false)
    }

    @Test func aMissingKeyFileIsAnEnvironmentProblemThatComesRightOnceTheKeyLands() async throws {
        let root = try TemporaryFolders.make("reload-key")
        let key = root.appendingPathComponent("app.pem")
        guard case .invalid(.environment, let problems) = await Self.keyCheck(root, key: "app.pem") else {
            Issue.record("expected an environment problem")
            return
        }
        #expect(problems == ["[error] github github.com: Private key not found at \(key.path)."])

        try Data(testKeyPEM.utf8).writeUnsynced(to: key)
        guard case .valid = await Self.keyCheck(root, key: "app.pem") else {
            Issue.record("expected the candidate to pass once the key is there")
            return
        }
    }

    @Test func aMissingKeyFileNextToAnotherErrorIsAContentProblem() async throws {
        let root = TemporaryFolders.path("reload-key")
        guard case .invalid(.content, _) = await Self.keyCheck(root, key: "gone.pem", extra: "\n    runnerGroup: \" \"") else {
            Issue.record("expected a content problem")
            return
        }
    }

    @Test func aMissingKeyFileNextToAnUnknownKeyIsAContentProblemThatNamesBoth() async throws {
        let root = TemporaryFolders.path("reload-key")
        guard case .invalid(.content, let problems) = await Self.keyCheck(root, key: "gone.pem", extra: "\npollIntervall: 30s") else {
            Issue.record("expected a content problem")
            return
        }
        #expect(problems.count == 2)
        #expect(problems.last?.hasPrefix("[warning] unknown key 'pollIntervall'") == true)
    }

    // The command prints the key once the file `ready` exists, and counts its runs.
    private func commandCheck(_ root: URL) async throws -> (verdict: ReloadVerdict, runs: Int) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pem = root.appendingPathComponent("app.pem")
        let counter = root.appendingPathComponent("runs")
        try Data(testKeyPEM.utf8).writeUnsynced(to: pem)
        let script = #"echo run >> "$1"; [ -e "$2" ] || { echo not-there-yet >&2; exit 2; }; /bin/cat "$3""#
        let yaml = """
            runnerTypes:
              - name: macos-27
                vm: { source: { type: local, name: golden } }
            github:
              - name: work
                appId: 1
                privateKeyCommand: [/bin/sh, -c, '\(script)', sh, \(counter.path), \(root.appendingPathComponent("ready").path), \(pem.path)]
                organizations: [ios]
            """
        let verdict = await checker(root).check(ConfigSnapshot(path: "/etc/sand.yml", data: Data(yaml.utf8)), holdsStateLock: false)
        let runs = try String(contentsOf: counter, encoding: .utf8).split(separator: "\n").count
        return (verdict, runs)
    }

    @Test func aKeyCommandThatFailsIsAnEnvironmentProblemThatComesRightOnceItWorks() async throws {
        let root = Self.newRoot()
        let failed = try await commandCheck(root)
        guard case .invalid(.environment, let problems) = failed.verdict else {
            Issue.record("expected an environment problem, got \(failed.verdict)")
            return
        }
        #expect(problems == ["github work: privateKeyCommand: /bin/sh exited with status 2 (it wrote 14 bytes to standard error, not shown)"])
        #expect(failed.runs == 1)

        FileManager.default.createFile(atPath: root.appendingPathComponent("ready").path, contents: nil)
        let passed = try await commandCheck(root)
        guard case .valid = passed.verdict else {
            Issue.record("expected the candidate to pass once the command works, got \(passed.verdict)")
            return
        }
        #expect(passed.runs == 2)
    }

    @Test func aCandidateThatStartsServingOnDemandWhileAnotherHolderHasTheLockIsAProblem() async throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root)
        let holder = try OnDemandStateStore.open(directory: root.appendingPathComponent("state/sand"))
        let verdict = await checker(root).check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected an environment problem, got \(verdict)")
            return
        }
        #expect(problems.first?.hasPrefix("another sand run (pid \(getpid())) runs on-demand runners on this Mac") == true)
        withExtendedLifetime(holder) {}
    }

    @Test func aProcessThatHoldsTheLockIsNotRefusedByItsOwnLock() async throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root)
        let holder = try OnDemandStateStore.open(directory: root.appendingPathComponent("state/sand"))
        guard case .valid = await checker(root).check(snapshot(yaml), holdsStateLock: true) else {
            Issue.record("expected the candidate to pass")
            return
        }
        withExtendedLifetime(holder) {}
    }

    @Test func theLockIsGivenBackAfterTheCheck() async throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root)
        guard case .valid = await checker(root).check(snapshot(yaml), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
        _ = try OnDemandStateStore.open(directory: root.appendingPathComponent("state/sand"))
    }
}
