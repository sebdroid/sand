import Foundation
import Testing
import Yams
@testable import sand

struct ConfigSafetyTests {
    private func runner(mounts: [Config.DirectoryMount], cache: Config.Cache? = nil) -> Config.RunnerConfig {
        Config.RunnerConfig(
            name: "runner-1",
            vm: Config.VM(
                source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
                hardware: nil,
                mounts: mounts,
                cache: cache,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard
            ),
            provisioner: Config.Provisioner(type: .script, script: Config.Provisioner.Script(run: "true"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: nil
        )
    }

    private func warnings(_ config: Config) -> [String] {
        ConfigValidator().validate(config).filter { $0.severity == .warning }.map(\.message)
    }

    private func mountTempDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test func mountWithoutModeDecodesAsNil() throws {
        let yaml = """
        runners:
          - name: r
            vm:
              source:
                type: oci
                image: img
              mounts:
                - host: /tmp/a
                - host: /tmp/b
                  mode: ro
            provisioner:
              type: script
              config:
                run: "true"
        """
        let config = try YAMLDecoder().decode(Config.self, from: yaml)
        let modes = config.runners[0].vm.mounts.map(\.mode)
        #expect(modes == [nil, .ro])
    }

    @Test func mountWithoutModeWarns() throws {
        let host = try mountTempDirectory()
        let config = Config(runners: [runner(mounts: [.init(hostPath: host, name: "data", mode: nil)])])
        let messages = warnings(config)
        #expect(messages.contains { $0.contains("vm.mounts data has no mode and defaults to rw") })
    }

    @Test func explicitModesDoNotWarn() throws {
        let host = try mountTempDirectory()
        let config = Config(runners: [runner(mounts: [
            .init(hostPath: host, name: "rw", mode: .rw),
            .init(hostPath: host, name: "ro", mode: .ro),
        ])])
        #expect(warnings(config).isEmpty)
    }
}
