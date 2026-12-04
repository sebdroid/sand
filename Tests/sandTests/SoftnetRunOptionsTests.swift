import Foundation
import Testing
@testable import sand

struct SoftnetRunOptionsTests {
    private func startedArguments(_ options: Tart.RunOptions) throws -> [String] {
        let runner = MockProcessRunner()
        try makeTart(runner).run(name: "ephemeral", options: options)
        return try #require(runner.startCalls.first).arguments
    }

    private func loadRun(_ runYAML: String) throws -> Config.RunOptions {
        let yaml = """
        runners:
          - name: runner-1
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
        \(runYAML)
            provisioner:
              type: script
              config:
                run: echo hi
        """
        let url = try writeTempFile(contents: yaml)
        return try #require(Config.load(path: url.path).runners.first).vm.run
    }

    private func issues(for run: Config.RunOptions) -> [ConfigValidationIssue] {
        let vm = Config.VM(
            source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
            hardware: nil,
            mounts: [],
            cache: nil,
            run: run,
            diskSizeGb: nil,
            ssh: .standard
        )
        let runner = Config.RunnerConfig(
            name: "runner-1",
            vm: vm,
            provisioner: Config.Provisioner(type: .script, script: .init(run: "echo hi"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: nil
        )
        return ConfigValidator().validate(Config(runners: [runner]))
    }

    @Test func defaultRunOptionsEmitNoSoftnetArguments() throws {
        #expect(try startedArguments(.default) == ["run", "ephemeral", "--no-graphics"])
    }

    @Test func softnetWithoutListsEmitsOnlyTheFlag() throws {
        let arguments = try startedArguments(Tart.RunOptions(
            directoryMounts: [], noAudio: false, noGraphics: true, noClipboard: false, nested: false, softnet: true
        ))
        #expect(arguments == ["run", "ephemeral", "--no-graphics", "--net-softnet"])
    }

    @Test func softnetListsAreCommaJoinedAndPlacedBeforeMounts() throws {
        let arguments = try startedArguments(Tart.RunOptions(
            directoryMounts: [Tart.DirectoryMount(hostPath: "/tmp/dir", name: "dir", readOnly: true)],
            noAudio: false,
            noGraphics: true,
            noClipboard: false,
            nested: false,
            rootDiskOpts: "caching=cached",
            softnet: true,
            softnetAllow: ["10.0.0.0/8", "in proto tcp @host port 22"],
            softnetBlock: ["out @host"]
        ))
        #expect(arguments == [
            "run", "ephemeral", "--no-graphics", "--root-disk-opts=caching=cached",
            "--net-softnet",
            "--net-softnet-allow=10.0.0.0/8,in proto tcp @host port 22",
            "--net-softnet-block=out @host",
            "--dir", "dir:/tmp/dir:ro"
        ])
    }

    @Test func configDefaultsToSoftnetOff() throws {
        let run = try loadRun("""
              run:
                nested: false
        """)
        #expect(run.softnet == false)
        #expect(run.softnetAllow.isEmpty)
        #expect(run.softnetBlock.isEmpty)
    }

    @Test func configDecodesSoftnetKeys() throws {
        let run = try loadRun("""
              run:
                softnet: true
                softnetAllow: [a]
                softnetBlock: [b, c]
        """)
        #expect(run.softnet)
        #expect(run.softnetAllow == ["a"])
        #expect(run.softnetBlock == ["b", "c"])
    }

    @Test func nullListsDecodeAsEmpty() throws {
        let run = try loadRun("""
              run:
                softnet: true
                softnetAllow: null
                softnetBlock: null
        """)
        #expect(run.softnetAllow.isEmpty)
        #expect(run.softnetBlock.isEmpty)
    }

    @Test func listsRequireSoftnet() {
        let found = issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnetBlock: ["10.0.0.0/8"]))
        #expect(found.count == 1)
        #expect(found.first?.severity == .error)
        #expect(found.first?.message.contains("vm.run.softnet") == true)
    }

    @Test func emptyEntryIsRejected() {
        let found = issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetAllow: ["  "]))
        #expect(found.count == 1)
        #expect(found.first?.message.contains("softnetAllow") == true)
    }

    @Test func entryWithCommaIsRejected() {
        let found = issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetBlock: ["a,b"]))
        #expect(found.count == 1)
        #expect(found.first?.message.contains("comma") == true)
    }

    @Test func validSoftnetConfigHasNoIssues() {
        let found = issues(for: Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: ["10.0.0.0/8", "in proto tcp @host port 22"], softnetBlock: ["out @host"]
        ))
        #expect(found.isEmpty)
    }
}
