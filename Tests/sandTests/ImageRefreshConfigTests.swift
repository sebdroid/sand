import Foundation
import Testing
@testable import sand

private typealias Refresh = Config.VMSource.Refresh

private func load(refreshLine: String) throws -> Config.VMSource {
    let refresh = refreshLine.isEmpty ? "" : ", \(refreshLine)"
    let yaml = ConfigYAML.script(vm: "{ source: { type: oci, image: ghcr.io/example/a:latest\(refresh) } }")
    return try #require(try Config.load(path: writeTempFile(contents: yaml, suffix: ".yml").path).resolvedRunnerTypes.first?.vm).source
}

private func oci(_ image: String, refresh: String) -> String {
    "{ type: oci, image: \"\(image)\", refresh: \"\(refresh)\" }"
}

// Each type gets a script entry of its own, so every type keeps a VM warm.
private func issues(_ types: [(name: String, source: String)]) throws -> [ConfigValidationIssue] {
    let yaml = "runnerTypes:\n" + types.map { "  - { name: \($0.name), vm: { source: \($0.source) } }\n" }.joined()
        + "script:\n" + types.map { "  - { name: \($0.name)-slot, runnerType: \($0.name), run: \"true\" }\n" }.joined()
    return ConfigValidator().validate(try Config.load(data: Data(yaml.utf8)))
}

@Test(.removesTemporaryFolders) func refreshDefaultsToHourly() throws {
    let source = try load(refreshLine: "")
    #expect(source.refresh == nil)
    #expect(source.refreshPolicy == .every(ConfigDuration(seconds: 3_600)))
}

@Test(.removesTemporaryFolders, arguments: [
    ("refresh: never", Refresh.never),
    ("refresh: always", .always),
    ("refresh: 1d", .every(ConfigDuration(seconds: 86_400))),
    ("refresh: 15 min", .every(ConfigDuration(seconds: 900))),
    ("refresh: \"2h\"", .every(ConfigDuration(seconds: 7_200))),
])
func decodesRefresh(line: String, expected: Config.VMSource.Refresh) throws {
    #expect(try load(refreshLine: line).refreshPolicy == expected)
}

@Test(.removesTemporaryFolders) func bareNumberDecodesButIsNotAValidRefresh() throws {
    let source = try load(refreshLine: "refresh: 30")
    #expect(source.refresh == "30")
    #expect(source.refreshPolicy == nil)
}

@Test(.removesTemporaryFolders) func fullFixtureRefreshesDaily() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_runner_types_full_config.yml").path)
    #expect(config.resolvedRunnerTypes.map { $0.vm?.source.refreshPolicy } == [.every(ConfigDuration(seconds: 86_400)), .every(ConfigDuration(seconds: 3_600)), .every(ConfigDuration(seconds: 3_600))])
}

@Test(.removesTemporaryFolders, arguments: ["", "Never", "ALWAYS", "sometimes", "0s", "1.5h", "30", "-1d"])
func rejectsUnknownRefreshValues(text: String) {
    #expect(Refresh(text) == nil)
}

@Test(.removesTemporaryFolders) func moreFrequentPicksTheShorterSchedule() {
    let hour = Refresh.every(ConfigDuration(seconds: 3_600))
    let day = Refresh.every(ConfigDuration(seconds: 86_400))
    #expect(Refresh.never.moreFrequent(.never) == .never)
    #expect(Refresh.never.moreFrequent(day) == day)
    #expect(day.moreFrequent(.never) == day)
    #expect(day.moreFrequent(hour) == hour)
    #expect(hour.moreFrequent(day) == hour)
    #expect(day.moreFrequent(.always) == .always)
    #expect(Refresh.always.moreFrequent(.never) == .always)
}

@Test(.removesTemporaryFolders) func invalidRefreshIsAnErrorListingTheAcceptedForms() throws {
    let found = try issues([("slot", oci("ghcr.io/example/a:latest", refresh: "3x"))])
    let issue = try #require(found.first)
    #expect(found.count == 1)
    #expect(issue.severity == .error)
    #expect(issue.message.contains("runnerType slot: vm.source.refresh must be never, always or an interval, not '3x'."))
    #expect(issue.message.contains(ConfigDuration.acceptedForms))
}

@Test(.removesTemporaryFolders, arguments: ["never", "always", "1d", "2 weeks"])
func validRefreshHasNoIssues(text: String) throws {
    #expect(try issues([("slot", oci("ghcr.io/example/a:latest", refresh: text))]).isEmpty)
}

@Test(.removesTemporaryFolders) func refreshOnALocalSourceIsIgnoredWithAWarning() throws {
    #expect(try issues([("slot", "{ type: local, name: golden, refresh: 1d }")]) == [
        .init(severity: .warning, message: "runnerType slot: vm.source.refresh only applies to oci sources and is ignored for local sources."),
    ])
    #expect(try issues([("slot", "{ type: local, name: golden, refresh: never }")]).isEmpty)
}

@Test(.removesTemporaryFolders) func differingRefreshOnASharedImageWarns() throws {
    let found = try issues([
        ("a", oci("ghcr.io/example/a:latest", refresh: "never")),
        ("b", oci("oci://ghcr.io/example/a:latest", refresh: "1d")),
        ("c", oci("ghcr.io/example/other:latest", refresh: "always")),
    ])
    #expect(found == [
        .init(
            severity: .warning,
            message: "runners sharing image ghcr.io/example/a:latest set different vm.source.refresh values (a: never, b: 1d); they share one schedule, so the most frequent one applies to all of them."
        ),
    ])
}

@Test(.removesTemporaryFolders) func sameRefreshOnASharedImageDoesNotWarn() throws {
    #expect(try issues([
        ("a", oci("ghcr.io/example/a:latest", refresh: "never")),
        ("b", oci("ghcr.io/example/a:latest", refresh: "never")),
    ]).isEmpty)
    #expect(try issues([
        ("a", oci("ghcr.io/example/a:latest", refresh: "1d")),
        ("b", oci("ghcr.io/example/a:latest", refresh: "24h")),
    ]).isEmpty)
}
