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

    private func shareIssues(
        share: Bool? = true,
        shareLayout: RunnerShare.Layout? = nil,
        github: Bool = true,
        host: String = "/tmp/sand-cache",
        guest: String? = "macos",
        mounts: [Config.DirectoryMount] = []
    ) throws -> [ConfigValidationIssue] {
        let keyURL = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        let provisioner = github
            ? Config.Provisioner(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "acme", repository: nil, privateKeyPath: keyURL.path, runnerName: "runner-1", extraLabels: nil))
            : Config.Provisioner(type: .script, script: .init(run: "run.sh"), github: nil)
        let runner = Config.RunnerConfig(
            name: "runner-1",
            vm: Config.VM(
                source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
                hardware: nil,
                mounts: mounts,
                cache: Config.Cache(hostPath: host, name: nil, share: share, shareLayout: shareLayout),
                run: .default,
                diskSizeGb: nil,
                ssh: .standard,
                guest: guest
            ),
            provisioner: provisioner,
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: Config.HealthCheck(command: "true")
        )
        return ConfigValidator().validate(Config(runners: [runner]))
    }

    @Test func cacheShareRules() throws {
        let cache = try TemporaryFolders.make("cache")
        let inside = cache.appendingPathComponent("inside")
        let parent = cache.deletingLastPathComponent().path

        #expect(try shareIssues() == [])
        #expect(try shareIssues(github: false) == [
            .init(severity: .error, message: "runner runner-1: vm.cache.share needs a github provisioner; a script runner installs no Actions runner.")
        ])
        #expect(try shareIssues(share: false, github: false) == [
            .init(severity: .warning, message: "runner runner-1: vm.cache is set but provisioner is not github; cache will be ignored.")
        ])
        #expect(try shareIssues(mounts: [.init(hostPath: "/tmp/tools", name: "Sand-Actions-Runner", mode: .ro)]) == [
            .init(severity: .error, message: "runner runner-1: vm.mounts name Sand-Actions-Runner is the name of the runner share while vm.cache.share is on; give the mount another name.")
        ])
        #expect(try shareIssues(share: false, mounts: [.init(hostPath: "/tmp/tools", name: "sand-actions-runner", mode: .ro)]) == [])
        #expect(try shareIssues(host: "/tmp/a:b") == [
            .init(severity: .error, message: "runner runner-1: vm.cache.host must not contain ':' while vm.cache.share is on, because tart run --dir reads ':' as a separator: /tmp/a:b.")
        ])
        #expect(try shareIssues(guest: nil) == [
            .init(severity: .warning, message: "runner runner-1: vm.cache.share: sand cannot tell whether this VM boots macOS or Linux before it starts (vm.guest is not set), so it copies the runner in until it can. Set vm.guest to use the share from the first boot.")
        ])

        let containing = [Config.DirectoryMount(hostPath: parent, name: "all", mode: .rw)]
        #expect(try shareIssues(host: cache.path, guest: "linux", mounts: containing) == [
            .init(severity: .error, message: "runner runner-1: vm.mounts \(parent) is writable and contains the runner cache \(cache.path), whose unpacked runner vm.cache.share hands to later VMs; a job could change the runner they run. Set mode: ro, or move vm.cache.host elsewhere.")
        ])
        #expect(try shareIssues(share: false, host: cache.path, guest: "linux", mounts: containing) == [
            .init(severity: .warning, message: "runner runner-1: vm.mounts \(parent) is writable and contains the runner cache \(cache.path); a job could plant a runner tarball that later runs trust. Set mode: ro, or move vm.cache.host elsewhere.")
        ])
        let within = [Config.DirectoryMount(hostPath: inside.path, name: "inside", mode: .rw)]
        #expect(try shareIssues(host: cache.path, guest: "linux", mounts: within) == [
            .init(severity: .error, message: "runner runner-1: vm.mounts \(inside.path) is writable and inside the runner cache \(cache.path), whose unpacked runner vm.cache.share hands to later VMs; a job could change the runner they run. Set mode: ro, or move the mount out of vm.cache.host.")
        ])
        #expect(try shareIssues(share: false, host: cache.path, guest: "linux", mounts: within) == [])
        #expect(try shareIssues(host: cache.path, mounts: [.init(hostPath: parent, name: "all", mode: .ro)]) == [])

        let writable = [Config.DirectoryMount(hostPath: "/tmp/data", name: "data", mode: .rw)]
        #expect(try shareIssues(mounts: writable) == [
            .init(severity: .error, message: "runner runner-1: vm.mounts /tmp/data is writable while vm.cache.share is on; a macOS guest sees it on the same shared device as the runner, so a job might link a runner file into it and change what later VMs run. Set mode: ro, or turn vm.cache.share off for this VM.")
        ])
        #expect(try shareIssues(guest: "linux", mounts: writable) == [])
        #expect(try shareIssues(share: false, mounts: writable) == [])
    }

    @Test func shareLayoutNeedsTheShare() throws {
        let refused = ConfigValidationIssue(severity: .error, message: "runner runner-1: vm.cache.shareLayout needs vm.cache.share: true, because it only chooses how the guest puts the shared runner together.")
        for layout in RunnerShare.Layout.allCases {
            #expect(try shareIssues(shareLayout: layout) == [])
            #expect(try shareIssues(shareLayout: layout, guest: "linux") == [])
            #expect(try shareIssues(share: false, shareLayout: layout) == [refused])
            #expect(try shareIssues(share: nil, shareLayout: layout) == [refused])
        }
        #expect(try shareIssues(share: nil) == [])
        #expect(try shareIssues(share: false, shareLayout: .copy, github: false) == [
            .init(severity: .warning, message: "runner runner-1: vm.cache is set but provisioner is not github; cache will be ignored."),
            refused,
        ])
    }

    @Test func shareLayoutLoadsEachValueAndRefusesOthers() throws {
        func yaml(_ value: String) -> String {
            """
            runners:
              - name: slot
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                  cache: { host: /tmp/sand-cache, share: true, shareLayout: \(value) }
                provisioner: { type: script, config: { run: "true" } }
            """
        }
        for layout in RunnerShare.Layout.allCases {
            let config = try Config.load(path: writeTempFile(contents: yaml(layout.rawValue), suffix: ".yml").path)
            #expect(config.runners.first?.vm.cache?.shareLayout == layout)
            #expect(config.runners.first?.vm.cache?.runnerShareLayout == layout)
        }
        let path = try writeTempFile(contents: yaml("full"), suffix: ".yml").path
        let failure = #expect(throws: CommandFailure.self) { try Config.loadForCommand(path: path) }
        #expect(failure?.problems == ["\(path): runners[0].vm.cache.shareLayout: expected mixed, copy or links, found full"])
    }

    @Test func theFullFixtureSetsShareToNoEffect() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/sample_full_config.yml")
        let text = try String(contentsOf: fixture, encoding: .utf8)
        let keys = "        share: false\n        shareLayout: null\n"
        #expect(text.contains(keys))
        let without = try writeTempFile(contents: text.replacingOccurrences(of: keys, with: ""), suffix: ".yml")
        let withKey = try Config.load(path: fixture.path)
        #expect(withKey.keyIssues == [])
        #expect(withKey.runners.compactMap { $0.vm.cache?.share } == [false])
        #expect(withKey.runners.allSatisfy { $0.vm.cache?.shareLayout == nil })
        #expect(ConfigValidator().validate(withKey).map(\.message) == ConfigValidator().validate(try Config.load(path: without.path)).map(\.message))
    }

    @Test func aNegativeReserveIsAnErrorAndAReserveWithTheCheckOffHasNoEffect() throws {
        let runner = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }

        """
        func messages(_ extra: String) throws -> [ConfigValidationIssue] {
            ConfigValidator().validate(try Config.load(path: writeTempFile(contents: runner + extra).path))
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
              - { name: c, vm: { source: { type: local, name: golden } }, stopAfter: 10, parkAfter: 4 }
              - { name: e, vm: { source: { type: local, name: golden } }, parkAfter: never }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
            runners:
              - { name: mac, \(Self.scriptRunner), stopAfter: 2, parkFor: 10m }
              - { name: lin, \(Self.scriptRunner), parkAfter: never, parkFor: 10m }
              - { name: box, \(Self.scriptRunner), stopAfter: 2 }
            """)

        #expect(found == [
            .init(severity: .warning, message: "runner mac: parkAfter and parkFor have no effect with stopAfter, whose first failed run already ends sand."),
            .init(severity: .warning, message: "runner lin: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "defaults: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType a: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType c: parkAfter and parkFor have no effect with stopAfter, whose first failed run already ends sand."),
        ])
    }
}
