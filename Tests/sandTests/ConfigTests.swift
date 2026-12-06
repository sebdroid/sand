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

    @Test func theHostSectionParsesWithItsDefaultsAndExpandedKeepsIt() throws {
        let runner = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """
        let mac = HostFacts(physicalMb: 24576)
        let plain = try Config.load(path: writeTempFile(contents: runner).path)
        #expect(plain.host == nil)
        #expect(plain.memoryLimit(on: mac) == MemoryLimit(physicalMb: 24576, useMb: nil, reserveMb: 2048))
        #expect(plain.memoryLimit(on: mac)?.budgetMb == 22528)

        let set = try Config.load(path: writeTempFile(contents: runner + "\nhost:\n  memory:\n    use: 15GB\n    reserve: 512 mb\n").path)
        #expect(set.host == HostConfig(memory: .limited(.init(use: "15GB", reserve: "512 mb"))))
        #expect(set.memoryLimit(on: mac) == MemoryLimit(physicalMb: 24576, useMb: 15360, reserveMb: 512))
        #expect(set.keyIssues.isEmpty)

        let share = try Config.load(path: writeTempFile(contents: runner + "\nhost: { memory: { use: 85%, reserve: 0GB } }\n").path)
        #expect(share.memoryLimit(on: mac) == MemoryLimit(physicalMb: 24576, useMb: 20889, reserveMb: 0))

        let unlimited = try Config.load(path: writeTempFile(contents: runner + "\nhost: { memory: unlimited }\n").path)
        #expect(unlimited.host?.memory == .unlimited)
        #expect(unlimited.memoryLimit(on: mac) == nil && !unlimited.limitsMemory)

        for (written, check) in [("all", LiveCheck.all), ("onDemand", .onDemand), ("off", .off)] {
            let live = try Config.load(path: writeTempFile(contents: runner + "\nhost:\n  memory:\n    liveCheck: \(written)\n").path)
            #expect(live.memoryLimit(on: mac)?.liveCheck == check)
        }
        #expect(plain.memoryLimit(on: mac)?.liveCheck == .all)

        let numbers = try Config.load(path: writeTempFile(contents: runner + "\nhost: { memory: { use: 15, reserve: 2.5 } }\n").path)
        #expect(numbers.host?.memory?.limits == .init(use: "15", reserve: "2.5"))
    }

    @Test func theOldMemoryKeysAreUnknownTopLevelKeys() throws {
        let runner = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        hostMemoryReserveGb: 4
        memoryCheck: false
        """
        let config = try Config.load(path: writeTempFile(contents: runner).path)

        #expect(config.keyIssues.map(\.message) == ["unknown key 'hostMemoryReserveGb'.", "unknown key 'memoryCheck'."])
        #expect(config.keyIssues.allSatisfy { $0.severity == .warning })
        #expect(config.memoryLimit(on: HostFacts(physicalMb: 16384))?.reserveMb == 2048)
    }

    @Test func theFullFixturesSetTheHostSection() throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures")
        let runners = try Config.load(path: fixtures.appendingPathComponent("sample_full_config.yml").path)
        let types = try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let caches = HostConfig.Caches(runner: "\(home)/.cache/sand/actions-runner", tools: "\(home)/.cache/sand/tool-cache", dotComTokenPath: "\(home)/.config/sand/github-com-token")

        #expect(runners.host == HostConfig(memory: .limited(.init(use: "85%", reserve: "2GB", liveCheck: "onDemand")), cores: .limited(.init(use: "75%", reserve: "1")), disk: .limited(.init(use: "200GB", reserve: "5GB")), caches: caches))
        #expect(types.host == HostConfig(memory: .limited(.init(use: "20GB", reserve: "4GB", liveCheck: "all")), cores: .limited(.init(use: "6", reserve: "2")), disk: .limited(.init(use: "40%", reserve: "10GB")), caches: caches))
        #expect(types.coreLimit(on: HostFacts(physicalMb: 24576, cores: 8))?.budget == 6)
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let plan = MemoryPlan(config: types, detector: detector, limit: try #require(types.memoryLimit(on: HostFacts(physicalMb: 24576))))
        #expect(plan.warm.map(\.name) == ["mac-burst", "macos-26-warm1", "buildkite-1"])
        #expect(plan.warm.map(\.group) == ["mac-burst", "macos-26", "buildkite"])
        #expect(CorePlan(config: types, detector: detector, host: HostFacts(physicalMb: 24576, cores: 8)).warm.map(\.cores) == [nil, 6, 4])
        #expect(try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_sizing.yml").path).coreLimit(on: HostFacts(physicalMb: 24576, cores: 8)) == nil)
    }

    @Test func parkKeysResolveFromDefaultsTypesAndEntries() throws {
        let config = try Config.load(path: writeTempFile(contents: """
            defaults:
              parkAfter: 5
            runnerTypes:
              - name: macos-26
                vm: { source: { type: local, name: golden } }
                parkFor: 30m
              - name: ubuntu
                vm: { source: { type: local, name: golden } }
                parkAfter: 2
            github:
              - appId: 1
                privateKeyPath: /k.pem
                organizations: [acme]
                offers: [macos-26]
                overrides: [{ runnerType: macos-26, warm: 1 }]
            script:
              - { name: agent, runnerType: ubuntu, run: agent start }
            runners:
              - name: mac
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: "true" } }
                parkAfter: never
              - name: plain
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: "true" } }
            """).path)

        #expect(config.resolvedRunnerTypes.map(\.park) == [
            ParkRule(after: 5, duration: .seconds(1_800)),
            ParkRule(after: 2, duration: nil),
        ])
        #expect(config.runners.map(\.park) == [ParkRule(after: nil, duration: nil), .standard])
        #expect(config.scriptRunners().map(\.config.park) == [ParkRule(after: 2, duration: nil)])
        #expect(config.warmRouteRunners().map(\.config.park) == [ParkRule(after: 5, duration: .seconds(1_800))])
        let routes = try ScheduledRoute.routes(config: config)
        #expect(routes.filter { $0.typeName == "macos-26" }.map(\.runnerConfig.park) == [ParkRule(after: 5, duration: .seconds(1_800))])
    }

    @Test func parkAfterTakesANumberOrNever() throws {
        func type(_ value: String) throws -> Config.ResolvedRunnerType {
            let config = try Config.load(path: writeTempFile(contents: """
                runnerTypes:
                  - name: box
                    vm: { source: { type: local, name: golden } }
                    parkAfter: \(value)
                github:
                  - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
                """).path)
            return try #require(config.resolvedRunnerTypes.first)
        }

        #expect(try type("3").parkAfter == "3")
        #expect(try type("\"3\"").parkAfter == "3")
        #expect(try type("3").park == ParkRule(after: 3, duration: nil))
        #expect(try type("\"3\"").park == ParkRule(after: 3, duration: nil))
        #expect(try type("never").park == ParkRule(after: nil, duration: nil))
    }
}
