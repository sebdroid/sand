import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct SoftnetRunOptionsTests {
    private func startedArguments(_ options: Tart.RunOptions) throws -> [String] {
        let runner = MockProcessRunner()
        try makeTart(runner).run(name: "ephemeral", options: options)
        return try #require(runner.startCalls.first).arguments
    }

    private func loadRun(_ runYAML: String) throws -> Config.RunOptions {
        let yaml = """
        runnerTypes:
          - name: box
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
        \(runYAML)
        script:
          - { name: slot, runnerType: box, run: echo hi }
        """
        return try #require(Config.load(data: Data(yaml.utf8)).resolvedRunnerTypes.first?.vm).run
    }

    private func hostBlock(allow: [String] = [], block: [String] = []) -> SoftnetHostBlock.Lists {
        SoftnetHostBlock.lists(for: Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: allow, softnetBlock: block, softnetBlockHost: true
        ))
    }

    // Writes the softnet keys of run as a type's vm.run, which is all these tests set.
    private func issues(for run: Config.RunOptions) throws -> [ConfigValidationIssue] {
        func list(_ entries: [String]) -> String {
            "[" + entries.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
        }
        var keys = ["softnet: \(run.softnet)", "softnetAllow: \(list(run.softnetAllow))", "softnetBlock: \(list(run.softnetBlock))"]
        if let blockHost = run.softnetBlockHost {
            keys.append("softnetBlockHost: \(blockHost)")
        }
        let vm = "{ source: { type: oci, image: ghcr.io/acme/vm:latest }, run: { \(keys.joined(separator: ", ")) } }"
        return ConfigValidator().validate(try Config.load(data: Data(ConfigYAML.script(vm: vm, run: "echo hi").utf8)))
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

    @Test func listsRequireSoftnet() throws {
        let found = try issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnetBlock: ["10.0.0.0/8"]))
        #expect(found.count == 1)
        #expect(found.first?.severity == .error)
        #expect(found.first?.message.contains("vm.run.softnet") == true)
    }

    @Test func emptyEntryIsRejected() throws {
        let found = try issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetAllow: ["  "]))
        #expect(found.count == 1)
        #expect(found.first?.message.contains("softnetAllow") == true)
    }

    @Test func entryWithCommaIsRejected() throws {
        let found = try issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetBlock: ["a,b"]))
        #expect(found.count == 1)
        #expect(found.first?.message.contains("comma") == true)
    }

    @Test func validSoftnetConfigHasNoIssues() throws {
        let found = try issues(for: Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: ["10.0.0.0/8", "in proto tcp @host port 22"], softnetBlock: ["out @host"]
        ))
        #expect(found.isEmpty)
    }

    @Test func theHostBlockFollowsSoftnetUnlessSet() throws {
        let run = try loadRun("""
              run:
                softnet: true
        """)
        #expect(run.softnetBlockHost == nil)
        #expect(run.blocksHost)
        #expect(SoftnetHostBlock.lists(for: run) == SoftnetHostBlock.Lists(allow: SoftnetHostBlock.allow, block: SoftnetHostBlock.block))

        let off = try loadRun("""
              run:
                softnet: true
                softnetBlockHost: false
        """)
        #expect(!off.blocksHost)
        #expect(SoftnetHostBlock.lists(for: off) == SoftnetHostBlock.Lists(allow: [], block: []))
        #expect(!Config.RunOptions.default.blocksHost)
    }

    @Test func configDecodesSoftnetBlockHost() throws {
        let run = try loadRun("""
              run:
                softnet: true
                softnetBlockHost: true
        """)
        #expect(run.softnetBlockHost == true)
        #expect(run.blocksHost)
    }

    @Test func theHostBlockPassesExactlyTheRulesThatRanOnARealMac() throws {
        let lists = hostBlock()
        let arguments = try startedArguments(Tart.RunOptions(
            directoryMounts: [], noAudio: false, noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: lists.allow, softnetBlock: lists.block
        ))
        #expect(arguments == [
            "run", "ephemeral", "--no-graphics", "--net-softnet",
            "--net-softnet-allow=out proto udp @host port 53,out proto tcp @host port 53",
            "--net-softnet-block=out @host,out proto tcp @host port 1:65535,out proto udp @host port 1:65535,out 224.0.0.0/4"
        ])
    }

    @Test func directionalEntriesFollowTheBuiltInRulesAsWritten() {
        let lists = hostBlock(allow: ["out proto tcp @host port 8080", "10.20.0.0/16"], block: ["in @peers", "66.66.0.0/16"])
        #expect(lists.allow == SoftnetHostBlock.allow + ["out proto tcp @host port 8080", "10.20.0.0/16"])
        #expect(lists.block == SoftnetHostBlock.block + ["in @peers", "66.66.0.0/16"])
    }

    @Test func aDirectionalEntryInEitherListKeepsTheBareEntriesOfTheOther() {
        let directionalBlock = hostBlock(allow: ["10.20.0.0/16"], block: ["out 66.66.0.0/16"])
        #expect(directionalBlock.allow == SoftnetHostBlock.allow + ["10.20.0.0/16"])
        #expect(directionalBlock.block == SoftnetHostBlock.block + ["out 66.66.0.0/16"])
        let directionalAllow = hostBlock(allow: ["out proto tcp @host port 8080"], block: ["66.66.0.0/16"])
        #expect(directionalAllow.allow == SoftnetHostBlock.allow + ["out proto tcp @host port 8080"])
        #expect(directionalAllow.block == SoftnetHostBlock.block + ["66.66.0.0/16"])
    }

    @Test func bareEntriesBecomeOutboundRulesWhenEveryEntryIsBare() {
        let lists = hostBlock(allow: ["10.20.0.0/16", "@host"], block: ["0.0.0.0/0", "@peers"])
        #expect(lists.allow == SoftnetHostBlock.allow + ["out 10.20.0.0/16", "out @host"])
        #expect(lists.block == SoftnetHostBlock.block + ["out 0.0.0.0/0", "out @peers"])
    }

    @Test func anEntryTheUserAlsoWroteIsPassedOnce() {
        let lists = hostBlock(allow: ["out proto tcp @host port 53"], block: ["out @host", "out 224.0.0.0/4", "out proto tcp @host port 8000:9000"])
        #expect(lists.allow == SoftnetHostBlock.allow)
        #expect(lists.block == SoftnetHostBlock.block + ["out proto tcp @host port 8000:9000"])
        #expect(hostBlock(block: ["@host"]).block == SoftnetHostBlock.block)
    }

    @Test func withoutTheHostBlockTheListsPassAsWritten() {
        let run = Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: ["10.20.0.0/16"], softnetBlock: ["@host"], softnetBlockHost: false
        )
        #expect(SoftnetHostBlock.lists(for: run) == SoftnetHostBlock.Lists(allow: ["10.20.0.0/16"], block: ["@host"]))
    }

    @Test func rulesAreReadWithSoftnetsGrammar() throws {
        let bare = try #require(SoftnetRule("10.0.0.0/8"))
        #expect(bare.isBare && bare.target == "10.0.0.0/8")
        let full = try #require(SoftnetRule("out   proto tcp @host port 8000:9000"))
        #expect(full.direction == .outbound && full.transportProtocol == .tcp && full.target == "@host" && full.ports?.lower == 8000 && full.ports?.upper == 9000)
        #expect(SoftnetRule("out proto icmp @host")?.transportProtocol == .icmp)
        let any = try #require(SoftnetRule("in"))
        #expect(any.direction == .inbound && any.target == nil && any.ports == nil)
        #expect(SoftnetRule("out proto udp port 53")?.ports?.upper == 53)
        for invalid in ["", " out @host", "out @host ", "@host port 53", "out proto sctp @host", "out @host port", "out @host port 1:", "up @host"] {
            #expect(SoftnetRule(invalid) == nil, "\(invalid)")
        }
    }

    @Test func theHostBlockRequiresSoftnet() throws {
        let found = try issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnetBlockHost: true))
        #expect(found.count == 1)
        #expect(found.first?.severity == .error)
        #expect(found.first?.message.contains("vm.run.softnetBlockHost requires vm.run.softnet: true.") == true)
        #expect(try issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnetBlockHost: false)).isEmpty)
    }

    @Test func anAllowTheHostBlockOutranksIsWarnedAbout() throws {
        let opensNothing = ["@host", "out @host", "out proto tcp @host", "out proto udp @host port 1:65535"]
        let opens = [
            "out proto tcp @host port 8080", "out proto tcp @host port 8000:65535", "out proto tcp @host port 1:8080",
            "out proto icmp @host", "in @host", "10.20.0.0/16", "out proto tcp port 443",
        ]
        let found = try issues(for: Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: opensNothing + opens, softnetBlockHost: true
        ))
        #expect(found.allSatisfy { $0.severity == .warning })
        #expect(found.count == opensNothing.count)
        for entry in opensNothing {
            #expect(found.contains { $0.message.contains("vm.run.softnetAllow entry '\(entry)' opens nothing while vm.run.softnetBlockHost is on") })
        }
        #expect(try issues(for: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetAllow: opensNothing)).count == opensNothing.count)
        #expect(try issues(for: Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetAllow: opensNothing, softnetBlockHost: false
        )).isEmpty)
    }
}
