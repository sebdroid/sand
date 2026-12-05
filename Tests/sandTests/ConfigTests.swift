import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigTests {
    @Test func parsesConfigAndExpandsPaths() throws {
        let yaml = """
        runners:
          - name: runner-1
            stopAfter: 1
            vm:
              source:
                type: local
                name: my-vm
              hardware:
                ramGb: 4
                display:
                  width: 1920
                  height: 1200
                  unit: px
                  refit: true
              mounts:
                - host: ~/cache
                  mode: ro
              run:
                noGraphics: false
                noClipboard: true
                nested: true
                rootDiskOpts: caching=cached,sync=none
              diskSizeGb: 80
              ssh:
                user: admin
                password: admin
                port: 22
                connectMaxRetries: 20
            provisioner:
              type: github
              config:
                appId: 42
                organization: acme
                repository: repo
                privateKeyPath: ~/key.pem
                runnerName: runner-1
                extraLabels: [fast, arm64]
            preRun: |
              echo "pre-run"
            postRun: |
              echo "post-run"
            healthCheck:
              command: "pgrep -f run.sh"
              interval: 15
              delay: 45
        """
        let url = try writeTempFile(contents: yaml)
        let config = try Config.load(path: url.path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(config.runners.count == 1)
        #expect(config.runners.first?.stopAfter == 1)
        #expect(config.runners.first?.vm.hardware?.ramGb == 4)
        #expect(config.runners.first?.vm.source.type == .local)
        #expect(config.runners.first?.vm.source.resolvedSource == "my-vm")
        #expect(config.runners.first?.vm.mounts.first?.hostPath == "\(home)/cache")
        #expect(Config.resolveMountName(
            hostPath: config.runners.first?.vm.mounts.first?.hostPath ?? "",
            name: config.runners.first?.vm.mounts.first?.name
        ) == "cache")
        #expect(config.runners.first?.vm.mounts.first?.mode == .ro)
        #expect(config.runners.first?.vm.run.noGraphics == false)
        #expect(config.runners.first?.vm.run.noClipboard == true)
        #expect(config.runners.first?.vm.run.nested == true)
        #expect(config.runners.first?.vm.run.rootDiskOpts == "caching=cached,sync=none")
        #expect(config.runners.first?.vm.diskSizeGb == 80)
        #expect(config.runners.first?.vm.ssh.user == "admin")
        #expect(config.runners.first?.vm.ssh.password == "admin")
        #expect(config.runners.first?.vm.ssh.port == 22)
        #expect(config.runners.first?.vm.ssh.connectMaxRetries == 20)
        #expect(config.runners.first?.vm.hardware?.display?.refit == true)
        #expect(config.runners.first?.provisioner.type == .github)
        #expect(config.runners.first?.provisioner.github?.organization == "acme")
        #expect(config.runners.first?.provisioner.github?.repository == "repo")
        #expect(config.runners.first?.provisioner.github?.extraLabels ?? [] == ["fast", "arm64"])
        #expect(config.runners.first?.provisioner.github?.privateKeyPath?.hasPrefix(home) ?? false)
        #expect(config.runners.first?.preRun?.contains("pre-run") ?? false)
        #expect(config.runners.first?.postRun?.contains("post-run") ?? false)
        #expect(config.runners.first?.healthCheck?.command == "pgrep -f run.sh")
        #expect(config.runners.first?.healthCheck?.interval == 15)
        #expect(config.runners.first?.healthCheck?.delay == 45)
    }

    @Test func scriptProvisioner() throws {
        let yaml = """
        runners:
          - name: runner-1
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
              ssh:
                user: runner
                password: secret
                port: 2222
            provisioner:
              type: script
              config:
                run: |
                  echo "Hello World"
                  sleep 1
            healthCheck:
              command: "true"
        """
        let url = try writeTempFile(contents: yaml)
        let config = try Config.load(path: url.path)
        #expect(config.runners.count == 1)
        #expect(config.runners.first?.vm.hardware == nil)
        #expect(config.runners.first?.vm.source.type == .oci)
        #expect(config.runners.first?.vm.source.resolvedSource == "ghcr.io/acme/vm:latest")
        #expect(config.runners.first?.vm.run.noGraphics == true)
        #expect(config.runners.first?.vm.run.noClipboard == false)
        #expect(config.runners.first?.vm.run.nested == false)
        #expect(config.runners.first?.vm.run.rootDiskOpts == nil)
        #expect(config.runners.first?.vm.ssh.user == "runner")
        #expect(config.runners.first?.vm.ssh.password == "secret")
        #expect(config.runners.first?.vm.ssh.port == 2222)
        #expect(config.runners.first?.vm.ssh.connectMaxRetries == nil)
        #expect(config.runners.first?.provisioner.type == .script)
        #expect(config.runners.first?.provisioner.script?.run.contains("Hello World") ?? false)
        #expect(config.runners.first?.healthCheck?.interval == 30)
        #expect(config.runners.first?.healthCheck?.delay == 60)
    }

    @Test func explicitRunnersConfig() throws {
        let yaml = """
        runners:
          - name: runner-a
            vm:
              source:
                type: local
                name: vm-a
              ssh:
                user: admin
                password: admin
                port: 22
            provisioner:
              type: script
              config:
                run: echo "A"
            healthCheck:
              command: "true"
          - name: runner-b
            stopAfter: 2
            vm:
              source:
                type: local
                name: vm-b
              ssh:
                user: admin
                password: admin
                port: 22
            provisioner:
              type: script
              config:
                run: echo "B"
        """
        let url = try writeTempFile(contents: yaml)
        let config = try Config.load(path: url.path)
        #expect(config.runners.count == 2)
        #expect(config.runners.first?.name == "runner-a")
        #expect(config.runners.first?.vm.source.resolvedSource == "vm-a")
        #expect(config.runners.last?.stopAfter == 2)
        #expect(config.runners.last?.vm.source.resolvedSource == "vm-b")
        #expect(config.runners.first?.healthCheck?.command == "true")
    }

    @Test func runnerGroupDecodes() throws {
        let yaml = """
        runners:
          - name: runner-1
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
              ssh:
                user: admin
                password: admin
            provisioner:
              type: github
              config:
                appId: 42
                organization: acme
                privateKeyPath: ~/key.pem
                runnerName: runner-1
                runnerGroup: mac-fleet
        """
        let config = try Config.load(path: writeTempFile(contents: yaml).path)
        #expect(config.runners.first?.provisioner.github?.runnerGroup == "mac-fleet")
    }

    @Test func fixturesLoad() throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures")
        let files = try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { $0.hasSuffix(".yml") }
        #expect(!files.isEmpty)
        for file in files {
            #expect(throws: Never.self, "\(file)") { try Config.load(path: fixtures.appendingPathComponent(file).path) }
        }
    }

    @Test func theMemoryKeysParseWithTheirDefaultsAndExpandedKeepsThem() throws {
        let runner = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """
        let plain = try Config.load(path: writeTempFile(contents: runner).path)
        #expect(plain.hostMemoryReserveGb == nil && plain.memoryCheck == nil)
        #expect(plain.resolvedHostMemoryReserveGb == HostMemory.defaultReserveGb && plain.resolvedMemoryCheck)

        let set = try Config.load(path: writeTempFile(contents: runner + "\nhostMemoryReserveGb: 4\nmemoryCheck: false\n").path)
        #expect(set.hostMemoryReserveGb == 4 && set.memoryCheck == false)
        #expect(set.resolvedHostMemoryReserveGb == 4 && !set.resolvedMemoryCheck)
        #expect(set.keyIssues.isEmpty)

        #expect(throws: (any Error).self) { try Config.load(path: writeTempFile(contents: runner + "\nhostMemoryReserveGb: 2.5\n").path) }
    }

    @Test func theFullFixturesSetBothMemoryKeys() throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures")
        let runners = try Config.load(path: fixtures.appendingPathComponent("sample_full_config.yml").path)
        let types = try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path)

        #expect(runners.hostMemoryReserveGb == 0 && runners.memoryCheck == true)
        #expect(types.hostMemoryReserveGb == 4 && types.memoryCheck == true)
    }
}
