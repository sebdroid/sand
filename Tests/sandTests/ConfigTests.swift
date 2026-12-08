import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigTests {
    @Test func parsesConfigAndExpandsPaths() throws {
        let yaml = """
        runnerTypes:
          - name: mac
            stopAfter: 1
            extraLabels: [fast, xcode]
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
            preRun: |
              echo "pre-run"
            postRun: |
              echo "post-run"
            healthCheck:
              command: "pgrep -f run.sh"
              interval: 15
              delay: 45
        github:
          - appId: 42
            privateKeyPath: ~/key.pem
            repositories: [acme/repo]
            overrides: [{ runnerType: mac, warm: 1 }]
        """
        let url = try writeTempFile(contents: yaml)
        let config = try Config.load(path: url.path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let runner = try #require(config.warmRouteRunners().first?.config)
        #expect(config.warmRouteRunners().count == 1)
        #expect(runner.name == "mac-warm1")
        #expect(runner.stopAfter == 1)
        #expect(runner.vm.hardware?.ramGb == 4)
        #expect(runner.vm.source.type == .local)
        #expect(runner.vm.source.resolvedSource == "my-vm")
        #expect(runner.vm.mounts.first?.hostPath == "\(home)/cache")
        #expect(Config.resolveMountName(hostPath: runner.vm.mounts.first?.hostPath ?? "", name: runner.vm.mounts.first?.name) == "cache")
        #expect(runner.vm.mounts.first?.mode == .ro)
        #expect(runner.vm.run.noGraphics == false)
        #expect(runner.vm.run.noClipboard == true)
        #expect(runner.vm.run.nested == true)
        #expect(runner.vm.run.rootDiskOpts == "caching=cached,sync=none")
        #expect(runner.vm.diskSizeGb == 80)
        #expect(runner.vm.ssh.user == "admin")
        #expect(runner.vm.ssh.password == "admin")
        #expect(runner.vm.ssh.port == 22)
        #expect(runner.vm.ssh.connectMaxRetries == 20)
        #expect(runner.vm.hardware?.display?.refit == true)
        #expect(runner.provisioner.type == .github)
        #expect(runner.provisioner.github?.organization == "acme")
        #expect(runner.provisioner.github?.repository == "repo")
        #expect(runner.provisioner.github?.labels.resolved(.route(guest: .macos)) ?? [] == ["self-hosted", "macOS", "ARM64", "sand", "mac", "fast", "xcode"])
        #expect(runner.provisioner.github?.privateKeyPath?.hasPrefix(home) ?? false)
        #expect(config.github.first?.privateKeyPath?.hasPrefix(home) ?? false)
        #expect(runner.preRun?.contains("pre-run") ?? false)
        #expect(runner.postRun?.contains("post-run") ?? false)
        #expect(runner.healthCheck?.command == "pgrep -f run.sh")
        #expect(runner.healthCheck?.interval == 15)
        #expect(runner.healthCheck?.delay == 45)
    }

    @Test func aScriptEntrysVMTakesTheDefaultsOfEveryKeyItLeavesOut() throws {
        let yaml = """
        runnerTypes:
          - name: box
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
              ssh:
                user: runner
                password: secret
                port: 2222
            healthCheck:
              command: "true"
        script:
          - name: slot
            runnerType: box
            run: |
              echo "Hello World"
              sleep 1
        """
        let config = try Config.load(path: writeTempFile(contents: yaml).path)
        let runner = try #require(config.scriptRunners().first?.config)
        #expect(config.scriptRunners().count == 1)
        #expect(runner.vm.hardware == nil)
        #expect(runner.vm.source.type == .oci)
        #expect(runner.vm.source.resolvedSource == "ghcr.io/acme/vm:latest")
        #expect(runner.vm.run.noGraphics == true)
        #expect(runner.vm.run.noClipboard == false)
        #expect(runner.vm.run.nested == false)
        #expect(runner.vm.run.rootDiskOpts == nil)
        #expect(runner.vm.ssh.user == "runner")
        #expect(runner.vm.ssh.password == "secret")
        #expect(runner.vm.ssh.port == 2222)
        #expect(runner.vm.ssh.connectMaxRetries == nil)
        #expect(runner.provisioner.type == .script)
        #expect(runner.provisioner.script?.run.contains("Hello World") ?? false)
        #expect(runner.healthCheck?.interval == 30)
        #expect(runner.healthCheck?.delay == 60)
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
        let runner = ConfigYAML.script()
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
        let runner = ConfigYAML.script() + """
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
        let types = try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let caches = HostConfig.Caches(runner: "\(home)/.cache/sand/actions-runner", tools: "\(home)/.cache/sand/tool-cache", dotComTokenPath: "\(home)/.config/sand/github-com-token")

        #expect(types.host == HostConfig(memory: .limited(.init(use: "20GB", reserve: "4GB", liveCheck: "all")), cores: .limited(.init(use: "6", reserve: "2")), disk: .limited(.init(use: "40%", reserve: "10GB")), caches: caches))
        #expect(types.coreLimit(on: HostFacts(physicalMb: 24576, cores: 8))?.budget == 6)
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let plan = MemoryPlan(config: types, detector: detector, limit: try #require(types.memoryLimit(on: HostFacts(physicalMb: 24576))))
        #expect(plan.warm.map(\.name) == ["macos-26-warm1", "buildkite-1"])
        #expect(plan.warm.map(\.group) == ["macos-26", "buildkite"])
        #expect(CorePlan(config: types, detector: detector, host: HostFacts(physicalMb: 24576, cores: 8)).warm.map(\.cores) == [6, 4])
        #expect(try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_sizing.yml").path).coreLimit(on: HostFacts(physicalMb: 24576, cores: 8)) == nil)
    }

    @Test func parkKeysResolveFromDefaultsAndTypes() throws {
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
            """).path)

        #expect(config.resolvedRunnerTypes.map(\.park) == [
            ParkRule(after: 5, duration: .seconds(1_800)),
            ParkRule(after: 2, duration: nil),
        ])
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
