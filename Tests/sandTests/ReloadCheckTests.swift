import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders) struct ReloadCheckTests {
    private static func newRoot() -> URL {
        TemporaryFolders.path("reload-check")
    }

    private static let script = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """

    private func onDemand(_ root: URL) throws -> String {
        let key = root.appendingPathComponent("app.pem")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not a real key".utf8).write(to: key)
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

    @Test func aValidCandidatePasses() {
        guard case .valid(let config) = checker().check(snapshot(Self.script), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
        #expect(config.runners.map(\.name) == ["slot"])
    }

    @Test func validatorErrorsComeBackAsTheTextsValidatePrints() {
        let verdict = checker().check(snapshot(Self.script + "\n    preRun: \" \""), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(!problems.isEmpty)
        #expect(problems.allSatisfy { $0.hasPrefix("[error] ") })
    }

    @Test func anUnknownTopLevelKeyIsAContentProblemNamingTheKey() {
        let verdict = checker().check(snapshot(Self.script + "\npollIntervall: 30s\n"), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[warning] unknown key 'pollIntervall'; did you mean 'pollInterval'? (a reload refuses a config with a key sand does not know)"])
    }

    @Test func anUnknownKeyInARunnersEntryIsAContentProblemNamingTheEntry() {
        let verdict = checker().check(snapshot(Self.script + "\n    stopafter: 3\n"), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[warning] runner slot: unknown key 'stopafter'; did you mean 'stopAfter'? (a reload refuses a config with a key sand does not know)"])
    }

    @Test func anUnknownKeyBelowARunnersEntryIsAContentProblemNamingItsPath() {
        let yaml = Self.script.replacingOccurrences(of: "{ run: \"true\" }", with: "{ run: \"true\", rnu: x }")
        let verdict = checker().check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[warning] runner slot: unknown key 'provisioner.config.rnu'; did you mean 'provisioner.config.run'? (a reload refuses a config with a key sand does not know)"])
    }

    @Test func aTopLevelKeyThatStartsWithXDashIsNoProblem() {
        let yaml = "x-golden: &golden { source: { type: local, name: golden } }\n" + Self.script.replacingOccurrences(of: "{ source: { type: local, name: golden } }", with: "*golden")
        guard case .valid(let config) = checker().check(snapshot(yaml), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
        #expect(config.runners.first?.vm.source.name == "golden")
    }

    @Test func anUnparseableFileComesBackWithTheLoadText() {
        let verdict = checker().check(snapshot("runners: [\n"), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems.first?.hasPrefix("/etc/sand.yml: line 2, column 1: not valid YAML (") == true)
    }

    @Test func anOnlyNameTheCandidateLacksIsAProblem() {
        let verdict = checker(only: ["gone"]).check(snapshot(Self.script), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("[error] ") == true)
        #expect(problems.first?.contains("gone") == true)
    }

    @Test func aCandidateThatServesNothingIsAProblem() throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root) + "\n    offers: []"
        let verdict = checker(root).check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("[error] Nothing to serve: ") == true)
    }

    @Test func aMissingToolIsAnEnvironmentProblem() {
        let verdict = checker(missing: ["tart"]).check(snapshot(Self.script), holdsStateLock: false)
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected an environment problem, got \(verdict)")
            return
        }
        #expect(problems == ["required commands not found in PATH: tart"])
    }

    private static func keyCheck(_ root: URL, key: String, extra: String = "") -> ReloadVerdict {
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
        return checker.check(ConfigSnapshot(path: "/etc/sand.yml", data: Data(yaml.utf8)), holdsStateLock: false)
    }

    @Test func aMissingKeyFileIsAnEnvironmentProblemThatComesRightOnceTheKeyLands() throws {
        let root = try TemporaryFolders.make("reload-key")
        let key = root.appendingPathComponent("app.pem")
        guard case .invalid(.environment, let problems) = Self.keyCheck(root, key: "app.pem") else {
            Issue.record("expected an environment problem")
            return
        }
        #expect(problems == ["[error] github github.com: Private key not found at \(key.path)."])

        try Data("not a real key".utf8).write(to: key)
        guard case .valid = Self.keyCheck(root, key: "app.pem") else {
            Issue.record("expected the candidate to pass once the key is there")
            return
        }
    }

    @Test func aMissingKeyFileNextToAnotherErrorIsAContentProblem() throws {
        let root = TemporaryFolders.path("reload-key")
        guard case .invalid(.content, _) = Self.keyCheck(root, key: "gone.pem", extra: "\n    runnerGroup: \" \"") else {
            Issue.record("expected a content problem")
            return
        }
    }

    @Test func aMissingKeyFileNextToAnUnknownKeyIsAContentProblemThatNamesBoth() throws {
        let root = TemporaryFolders.path("reload-key")
        guard case .invalid(.content, let problems) = Self.keyCheck(root, key: "gone.pem", extra: "\npollIntervall: 30s") else {
            Issue.record("expected a content problem")
            return
        }
        #expect(problems.count == 2)
        #expect(problems.last?.hasPrefix("[warning] unknown key 'pollIntervall'") == true)
    }

    @Test func aCandidateThatStartsServingOnDemandWhileAnotherHolderHasTheLockIsAProblem() throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root)
        let holder = try OnDemandStateStore.open(directory: root.appendingPathComponent("state/sand"))
        let verdict = checker(root).check(snapshot(yaml), holdsStateLock: false)
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected an environment problem, got \(verdict)")
            return
        }
        #expect(problems.first?.hasPrefix("another sand run (pid \(getpid())) runs on-demand runners on this Mac") == true)
        withExtendedLifetime(holder) {}
    }

    @Test func aProcessThatHoldsTheLockIsNotRefusedByItsOwnLock() throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root)
        let holder = try OnDemandStateStore.open(directory: root.appendingPathComponent("state/sand"))
        guard case .valid = checker(root).check(snapshot(yaml), holdsStateLock: true) else {
            Issue.record("expected the candidate to pass")
            return
        }
        withExtendedLifetime(holder) {}
    }

    @Test func theLockIsGivenBackAfterTheCheck() throws {
        let root = Self.newRoot()
        let yaml = try onDemand(root)
        guard case .valid = checker(root).check(snapshot(yaml), holdsStateLock: false) else {
            Issue.record("expected the candidate to pass")
            return
        }
        _ = try OnDemandStateStore.open(directory: root.appendingPathComponent("state/sand"))
    }
}
