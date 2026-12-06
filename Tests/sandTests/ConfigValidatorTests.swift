import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigValidatorTests {
    @Test func validConfigHasNoIssues() throws {
        let keyURL = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        let vm = Config.VM(
            source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
            hardware: nil,
            mounts: [],
            runnerCache: .copy, runnerCacheFolder: "/tmp/sand-cache",
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
        let github = GitHubProvisionerConfig(
            appId: 1,
            organization: "acme",
            repository: nil,
            privateKeyPath: keyURL.path,
            runnerName: "runner-1",
            extraLabels: nil
        )
        let runner = Config.RunnerConfig(
            name: "runner-1",
            vm: vm,
            provisioner: Config.Provisioner(type: .github, script: nil, github: github),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: Config.HealthCheck(command: "true")
        )
        let config = Config(runners: [runner])
        let issues = ConfigValidator().validate(config)
        #expect(issues == [.runnersSection])
    }

    @Test func invalidConfigReportsIssues() {
        let vm = Config.VM(
            source: Config.VMSource(type: .local, image: nil, name: "  "),
            hardware: Config.Hardware(
                ramGb: 0,
                cpuCores: 0,
                display: Config.Display(width: 0, height: 0, unit: nil, refit: nil),
                audio: nil
            ),
            mounts: [Config.DirectoryMount(hostPath: "/missing-mount", name: "bad/name", mode: .rw)],
            run: .default,
            diskSizeGb: 0,
            ssh: Config.SSH(user: "", password: "", port: 70_000, connectMaxRetries: 0)
        )
        let runner = Config.RunnerConfig(
            name: "runner-1",
            vm: vm,
            provisioner: Config.Provisioner(type: .script, script: .init(run: "  "), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: 0,
            healthCheck: Config.HealthCheck(command: "  ", interval: 0, delay: -1)
        )
        let config = Config(runners: [runner])
        let issues = ConfigValidator().validate(config)
        #expect(issues.contains(ConfigValidationIssue(severity: .warning, message: "runner runner-1: stopAfter is 0; sand will exit immediately.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.source.name is required for local sources.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.hardware.ramGb must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.hardware.cpuCores must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.hardware.display width/height must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.diskSizeGb must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.ssh.user must not be empty.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.ssh.password must not be empty unless vm.ssh.verify is required.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.ssh.port must be between 1 and 65535.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.ssh.connectMaxRetries must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.mounts.name must not contain '/'.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: provisioner.config.run must not be empty for script provisioner.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: healthCheck.command must not be empty.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: healthCheck.interval must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner runner-1: healthCheck.delay must be greater than or equal to 0.")))
    }

    @Test func duplicateRunnerNamesAreRejected() {
        let vm = Config.VM(
            source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
            hardware: nil,
            mounts: [],
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
        let provisioner = Config.Provisioner(type: .script, script: .init(run: "echo hi"), github: nil)
        let runners = [
            Config.RunnerConfig(name: "same", vm: vm, provisioner: provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil),
            Config.RunnerConfig(name: "same", vm: vm, provisioner: provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
        ]
        let config = Config(runners: runners)
        let issues = ConfigValidator().validate(config)
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runner name must be unique: same.")))
        let caseIssues = ConfigValidator().validate(Config(runners: [
            Config.RunnerConfig(name: "Same", vm: vm, provisioner: provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil),
            Config.RunnerConfig(name: "same", vm: vm, provisioner: provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
        ]))
        #expect(caseIssues.contains(ConfigValidationIssue(severity: .error, message: "runner name must be unique: same.")))
    }

    @Test func runnerNamedLikeAnyLocalSourceIsRejected() {
        func vm(_ source: Config.VMSource) -> Config.VM {
            Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard)
        }
        let localVM = vm(Config.VMSource(type: .local, image: nil, name: "golden"))
        let ociVM = vm(Config.VMSource(type: .oci, image: "golden", name: nil))
        let provisioner = Config.Provisioner(type: .script, script: .init(run: "echo hi"), github: nil)
        func runner(_ name: String, _ vm: Config.VM) -> Config.RunnerConfig {
            Config.RunnerConfig(name: name, vm: vm, provisioner: provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
        }
        func issues(_ runners: [Config.RunnerConfig]) -> [ConfigValidationIssue] {
            ConfigValidator().validate(Config(runners: runners)).filter { $0.message.contains("must differ from every local vm.source.name") }
        }
        let expected = [ConfigValidationIssue(severity: .error, message: "runner golden: runner name must differ from every local vm.source.name.")]
        // Own source and another runner's source both collide.
        #expect(issues([runner("golden", localVM)]) == expected)
        #expect(issues([runner("golden", ociVM), runner("runner-2", localVM)]) == expected)
        #expect(issues([runner("Golden", ociVM), runner("runner-2", localVM)]) == [ConfigValidationIssue(severity: .error, message: "runner Golden: runner name must differ from every local vm.source.name.")])
        // OCI image names are not tart VM names, so they never collide.
        #expect(issues([runner("golden", ociVM), runner("runner-2", ociVM)]) == [])
        #expect(issues([runner("runner-1", localVM)]) == [])
    }

    @Test func runnerGroupValidation() throws {
        let keyURL = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        func issues(repository: String?, runnerGroup: String?) -> [ConfigValidationIssue] {
            let github = GitHubProvisionerConfig(
                appId: 1,
                organization: "acme",
                repository: repository,
                privateKeyPath: keyURL.path,
                runnerName: "runner-1",
                extraLabels: nil,
                runnerGroup: runnerGroup
            )
            let runner = Config.RunnerConfig(
                name: "runner-1",
                vm: Config.VM(
                    source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
                    hardware: nil,
                    mounts: [],
                    runnerCache: .copy, runnerCacheFolder: "/tmp/sand-cache",
                    run: .default,
                    diskSizeGb: nil,
                    ssh: .standard
                ),
                provisioner: Config.Provisioner(type: .github, script: nil, github: github),
                preRun: nil,
                postRun: nil,
                stopAfter: 1,
                healthCheck: Config.HealthCheck(command: "true")
            )
            return ConfigValidator().validate(Config(runners: [runner])).withoutRunnersSectionWarning
        }
        #expect(issues(repository: nil, runnerGroup: "mac-fleet").isEmpty)
        #expect(issues(repository: nil, runnerGroup: " ").contains(ConfigValidationIssue(
            severity: .error,
            message: "runner runner-1: provisioner.config.runnerGroup must not be empty when set."
        )))
        #expect(issues(repository: "repo", runnerGroup: "mac-fleet").contains(ConfigValidationIssue(
            severity: .error,
            message: "runner runner-1: provisioner.config.runnerGroup requires organization-level registration; remove provisioner.config.repository."
        )))
    }

    @Test func aNegativeReserveIsAnErrorAndAReserveWithTheCheckOffHasNoEffect() throws {
        let runner = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }

        """
        func messages(_ extra: String) throws -> [ConfigValidationIssue] {
            ConfigValidator().validate(try Config.load(path: writeTempFile(contents: runner + extra).path)).withoutRunnersSectionWarning
        }

        let error = { (message: String) in [ConfigValidationIssue(severity: .error, message: message)] }
        #expect(try messages("host: { memory: { use: 15 } }\n") == error("host.memory.use '15' has no unit; write it as a size such as 16GB or 512MB, or a share such as 85%."))
        #expect(try messages("host: { memory: { reserve: -2GB } }\n") == error("host.memory.reserve '-2GB' is not an amount; write it as a size such as 16GB or 512MB, or a share such as 85%."))
        #expect(try messages("host: { memory: { use: 0GB } }\n") == error("host.memory.use must be more than 0."))
        #expect(try messages("host: { memory: { use: 0% } }\n") == error("host.memory.use must be more than 0."))
        #expect(try messages("host: { memory: { use: 101% } }\n") == error("host.memory.use '101%' is not a share from 0% to 100% in whole numbers."))
        #expect(try messages("host: { memory: lots }\n") == error("host.memory must be a map of use, reserve and liveCheck, or unlimited; 'lots' is neither."))
        #expect(try messages("host: { memory: { reserveGb: 2 } }\n") == error("unknown key 'host.memory.reserveGb'; did you mean 'host.memory.reserve'?"))
        #expect(try messages("host: { memroy: { reserve: 2GB } }\n") == error("unknown key 'host.memroy'; did you mean 'host.memory'?"))
        #expect(try messages("host: { memory: { reserve: 0GB } }\n").isEmpty)
        #expect(try messages("host: { memory: { use: 1%, reserve: 100% } }\n").isEmpty)
        #expect(try messages("host: { memory: Unlimited }\n").isEmpty)
        #expect(try messages("host: {}\n").isEmpty)
        #expect(try messages("host: { memory: { liveCheck: sometimes } }\n") == error("host.memory.liveCheck must be all, onDemand or off; 'sometimes' is none of them."))
        #expect(try messages("host: { disk: { reserve: 5 } }\n") == error("host.disk.reserve '5' has no unit; write it as a size such as 40GB or 1TB, or a share such as 50%."))
        #expect(try messages("host: { disk: { use: 0% } }\n") == error("host.disk.use must be more than 0."))
        #expect(try messages("host: { disk: full }\n") == error("host.disk must be a map of use and reserve, or unlimited; 'full' is neither."))
        #expect(try messages("host: { disk: { keepFreeGb: 5 } }\n") == error("unknown key 'host.disk.keepFreeGb'."))
        #expect(try messages("host: { disk: { use: 1TB, reserve: 0GB } }\n").isEmpty)
        #expect(try messages("host: { disk: unlimited }\n").isEmpty)
        #expect(try messages("host: { cores: { use: 2.5 } }\n") == error("host.cores.use '2.5' is not an amount; write it as a whole number of cores such as 6, or a share such as 75%."))
        #expect(try messages("host: { cores: { use: 0 } }\n") == error("host.cores.use must be more than 0."))
        #expect(try messages("host: { cores: many }\n") == error("host.cores must be a map of use and reserve, or unlimited; 'many' is neither."))
        #expect(try messages("host: { cores: { use: 6, reserve: 0 } }\n").isEmpty)
        #expect(try messages("host: { cores: unlimited }\n").isEmpty)
        for value in ["all", "onDemand", "off"] {
            #expect(try messages("host: { memory: { liveCheck: \(value) } }\n").isEmpty)
        }
    }

    private func parkIssues(_ yaml: String) throws -> [ConfigValidationIssue] {
        let config = try Config.load(path: writeTempFile(contents: yaml).path)
        return ConfigValidator().validate(config).filter { $0.message.contains("park") }
    }

    private static let scriptRunner = "vm: { source: { type: local, name: golden } }, provisioner: { type: script, config: { run: \"true\" } }"

    @Test func parkKeysAreValidated() throws {
        let found = try parkIssues("""
            defaults:
              parkAfter: 0
            runnerTypes:
              - { name: a, vm: { source: { type: local, name: golden } }, parkAfter: -1 }
              - { name: b, vm: { source: { type: local, name: golden } }, parkAfter: 1.5 }
              - { name: c, vm: { source: { type: local, name: golden } }, parkFor: x }
              - { name: d, vm: { source: { type: local, name: golden } }, parkAfter: 4, parkFor: 2h }
              - { name: e, vm: { source: { type: local, name: golden } }, parkAfter: never }
              - { name: f, vm: { source: { type: local, name: golden } }, parkFor: reload }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
            runners:
              - { name: mac, \(Self.scriptRunner), parkAfter: soon }
              - { name: lin, \(Self.scriptRunner), parkAfter: 1, parkFor: 1d }
            """)

        #expect(found == [
            .init(severity: .error, message: "runner mac: parkAfter must be a whole number greater than 0 or never, not 'soon'."),
            .init(severity: .error, message: "defaults: parkAfter must be a whole number greater than 0 or never, not '0'."),
            .init(severity: .error, message: "runnerType a: parkAfter must be a whole number greater than 0 or never, not '-1'."),
            .init(severity: .error, message: "runnerType b: parkAfter must be a whole number greater than 0 or never, not '1.5'."),
            .init(severity: .error, message: "runnerType c: parkFor must be reload or an interval, not 'x'. An interval is \(ConfigDuration.acceptedForms)"),
        ])
    }

    @Test func parkKeysWarnWithStopAfterAndNever() throws {
        let found = try parkIssues("""
            defaults:
              parkAfter: never
              parkFor: 1h
            runnerTypes:
              - { name: a, vm: { source: { type: local, name: golden } }, parkFor: 30m }
              - { name: b, vm: { source: { type: local, name: golden } }, parkAfter: 3, parkFor: 30m }
              - { name: c, vm: { source: { type: local, name: golden } }, stopAfter: 10, parkAfter: 4, parkFor: 30m }
              - { name: d, vm: { source: { type: local, name: golden } }, stopAfter: 10 }
              - { name: e, vm: { source: { type: local, name: golden } }, parkAfter: never }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
            runners:
              - { name: mac, \(Self.scriptRunner), stopAfter: 2, parkFor: 10m }
              - { name: lin, \(Self.scriptRunner), parkAfter: never, parkFor: 10m }
              - { name: box, \(Self.scriptRunner), stopAfter: 2 }
              - { name: run, \(Self.scriptRunner), stopAfter: 2, parkAfter: never }
            """)

        let retried = "parkAfter is never, so a failed run under stopAfter is tried again for as long as it fails, and sand runs until its stopAfter runs have finished."
        #expect(found == [
            .init(severity: .warning, message: "runner lin: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runner run: \(retried)"),
            .init(severity: .warning, message: "defaults: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType a: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType d: \(retried)"),
        ])
    }
}
