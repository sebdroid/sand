import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct SizingExampleConfigTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let fixture = root.appendingPathComponent("fixtures/sample_runner_types_sizing.yml")
    private static let guide = root.appendingPathComponent("docs/sizing.md")

    @Test func theSizingGuideShowsTheFixtureAsItIs() throws {
        let fixture = try String(contentsOf: Self.fixture, encoding: .utf8)
        let guide = try String(contentsOf: Self.guide, encoding: .utf8)
        #expect(guide.contains("```yaml\n\(fixture)```\n"))
    }

    @Test func theExampleIsValidAndAddsUpToTheSumsTheGuideShows() throws {
        let directory = try TemporaryFolders.make("sizing-example")
        let key = directory.appendingPathComponent("github-app.pem")
        try Data("key".utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let yaml = try String(contentsOf: Self.fixture, encoding: .utf8)
        #expect(yaml.contains("privateKeyPath: ~/.config/sand/github-app.pem\n"))
        let config = try Config.load(data: Data(yaml.replacingOccurrences(of: "~/.config/sand/github-app.pem", with: key.path).utf8))
        #expect(ConfigValidator().validate(config).isEmpty)

        let types = config.resolvedRunnerTypes
        #expect(types.map(\.name) == ["ubuntu", "macos-26"])
        let runners = try types.map { try #require($0.maxRunners) }
        let memory = try zip(types, runners).map { type, count in try #require(type.vm?.hardware?.ramGb) * 1024 * count }
        let cores = try zip(types, runners).map { type, count in try #require(type.vm?.hardware?.cpuCores) * count }
        #expect(runners == [2, 2])
        #expect(memory == [4096, 12288])
        #expect(cores == [4, 4])
        #expect(types.map { $0.vm?.diskSizeGb } == [40, nil])

        let guide = try String(contentsOf: Self.guide, encoding: .utf8)
        #expect(guide.contains("| All guests | \(memory.reduce(0, +)) MiB | \(cores.reduce(0, +)) | 180 GB |"))
    }

    @Test func theExampleFitsA24GBMacWithTheDefaultReserveAtOnePointZeroFiveTimesEachVM() throws {
        let config = try Config.load(path: Self.fixture.path)
        let limit = try #require(config.memoryLimit(on: HostFacts(physicalMb: 24576)))
        let plan = MemoryPlan(config: config, detector: GuestOSDetector(tartHome: TemporaryFolders.path("tart")), limit: limit)

        #expect(config.host == nil)
        #expect(plan.budgetMb == 22528)
        #expect(plan.mostAtOnce == 2 * 2151 + 2 * 6452)
        #expect(plan.mostAtOnce <= plan.budgetMb)
        #expect(plan.issues.isEmpty)
    }
}
