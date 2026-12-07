import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigValidatorTests {
    @Test func validConfigHasNoIssues() throws {
        let keyURL = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        let config = try Config.load(data: Data((ConfigYAML.githubWarm(
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy }",
            key: "privateKeyPath: \(keyURL.path)",
            typeKeys: ["stopAfter: 1", "healthCheck: { command: \"true\" }"]
        ) + "host: { caches: { runner: /tmp/sand-cache } }\n").utf8))
        #expect(ConfigValidator().validate(config) == [])
    }

    @Test func invalidConfigReportsIssues() throws {
        let config = try Config.load(data: Data(ConfigYAML.script(
            vm: """
            { source: { type: local, name: "  " }, hardware: { ramGb: 0, cpuCores: 0, display: { width: 0, height: 0 } }, \
            mounts: [{ host: /missing-mount, name: bad/name, mode: rw }], diskSizeGb: 0, \
            ssh: { user: "", password: "", port: 70000, connectMaxRetries: 0 } }
            """,
            run: "  ",
            typeKeys: ["healthCheck: { command: \"  \", interval: 0, delay: -1 }"]
        ).utf8))
        let issues = ConfigValidator().validate(config)
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.source.name is required for local sources.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.hardware.ramGb must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.hardware.cpuCores must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.hardware.display width/height must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.diskSizeGb must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.ssh.user must not be empty.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.ssh.password must not be empty unless vm.ssh.verify is required.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.ssh.port must be between 1 and 65535.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.ssh.connectMaxRetries must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: vm.mounts.name must not contain '/'.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "script slot: run must not be empty.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: healthCheck.command must not be empty.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: healthCheck.interval must be greater than 0.")))
        #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "runnerType box: healthCheck.delay must be greater than or equal to 0.")))
    }

    @Test func aNegativeReserveIsAnErrorAndAReserveWithTheCheckOffHasNoEffect() throws {
        func messages(_ extra: String) throws -> [ConfigValidationIssue] {
            ConfigValidator().validate(try Config.load(path: writeTempFile(contents: ConfigYAML.script() + extra).path))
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
              - { name: mac, vm: { source: { type: local, name: golden } }, parkAfter: soon }
              - { name: lin, vm: { source: { type: local, name: golden } }, parkAfter: 1, parkFor: 1d }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
            """)

        #expect(found == [
            .init(severity: .error, message: "defaults: parkAfter must be a whole number greater than 0 or never, not '0'."),
            .init(severity: .error, message: "runnerType a: parkAfter must be a whole number greater than 0 or never, not '-1'."),
            .init(severity: .error, message: "runnerType b: parkAfter must be a whole number greater than 0 or never, not '1.5'."),
            .init(severity: .error, message: "runnerType c: parkFor must be reload or an interval, not 'x'. An interval is \(ConfigDuration.acceptedForms)"),
            .init(severity: .error, message: "runnerType mac: parkAfter must be a whole number greater than 0 or never, not 'soon'."),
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
              - { name: mac, vm: { source: { type: local, name: golden } }, stopAfter: 2, parkAfter: 3, parkFor: 10m }
              - { name: lin, vm: { source: { type: local, name: golden } }, parkAfter: never, parkFor: 10m }
              - { name: box, vm: { source: { type: local, name: golden } }, stopAfter: 2, parkAfter: 3 }
              - { name: run, vm: { source: { type: local, name: golden } }, stopAfter: 2, parkAfter: never }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
            """)

        let retried = "parkAfter is never, so a failed run under stopAfter is tried again for as long as it fails, and sand runs until its stopAfter runs have finished."
        #expect(found == [
            .init(severity: .warning, message: "defaults: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType a: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType d: \(retried)"),
            .init(severity: .warning, message: "runnerType lin: parkFor has no effect, since parkAfter is never."),
            .init(severity: .warning, message: "runnerType run: \(retried)"),
        ])
    }
}
