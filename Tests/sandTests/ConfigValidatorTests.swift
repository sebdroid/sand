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
            cache: Config.Cache(hostPath: "/tmp/sand-cache", name: nil),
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
        #expect(issues.isEmpty)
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
            cache: nil,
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
            cache: nil,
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
            Config.VM(source: source, hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard)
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

    @Test func runnerCacheValidation() throws {
        let cacheFile = try writeTempFile(contents: "not-a-directory")
        let vm = Config.VM(
            source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
            hardware: nil,
            mounts: [],
            cache: Config.Cache(hostPath: cacheFile.path, name: "bad/cache"),
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
        let runner = Config.RunnerConfig(
            name: "runner-1",
            vm: vm,
            provisioner: Config.Provisioner(type: .script, script: .init(run: "echo ok"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: nil
        )
        let issues = ConfigValidator().validate(Config(runners: [runner]))
        #expect(issues.contains(ConfigValidationIssue(
            severity: .warning,
            message: "runner runner-1: vm.cache is set but provisioner is not github; cache will be ignored."
        )))
        #expect(issues.contains(ConfigValidationIssue(
            severity: .warning,
            message: "runner runner-1: vm.cache.name is ignored; the runner cache stays on the host and is copied into each VM."
        )))
        #expect(issues.contains(ConfigValidationIssue(
            severity: .error,
            message: "runner runner-1: vm.cache.host must be a directory: \(cacheFile.path)."
        )))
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
                    cache: Config.Cache(hostPath: "/tmp/sand-cache", name: nil),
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
            return ConfigValidator().validate(Config(runners: [runner]))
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
}
