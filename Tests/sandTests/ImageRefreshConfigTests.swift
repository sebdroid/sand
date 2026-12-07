import Foundation
import Testing
@testable import sand

private typealias Refresh = Config.VMSource.Refresh

private func load(refreshLine: String) throws -> Config.VMSource {
    let yaml = """
    runners:
      - name: runner-1
        vm:
          source:
            type: oci
            image: ghcr.io/example/a:latest
            \(refreshLine)
        provisioner:
          type: script
          config:
            run: "true"
    """
    let url = try writeTempFile(contents: yaml, suffix: ".yml")
    return try #require(try Config.load(path: url.path).runners.first).vm.source
}

private func runner(_ name: String, _ source: Config.VMSource) -> Config.RunnerConfig {
    let vm = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard)
    return Config.RunnerConfig(name: name, vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
}

private func oci(_ image: String, refresh: String?) -> Config.VMSource {
    Config.VMSource(type: .oci, image: image, name: nil, refresh: refresh)
}

private func issues(_ runners: [Config.RunnerConfig]) -> [ConfigValidationIssue] {
    ConfigValidator().validate(Config(runners: runners)).withoutRunnersSectionWarning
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
    let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_full_config.yml").path)
    #expect(config.runners.map(\.vm.source.refreshPolicy) == [.every(ConfigDuration(seconds: 86_400)), .every(ConfigDuration(seconds: 86_400))])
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
    let found = issues([runner("slot", oci("ghcr.io/example/a:latest", refresh: "3x"))])
    let issue = try #require(found.first)
    #expect(found.count == 1)
    #expect(issue.severity == .error)
    #expect(issue.message.contains("runner slot: vm.source.refresh must be never, always or an interval, not '3x'."))
    #expect(issue.message.contains(ConfigDuration.acceptedForms))
}

@Test(.removesTemporaryFolders, arguments: ["never", "always", "1d", "2 weeks"])
func validRefreshHasNoIssues(text: String) {
    #expect(issues([runner("slot", oci("ghcr.io/example/a:latest", refresh: text))]).isEmpty)
}

@Test(.removesTemporaryFolders) func refreshOnALocalSourceIsIgnoredWithAWarning() {
    let local = Config.VMSource(type: .local, image: nil, name: "golden", refresh: "1d")
    #expect(issues([runner("slot", local)]) == [
        .init(severity: .warning, message: "runner slot: vm.source.refresh only applies to oci sources and is ignored for local sources."),
    ])
    let never = Config.VMSource(type: .local, image: nil, name: "golden", refresh: "never")
    #expect(issues([runner("slot", never)]).isEmpty)
}

@Test(.removesTemporaryFolders) func differingRefreshOnASharedImageWarns() {
    let found = issues([
        runner("a", oci("ghcr.io/example/a:latest", refresh: "never")),
        runner("b", oci("oci://ghcr.io/example/a:latest", refresh: "1d")),
        runner("c", oci("ghcr.io/example/other:latest", refresh: "always")),
    ])
    #expect(found == [
        .init(
            severity: .warning,
            message: "runners sharing image ghcr.io/example/a:latest set different vm.source.refresh values (a: never, b: 1d); they share one schedule, so the most frequent one applies to all of them."
        ),
    ])
}

@Test(.removesTemporaryFolders) func sameRefreshOnASharedImageDoesNotWarn() {
    #expect(issues([
        runner("a", oci("ghcr.io/example/a:latest", refresh: "never")),
        runner("b", oci("ghcr.io/example/a:latest", refresh: "never")),
    ]).isEmpty)
    #expect(issues([
        runner("a", oci("ghcr.io/example/a:latest", refresh: "1d")),
        runner("b", oci("ghcr.io/example/a:latest", refresh: "24h")),
    ]).isEmpty)
}
