import ArgumentParser
import Foundation
import Testing
@testable import sand

struct CLIExitCodeTests {
    private func writeConfig(_ yaml: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("sand.yml").path
        try yaml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func runnerYAML(name: String = "slot") -> String {
        """
        runners:
          - name: "\(name)"
            vm:
              source:
                type: local
                name: golden
            provisioner:
              type: script
              config:
                run: "true"
        """
    }

    @Test func validateExitsOneWhenConfigHasValidationErrors() throws {
        let path = try writeConfig(runnerYAML(name: ""))
        var command = try Validate.parse(["--config", path])
        #expect(throws: ExitCode(1)) { try command.run() }
    }

    @Test func validateReportsKeyPathForLoadErrors() throws {
        let yaml = """
        runners:
          - name: slot
            vm:
              source:
                type: local
                name: golden
              ssh:
                port: abc
            provisioner:
              type: script
              config:
                run: "true"
        """
        let path = try writeConfig(yaml)
        var command = try Validate.parse(["--config", path])
        let error = #expect(throws: ValidationError.self) { try command.run() }
        #expect(String(describing: error!).contains("runners[0].vm.ssh.port"))
    }

    @Test func describeLoadErrorNamesTheFailingKey() throws {
        let yaml = """
        runners:
          - name: slot
            vm:
              source:
                type: oci
            provisioner:
              type: script
              config:
                run: "true"
        """
        let path = try writeConfig(yaml)
        do {
            _ = try Config.load(path: path)
            Issue.record("expected load to fail")
        } catch {
            #expect(Config.describeLoadError(error).contains("runners[0].vm.source.image: OCI source requires image"))
        }
    }

    @Test func describeLoadErrorForMalformedYAMLIsNotGeneric() throws {
        let path = try writeConfig("runners: [")
        do {
            _ = try Config.load(path: path)
            Issue.record("expected load to fail")
        } catch {
            let message = Config.describeLoadError(error)
            #expect(!message.isEmpty)
            #expect(!message.contains("The operation couldn"))
        }
    }
}
