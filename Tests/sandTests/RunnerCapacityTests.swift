import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RunnerCapacityTests {
    private let key: String

    init() throws {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        key = url.path
    }

    private func entry(_ name: String, _ extra: String = "", provisioner: String? = nil) -> String {
        """
          - name: \(name)
            vm: { source: { type: local, name: golden } }
            provisioner: \(provisioner ?? "{ type: github, config: { appId: 1, organization: acme, privateKeyPath: \(key), runnerName: \(name) } }")
        \(extra.isEmpty ? "" : "    \(extra)\n")
        """
    }

    private func load(_ entries: String...) throws -> Config {
        try Config.load(path: writeTempFile(contents: "runners:\n" + entries.joined()).path)
    }

    private func messages(_ entries: String...) throws -> [String] {
        let config = try Config.load(path: writeTempFile(contents: "runners:\n" + entries.joined()).path)
        return ConfigValidator().validate(config).withoutRunnersSectionWarning.map(\.message)
    }

    @Test func newKeysDecodeAndDefaultToTodaysWarmRunner() throws {
        let config = try load(entry("plain"), entry("burst", "warm: 1\n    maxRunners: 2\n    idleTimeout: 10m"))
        #expect(config.keyIssues.isEmpty)
        #expect(config.runners[0].warm == nil)
        #expect(config.runners[0].resolvedWarm == 1)
        #expect(config.runners[0].resolvedMaxRunners == 1)
        #expect(!config.runners[0].isOnDemand)
        #expect(config.runners[1].warm == 1)
        #expect(config.runners[1].maxRunners == 2)
        #expect(config.runners[1].idleTimeout == "10m")
        #expect(config.runners[1].isOnDemand)
    }

    @Test func eachRunnersEntryWithAGitHubProvisionerIsARoute() throws {
        let yaml = """
        runners:
          - name: mac
            vm: { source: { type: local, name: golden }, guest: macos }
            warm: 0
            provisioner:
              type: github
              config:
                serverUrl: https://example.ghe.com
                appId: 1
                organization: acme
                repository: app
                privateKeyPath: \(key)
                runnerName: mac
                extraLabels: [xcode]
        \(entry("lint", provisioner: "{ type: script, config: { run: \"true\" } }"))
        """
        let routes = try Config.load(path: writeTempFile(contents: yaml).path).routes()
        #expect(routes.count == 1)
        #expect(routes.first?.label == "runner mac")
        #expect(routes.first?.server == "example.ghe.com")
        #expect(routes.first?.targets == ["acme/app"])
        #expect(routes.first?.labels == ["self-hosted", "macOS", "ARM64", "sand", "xcode"])
        #expect(routes.first?.warm == 0)
        #expect(routes.first?.maxRunners == 1)
        #expect(routes.first?.idleTimeout == "5m")
        #expect(routes.first?.isOnDemand == true)
    }

    @Test func badCapacityValuesAreErrors() throws {
        let found = try messages(
            entry("a", "warm: 2"),
            entry("b", "maxRunners: 0"),
            entry("c", "warm: 0\n    idleTimeout: soon"),
            entry("d", "warm: 0\n    stopAfter: 3"),
            entry("e", "maxRunners: 2", provisioner: "{ type: script, config: { run: \"true\" } }"),
            entry("f", "warm: 0", provisioner: "{ type: github, config: { appId: 1, organization: acme, privateKeyPath: \(key), runnerName: f, registration: token } }"),
            entry("g", "maxRunners: 1\n    idleTimeout: 10m")
        )
        #expect(found.contains("runner a: warm must be 0 or 1, not 2."))
        #expect(found.contains("runner b: maxRunners must be greater than 0."))
        #expect(found.contains("runner c: idleTimeout must be an interval, not 'soon'. An interval is \(ConfigDuration.acceptedForms)"))
        #expect(found.contains("runner d: stopAfter cannot be combined with on-demand VMs (warm: 0, maxRunners: 1); remove one of them."))
        #expect(found.contains("runner e: on-demand VMs (warm: 1, maxRunners: 2) need a github provisioner; a script runner has no job queue to read."))
        #expect(found.contains("runner f: on-demand VMs (warm: 0, maxRunners: 1) need provisioner.config.registration: jit."))
        #expect(found.contains("runner g: idleTimeout has no effect, since this entry keeps 1 warm and boots none on demand."))
    }

    @Test func oneWarmAndOneOnDemandIsValid() throws {
        #expect(try messages(entry("burst", "warm: 1\n    maxRunners: 2\n    idleTimeout: 10m")) == [])
    }

    @Test func anOnDemandEntryGuardsItsVMNames() throws {
        let found = try messages(entry("mac", "warm: 0"), entry("MAC-od1"))
        #expect(found.contains("runner MAC-od1 is named 'MAC-od1', which could clash with the on-demand VMs of mac (mac-od<n>); rename one of them."))
        #expect(!(try messages(entry("mac"), entry("mac-od1"))).contains { $0.contains("could clash") })
    }

    @Test func sandRunAcceptsOnDemandCapacityAndRunnerTypes() throws {
        let mixed = try load(entry("mac", "warm: 0"), entry("plain"))
        #expect(Run.nothingToServe(mixed) == nil)
        let plan = RunPlan(config: mixed, only: [], guest: { $0.guestOverride })
        #expect(plan.servesOnDemand)
        #expect(plan.warm.map(\.config.name) == ["plain"])

        let owner = try Config.load(path: writeTempFile(contents: ownerExampleYAML).path)
        #expect(Run.nothingToServe(owner) == nil)
        let ownerPlan = RunPlan(config: owner, only: [], guest: { $0.guestOverride })
        #expect(ownerPlan.servesOnDemand)
        #expect(ownerPlan.warm.map(\.config.name) == ["macos-15-warm1", "lint-1"])
    }

    @Test func fixturesRunAsBefore() throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures")
        for file in try FileManager.default.contentsOfDirectory(atPath: fixtures.path) where file.hasPrefix("sample_") && file.hasSuffix(".yml") {
            let config = try Config.load(path: fixtures.appendingPathComponent(file).path)
            guard config.runnerTypes.isEmpty else {
                continue
            }
            let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })
            #expect(!plan.servesOnDemand, "\(file)")
            #expect(plan.warm.map(\.config.name) == config.runners.map(\.name), "\(file)")
            #expect(config.runners.allSatisfy { !$0.isOnDemand }, "\(file)")
        }
    }
}
