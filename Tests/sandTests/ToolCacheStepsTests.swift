import Foundation
import JavaScriptCore
import Testing
@testable import sand

/// The `node` on this Mac's PATH, which the driver's own tests run with; they are skipped where there is none.
private let testNode: String? = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/node" }.first {
    FileManager.default.isExecutableFile(atPath: $0)
}

private let widgetSHA = "c0ffee" + String(repeating: "1", count: 34)

/// A build of a cache named widget whose steps the fake GitHub resolves and serves, on the rig's builder.
private struct StepsBuild {
    let rig: CycleRig
    let cycle: ToolCacheBuildCycle
    let tokenPath: String?

    init(
        _ definition: Config.ToolCacheDefinition, action: String = ActionFixtures.setupWidget, token: String? = nil,
        runner: @escaping @Sendable (String, ToolCachePlatform) async throws -> ToolCacheRunnerTree = ActionFixtures.runner(), scopes: String? = nil
    ) async throws {
        rig = try CycleRig()
        var path: String?
        if let token {
            let file = try TemporaryFolders.make("token").appendingPathComponent("dotcom")
            try Data((token + "\n").utf8).writeUnsynced(to: file)
            path = file.path
        }
        tokenPath = path
        for step in definition.steps ?? [] {
            guard let ref = ToolCacheBuildSpec.ActionRef(step.uses) else {
                continue
            }
            let commit = "https://api.github.com/repos/\(ref.repository)/commits/\(ref.ref)"
            rig.data.http.answer(commit, headers: scopes.map { ["X-OAuth-Scopes": $0] } ?? [:], text: widgetSHA)
            let files = [(ref.path.map { "\($0)/" } ?? "") + "action.yml": action, "dist/setup/index.js": "", "dist/pre/index.js": ""]
            rig.data.http.answer("https://api.github.com/repos/\(ref.repository)/tarball/\(widgetSHA)", body: try await ActionFixtures.tarball(files))
        }
        let spec = try #require(ToolCacheBuildSpec(Config.ToolCache(name: "widget", definition: definition, image: rig.image, dotComTokenPath: path)))
        var environment = rig.environment()
        environment.runner = runner
        cycle = ToolCacheBuildCycle(target: ToolCacheBuildTarget(spec: spec, sources: rig.sources.get), environment: environment)
    }

    func build(_ prepared: ToolCachePrepared) async throws -> ToolCacheLock {
        try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")
    }
}

private func widget(with: [String: String] = ["widget-version": "2.x"], env: [String: String]? = nil, commands: [String: String]? = nil, uses: String = "widget-org/setup-widget@v2") -> Config.ToolCacheDefinition {
    .init(steps: [.init(uses: uses, with: with)], env: env, commands: commands)
}

private func base64(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
}

private func reportLine(_ report: ToolCacheStepReport) throws -> String {
    "SAND_TCB stepsreport \(try JSONEncoder().encode(report).base64EncodedString())\n"
}

private func check(_ action: String, with: [String: String] = ["widget-version": "2.x"], bundled: [String] = ["node20", "node24"], hasToken: Bool = true) throws -> ToolCacheStepCheck {
    try ToolCacheStepCheck.check(
        cache: "widget", number: 1, uses: "widget-org/setup-widget@v2", action: ToolCacheActionFile.parse(action), with: with, bundled: bundled, runner: "2.330.0", hasToken: hasToken
    )
}

private func refusal(_ action: String, with: [String: String] = ["widget-version": "2.x"], bundled: [String] = ["node20", "node24"]) -> String? {
    do {
        _ = try check(action, with: with, bundled: bundled)
        return nil
    } catch {
        return (error as? ToolCacheStepCheck.Refusal)?.message ?? "\(error)"
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheStepsTests {
    // MARK: What can run, refused on the Mac

    @Test func compositeAndContainerActionsAreRefusedWithTheirLines() {
        #expect(refusal(ActionFixtures.composite) == "toolCaches.widget step 1: widget-org/setup-widget@v2 is a composite action; sand runs only JavaScript actions in a cache build, so put its steps in script")
        #expect(refusal(ActionFixtures.container) == "toolCaches.widget step 1: widget-org/setup-widget@v2 is a container action; sand runs no containers in a cache build")
    }

    @Test func aNodeVersionTheRunnerDoesNotBundleIsRefused() {
        #expect(refusal(ActionFixtures.oldNode) == "toolCaches.widget step 1: widget-org/setup-widget@v2 runs on node12, and runner 2.330.0 bundles only node20, node24")
        #expect(refusal(ActionFixtures.setupWidget, bundled: ["node20"]) == "toolCaches.widget step 1: widget-org/setup-widget@v2 runs on node24, and runner 2.330.0 bundles only node20")
        #expect(refusal(ActionFixtures.setupWidget) == nil)
    }

    @Test func aConditionSandDoesNotUnderstandIsRefused() {
        #expect(refusal(ActionFixtures.otherCondition) == "toolCaches.widget step 1: widget-org/setup-widget@v2 has post-if: github.event_name == 'push'; sand understands only always(), success(), failure(), !cancelled() and cancelled() there")
    }

    @Test func textFromTheActionFileIsPrintedEscaped() throws {
        let condition = ActionFixtures.otherCondition.replacingOccurrences(of: "post-if: github.event_name == 'push'", with: #"post-if: "\e[2Jsuccess()""#)
        #expect(refusal(condition) == "toolCaches.widget step 1: widget-org/setup-widget@v2 has post-if: \\x1B[2Jsuccess(); sand understands only always(), success(), failure(), !cancelled() and cancelled() there")
        let defaulted = try check(ActionFixtures.setupWidget.replacingOccurrences(of: "${{ github.run_number }}", with: #""${{ \e[2J }}""#))
        #expect(defaulted.notes == ["toolCaches.widget step 1: widget-org/setup-widget@v2 input run-number defaults to ${{ \\x1B[2J }}, which sand does not evaluate; it is left empty"])
    }

    @Test(arguments: [
        (ActionFixtures.composite, "is a composite action; sand runs only JavaScript actions in a cache build, so put its steps in script"),
        (ActionFixtures.container, "is a container action; sand runs no containers in a cache build"),
    ])
    func compositeAndContainerAreRefusedBeforeAnyPlaceIsTaken(action: String, line: String) async throws {
        let build = try await StepsBuild(widget(), action: action)

        let failure = await #expect(throws: ToolCacheBuildFailure.self) { try await build.cycle.prepare(previous: nil) }

        #expect(failure?.step == "steps")
        #expect(failure?.reason == "toolCaches.widget step 1: widget-org/setup-widget@v2 \(line)")
        #expect(build.rig.host.callCount("tart clone") == 0)
        #expect(build.rig.diskutil.calls.isEmpty)
    }

    @Test func aNodeVersionNotBundledIsRefusedBeforeAnyPlaceIsTaken() async throws {
        let build = try await StepsBuild(widget(), runner: ActionFixtures.runner(bundled: ["node20"]))

        let failure = await #expect(throws: ToolCacheBuildFailure.self) { try await build.cycle.prepare(previous: nil) }

        #expect(failure?.reason == "toolCaches.widget step 1: widget-org/setup-widget@v2 runs on node24, and runner 2.330.0 bundles only node20")
        #expect(build.rig.host.callCount("tart clone") == 0)
    }

    @Test func anActionInASubfolderIsReadFromThere() async throws {
        let build = try await StepsBuild(widget(uses: "widget-org/setup-widget/sdk@v2"))

        let prepared = try await build.cycle.prepare(previous: nil)

        let step = try #require(prepared.steps?.steps.first)
        #expect(step.resolved.path == "sdk")
        #expect(step.action.using == "node24")
        #expect(prepared.steps?.driverInput(env: [:], platform: .macOS, cache: "widget").steps.first?.path == "sdk")
    }

    // MARK: Inputs

    @Test func expressionDefaultsAreMapped() throws {
        let withToken = try check(ActionFixtures.setupWidget)
        #expect(withToken.inputs["token"] == .init(value: "", token: true))
        #expect(withToken.inputs["api-token"] == .init(value: "", token: true))
        #expect(withToken.inputs["job-status"] == .init(value: "success"))
        #expect(withToken.inputs["run-number"] == .init(value: ""))
        #expect(withToken.inputs["channel"] == .init(value: "stable"))
        #expect(withToken.inputs["check-latest"] == .init(value: "false"))
        #expect(withToken.inputs["cache-dependency-path"] == .init(value: ""))
        #expect(withToken.notes == ["toolCaches.widget step 1: widget-org/setup-widget@v2 input run-number defaults to ${{ github.run_number }}, which sand does not evaluate; it is left empty"])

        let withoutToken = try check(ActionFixtures.setupWidget, hasToken: false)
        #expect(withoutToken.inputs["token"] == .init(value: ""))
        #expect(withoutToken.inputs["api-token"] == .init(value: ""))
    }

    @Test func cacheInputsOnByDefaultAreForcedOff() throws {
        let checked = try check(ActionFixtures.setupWidget)
        #expect(checked.inputs["cache"] == .init(value: "false", forced: true))
        #expect(checked.inputs["package-manager-cache"] == .init(value: "false", forced: true))

        let written = try check(ActionFixtures.setupWidget, with: ["widget-version": "2.x", "cache": "true"])
        #expect(written.inputs["cache"] == .init(value: "true"))

        let offByDefault = try check(ActionFixtures.gadgetSDK, with: [:])
        #expect(offByDefault.inputs["cache"] == .init(value: "false"))
    }

    @Test func aRequiredInputWithNoValueIsRefused() {
        #expect(refusal(ActionFixtures.setupWidget, with: [:]) == "toolCaches.widget step 1: widget-org/setup-widget@v2 input widget-version is required and has no value; write it under with")
        #expect(refusal(ActionFixtures.setupWidget, with: ["widget-version": ""]) != nil)
        #expect(refusal(ActionFixtures.setupWidget, with: ["Widget-Version": "2.x"]) == nil)
    }

    // A credential cannot be written under with, so a required token input points at the token file instead.
    @Test func aRequiredInputThatDefaultsToTheTokenAsksForTheTokenFile() throws {
        let action = """
            name: setup-sprocket
            inputs:
              token: { required: true, default: "${{ github.token }}" }
            runs: { using: node24, main: dist/index.js }
            """
        #expect(try check(action, with: [:], hasToken: true).inputs["token"] == .init(value: "", token: true))
        let refused = { () -> String? in
            do {
                _ = try check(action, with: [:], hasToken: false)
                return nil
            } catch {
                return (error as? ToolCacheStepCheck.Refusal)?.message
            }
        }()
        #expect(refused == "toolCaches.widget step 1: widget-org/setup-widget@v2 input token is required and defaults to the github.com token, and sand has none; set host.caches.dotComTokenPath to a token file")
    }

    @Test func anInputTheActionDoesNotDeclareIsWarnedAboutAndStillGiven() throws {
        let checked = try check(ActionFixtures.gadgetSDK, with: ["gadget-version": "8.0.x", "gadget-quality": "ga"])
        #expect(checked.inputs["gadget-quality"] == .init(value: "ga"))
        #expect(checked.notes == ["toolCaches.widget step 1: widget-org/setup-widget@v2: Unexpected input(s) 'gadget-quality', valid inputs are ['gadget-version', 'cache']"])
    }

    @Test func credentialAndRegistryInputsAreRefusedWithoutTheirValue() throws {
        let inputs = [
            "token": "ghp_secret1", "mirror-token": "secret2", "server-password": "secret3", "gpg-passphrase": "secret4", "client-secret": "secret5",
            "gpg-private-key": "secret6", "credentials-file": "secret7", "source-url": "https://feed.example/v3", "registry-url": "https://npm.example",
            "server-id": "nexus", "mvn-server-credentials": "a:b:c", "dotnet-version": "8.0.x",
        ]
        let issues = ToolCacheStepInputRules.issues(cache: "widget", number: 2, uses: "widget-org/setup-widget@v2", with: inputs)
        let credential = { (input: String) in "toolCaches.widget step 2: widget-org/setup-widget@v2 input \(input) holds a credential; a cache's contents reach every job that takes it, so leave this to the job's own setup step" }
        let registry = { (input: String) in "toolCaches.widget step 2: widget-org/setup-widget@v2 input \(input) sets up a package registry with credentials; a cache build has none to give it, so leave this to the job's own setup step" }
        #expect(issues == [
            credential("client-secret"), credential("credentials-file"), credential("gpg-passphrase"), credential("gpg-private-key"), credential("mirror-token"),
            registry("mvn-server-credentials"), registry("registry-url"), registry("server-id"), credential("server-password"), registry("source-url"), credential("token"),
        ])
        #expect(!issues.contains { $0.contains("secret") && !$0.contains("client-secret") && !$0.contains("holds a credential") })

        let yaml = """
            toolCaches:
              widget:
                steps:
                  - uses: widget-org/setup-widget@v2
                    with: { widget-version: 2.x, api-token: ghp_notwritten, registry-url: https://npm.example }
            runnerTypes:
              - name: mac
                vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-base:latest }, guest: macos, toolCaches: [widget] }
            """
        let problems = ConfigValidator().validate(try Config.load(data: Data(yaml.utf8))).filter { $0.severity == .error }.map(\.message)
        #expect(problems.contains(credential("api-token").replacingOccurrences(of: "step 2", with: "step 1")))
        #expect(problems.contains(registry("registry-url").replacingOccurrences(of: "step 2", with: "step 1")))
        #expect(!problems.joined().contains("ghp_notwritten"))
    }

    // MARK: The token

    @Test func theTokenGoesOverStandardInputAndNeverIntoTheShareOrTheLog() async throws {
        let token = "ghp_tok3nValue"
        let build = try await StepsBuild(widget(), token: token)

        let prepared = try await build.cycle.prepare(previous: nil)

        let json = try String(contentsOf: prepared.share.appendingPathComponent("steps/steps.json"), encoding: .utf8)
        let input = try JSONDecoder().decode(ToolCacheDriverInput.self, from: Data(json.utf8))
        #expect(input.steps.first?.tokenInputs == ["api-token", "token"])
        #expect(input.steps.first?.inputs["token"] == nil)
        let shared = (FileManager.default.subpaths(atPath: prepared.share.path) ?? []).filter { path in
            let text = (try? Data(contentsOf: prepared.share.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return text.contains(token)
        }
        #expect(shared.isEmpty)

        _ = try await build.build(prepared)

        let inputs = build.rig.host.standardInputs
        let tokenFile = try #require(inputs.first { $0.remote.contains("token.tmp") })
        #expect(String(decoding: tokenFile.data, as: UTF8.self) == token)
        #expect(!tokenFile.remote.contains(token))
        let scan = try #require(inputs.first { $0.remote.contains("scan.tmp") })
        #expect(String(decoding: scan.data, as: UTF8.self) == ToolCacheBuildCycle.tokenPatterns(token))
        #expect(build.rig.guest.texts.contains { $0.contains("SAND_TCB_STEP=checks") && $0.contains("SAND_TCB_SCAN=1") })
        #expect(!build.rig.host.remoteCommands.contains { $0.contains(token) })
        #expect(!build.rig.lines.lines.contains { $0.contains(token) })
    }

    @Test func withoutTokenInputsNoTokenGoesIntoTheBuilder() async throws {
        let build = try await StepsBuild(widget(with: ["gadget-version": "8.0.x"]), action: ActionFixtures.gadgetSDK, token: "ghp_unused")

        _ = try await build.build(try await build.cycle.prepare(previous: nil))

        #expect(build.rig.host.standardInputs.isEmpty)
        #expect(!build.rig.guest.texts.contains { $0.contains("SAND_TCB_SCAN=1") })
    }

    // Each base64 form keeps only what the token's own bytes decide, so it is found at any offset inside a longer value.
    @Test func theTokenPatternsAreThePlainAndBase64FormsAtEachOffset() {
        let patterns = ToolCacheBuildCycle.tokenPatterns("ghp_abcdefgh").split(separator: "\n").map(String.init)
        #expect(patterns.first == "ghp_abcdefgh")
        for prefix in ["", "a", "ab", "abc", "Authorization: x-access-token:", "{\"auths\":{\"x\":\""] {
            for suffix in ["", "z", "zz", "\"}}"] {
                let encoded = base64(prefix + "ghp_abcdefgh" + suffix)
                #expect(patterns.dropFirst().contains { encoded.contains($0) }, "\(prefix) \(suffix)")
            }
        }
        #expect(patterns.contains { base64("basic x-access-token:ghp_abcdefgh").contains($0) })
        #expect(!patterns.contains { base64("ghp_abcdefgX").contains($0) || $0.isEmpty })
    }

    @Test func theScanLooksForTheTokenTheStepsGotEvenIfTheFileChanges() async throws {
        let build = try await StepsBuild(widget(), token: "ghp_firstTok3n")
        let path = try #require(build.tokenPath)
        build.rig.answers.update {
            $0["SAND_TCB_STEP=steps"] = { _ in
                try Data("ghp_secondTok3n\n".utf8).writeUnsynced(to: URL(fileURLWithPath: path))
                return succeeded(try reportLine(ToolCacheStepReport()))
            }
        }

        _ = try await build.build(try await build.cycle.prepare(previous: nil))

        let scan = try #require(build.rig.host.standardInputs.first { $0.remote.contains("scan.tmp") })
        #expect(String(decoding: scan.data, as: UTF8.self) == ToolCacheBuildCycle.tokenPatterns("ghp_firstTok3n"))
        #expect(build.rig.lines.count("cannot read") == 0)
    }

    @Test func aTokenWithScopesIsWarnedAboutOnce() async throws {
        let build = try await StepsBuild(widget(), token: "ghp_classic", scopes: "repo, workflow")

        _ = try await build.cycle.prepare(previous: nil)

        #expect(build.rig.lines.count("host.caches.dotComTokenPath: the token has the scopes repo, workflow; steps get it inside builder VMs, so use a fine-grained token with no permissions") == 1)
    }

    @Test func aTokenWithNoScopesIsNotWarnedAbout() async throws {
        let build = try await StepsBuild(widget(), token: "github_pat_fine", scopes: "")

        _ = try await build.cycle.prepare(previous: nil)

        #expect(build.rig.lines.count("the token has the scopes") == 0)
    }

    // MARK: Pinning

    @Test func aMovedTagIsSaidBeforeTheRebuild() async throws {
        let build = try await StepsBuild(widget())
        let first = try await build.build(try await build.cycle.prepare(previous: nil))
        let moved = "beef" + String(repeating: "2", count: 36)
        build.rig.data.http.answer("https://api.github.com/repos/widget-org/setup-widget/commits/v2", text: moved)
        build.rig.data.http.answer("https://api.github.com/repos/widget-org/setup-widget/tarball/\(moved)", body: try await ActionFixtures.tarball(["action.yml": ActionFixtures.setupWidget]))

        let again = try await build.cycle.prepare(previous: first)

        #expect(build.rig.lines.count("tool cache build: toolCaches.widget step 1: widget-org/setup-widget@v2 now points at \(moved) (was \(widgetSHA)); rebuilding with the new commit. Pin a 40-hex sha to keep it fixed.") == 1)
        #expect(again.contentKey != first.contentKey)
        #expect(again.plan.changes(since: first) == ["step 1 widget-org/setup-widget@v2 at beef222"])
    }

    @Test func theStepsArchiveIsAlsoPutInTheArchiveFolder() async throws {
        let build = try await StepsBuild(widget())

        let prepared = try await build.cycle.prepare(previous: nil)

        #expect(prepared.archives.keys.contains("widget-org_setup-widget/\(widgetSHA).tar.gz"))
        let actions = try String(contentsOf: prepared.share.appendingPathComponent("actions.tsv"), encoding: .utf8)
        #expect(actions.contains("add\twidget-org_setup-widget\t\(widgetSHA)\tactions/widget-org_setup-widget-\(widgetSHA).tar.gz"))
        #expect(FileManager.default.fileExists(atPath: prepared.share.appendingPathComponent("steps/node/node24/node").path))
        #expect(try String(contentsOf: prepared.share.appendingPathComponent("steps/node.txt"), encoding: .utf8) == "node24\n")
    }

    // MARK: The lock file

    @Test func theLockFileRecordsWhatJobsGetAndWhatTheStepsAskedFor() async throws {
        let token = "ghp_lockTok3n"
        let env = ["WIDGET_HOME": "${volume}/widget", "WIDGET_CHANNEL": "stable"]
        let commands = ["widget": "${volume}/widget/bin/widget"]
        let build = try await StepsBuild(widget(env: env, commands: commands), token: token)
        let volume = "/Volumes/SandToolCache-widget"
        var step = ToolCacheStepReport.Step(number: 1, seconds: 12, result: "success", lastLine: "installed 2.1.0", node: "v24.3.0")
        step.outputs = ["widget-version": "2.1.0", "secret-thing": "***"]
        step.additions = .init(path: ["\(volume)/widget/bin"], env: ["GOROOT": "\(volume)/widget", "WIDGET_HOME": "\(volume)/widget", "WIDGET_FLAGS": "fast"])
        step.maskedInputs = ["channel"]
        let report = ToolCacheStepReport(steps: [step], candidates: [
            .init(id: "c1", step: 1, kind: "env", name: "GOROOT", value: "\(volume)/widget"),
            .init(id: "c2", step: 1, kind: "env", name: "WIDGET_HOME", value: "\(volume)/widget"),
            .init(id: "c3", step: 1, kind: "path", value: "\(volume)/widget/bin"),
        ])
        build.rig.answers.update {
            $0["SAND_TCB_STEP=steps"] = { _ in succeeded(try reportLine(report)) }
            $0["SAND_TCB_STEP=checks"] = { _ in
                succeeded("""
                    SAND_TCB entry Widget/2.1.0/arm64
                    SAND_TCB checked command.widget 1 1 \(base64("\(volume)/widget/bin/widget"))
                    SAND_TCB checked env.WIDGET_HOME 1 1 \(base64("\(volume)/widget"))
                    SAND_TCB checked c1 1 1 \(base64("\(volume)/widget"))
                    SAND_TCB checked c2 1 1 \(base64("\(volume)/widget"))
                    SAND_TCB checked c3 1 1 \(base64("\(volume)/widget/bin"))
                    SAND_TCB exec c3 2 \(base64("widget")) \(base64("widgetc"))

                    """)
            }
        }

        let lock = try await build.build(try await build.cycle.prepare(previous: nil))

        #expect(lock.exported == .init(volume: volume, env: env, commands: commands, toolCache: ["Widget/2.1.0/arm64"]))
        #expect(lock.toolCache == [.init(entry: "Widget/2.1.0/arm64", minimumOS: "26.0", madeBy: "steps")])
        #expect(lock.suggested == .init(env: ["GOROOT": "${volume}/widget"]))
        #expect(lock.executables == [.init(step: 1, folder: "${volume}/widget/bin", names: ["widget", "widgetc"], more: nil)])
        #expect(lock.notSuggested == [
            .init(step: 1, kind: "env", name: "WIDGET_FLAGS", path: nil, reason: "a value, not a path inside the cache volume; write it yourself if jobs need it"),
            .init(step: 1, kind: "env", name: "WIDGET_HOME", path: nil, reason: "not a tool location name; write it yourself if jobs need it"),
        ])
        #expect(lock.checked?.contains(.init(value: "${volume}/widget/bin/widget", resolved: "\(volume)/widget/bin/widget", exists: true, inside: true)) == true)
        let recorded = try #require(lock.steps?.first)
        #expect(recorded.uses == "widget-org/setup-widget@v2")
        #expect(recorded.ref == "v2")
        #expect(recorded.sha == widgetSHA)
        #expect(recorded.using == "node24")
        #expect(recorded.node == "v24.3.0")
        #expect(recorded.runner == "2.330.0")
        #expect(recorded.inputs["token"]?.value == "***")
        #expect(recorded.inputs["api-token"]?.value == "***")
        #expect(recorded.inputs["channel"]?.value == "***")
        #expect(recorded.inputs["cache"] == .init(value: "false", forced: true))
        #expect(recorded.inputs["widget-version"] == .init(value: "2.x"))
        #expect(recorded.outputs == ["widget-version": "2.1.0", "secret-thing": "***"])
        #expect(recorded.seconds == 12)
        #expect(!String(decoding: try Data(contentsOf: URL(fileURLWithPath: build.rig.files.lockFile)), as: UTF8.self).contains(token))
        #expect(build.rig.lines.count("tool cache build: toolCaches.widget: the steps asked to add 1 PATH entries and 3 variables; jobs get none of them") == 1)
        #expect(build.rig.lines.count("tool cache build:   env: GOROOT: ${volume}/widget") == 1)
        #expect(build.rig.lines.count("tool cache build:   executables in \"${volume}/widget/bin\" (step 1): widget, widgetc; to expose one, write commands: { widget: ${volume}/widget/bin/widget }") == 1)
        #expect(build.rig.lines.count("tool cache build:   tool-cache entries jobs get: Widget/2.1.0/arm64") == 1)
    }

    @Test func aStepThatFailsFailsTheBuildWithItsLastLine() async throws {
        let build = try await StepsBuild(widget())
        build.rig.answers.update {
            $0["SAND_TCB_STEP=steps"] = { _ in
                throw ProcessRunnerError.failed(exitCode: 18, stdout: "", stderr: "step 1: widget-org/setup-widget@v2 (main) exited with 1: no widget 2.x for \u{1B}[31mmacOS\n", command: ["ssh"])
            }
        }

        let failure = await #expect(throws: ToolCacheBuildFailure.self) { try await build.build(try await build.cycle.prepare(previous: nil)) }

        #expect(failure?.step == "steps")
        #expect(failure?.reason == "toolCaches.widget step 1: widget-org/setup-widget@v2 (main) exited with 1: no widget 2.x for \\x1B[31mmacOS")
        #expect(!build.rig.host.isListed(build.rig.builderVM))
    }

    @Test func stepsThatEndWithoutAReportFailTheBuild() async throws {
        let build = try await StepsBuild(widget())
        build.rig.answers.update { $0["SAND_TCB_STEP=steps"] = { _ in succeeded("SAND_TCB stepsreport eyJzdGVwcyI6\n") } }

        let failure = await #expect(throws: ToolCacheBuildFailure.self) { try await build.build(try await build.cycle.prepare(previous: nil)) }

        #expect(failure?.step == "steps")
        #expect(failure?.reason == "the steps ended, but the driver's report of them cannot be read")
    }

    @Test func aDriverFailureOutsideAStepIsPrintedEscaped() {
        #expect(ToolCacheBuilderGuest.reason(exitCode: 18, stderr: "Invalid format '\u{1B}[2Jx'\n") == "a setup step failed (Invalid format '\\x1B[2Jx')")
    }

    @Test func aScanThatCannotReadTheVolumeDiscardsTheBuild() async throws {
        let build = try await StepsBuild(widget(), token: "ghp_unreadTok3n")
        build.rig.answers.update {
            $0["SAND_TCB_STEP=checks"] = { _ in throw ProcessRunnerError.failed(exitCode: 19, stdout: "", stderr: "grep: /Volumes/SandToolCache-widget/x: Operation not permitted\n", command: ["ssh"]) }
        }

        let failure = await #expect(throws: ToolCacheBuildFailure.self) { try await build.build(try await build.cycle.prepare(previous: nil)) }

        #expect(failure?.reason == "toolCaches.widget: the token scan could not read the whole volume (grep: /Volumes/SandToolCache-widget/x: Operation not permitted); the build is discarded")
    }

    @Test func aLinkAmongTheEntriesOrACopyOfTheTokenDiscardsTheBuild() async throws {
        let build = try await StepsBuild(widget())
        build.rig.answers.update {
            $0["SAND_TCB_STEP=checks"] = { _ in throw ProcessRunnerError.failed(exitCode: 16, stdout: "", stderr: "hostedtoolcache/node/24.0.0 is a link (to /usr/local)\n", command: ["ssh"]) }
        }
        let link = await #expect(throws: ToolCacheBuildFailure.self) { try await build.build(try await build.cycle.prepare(previous: nil)) }
        #expect(link?.reason == "toolCaches.widget: hostedtoolcache/node/24.0.0 is a link (to /usr/local); tool-cache entries must be real folders, so the build is discarded")
        #expect(!FileManager.default.fileExists(atPath: build.rig.image))

        build.rig.answers.update {
            $0["SAND_TCB_STEP=checks"] = { _ in throw ProcessRunnerError.failed(exitCode: 17, stdout: "", stderr: "${volume}/widget/.npmrc\n", command: ["ssh"]) }
        }
        let token = await #expect(throws: ToolCacheBuildFailure.self) { try await build.build(try await build.cycle.prepare(previous: nil)) }
        #expect(token?.reason == "toolCaches.widget: ${volume}/widget/.npmrc holds the token from host.caches.dotComTokenPath; the build is discarded")
        #expect(build.rig.leftovers.isEmpty)
    }

    @Test func driverNotesAndKeptNamesAreLoggedEscaped() async throws {
        let build = try await StepsBuild(widget())
        let report = ToolCacheStepReport(
            steps: [.init(number: 1, seconds: 3, result: "success")], kept: [.init(step: 1, name: "RUNNER_TEMP")], nodeOptions: [1],
            notes: [.init(step: 1, kind: "warning", text: "slow \u{1B}[2J mirror\nsecond line")]
        )
        build.rig.answers.update { $0["SAND_TCB_STEP=steps"] = { _ in succeeded(try reportLine(report)) } }

        _ = try await build.build(try await build.cycle.prepare(previous: nil))

        #expect(build.rig.lines.count("tool cache build: toolCaches.widget step 1: Can't store NODE_OPTIONS output parameter using '$GITHUB_ENV' command. The line is ignored, as the runner ignores it.") == 1)
        #expect(build.rig.lines.count("tool cache build: toolCaches.widget step 1 wrote RUNNER_TEMP to GITHUB_ENV; later steps keep the value sand set, and the line is recorded") == 1)
        #expect(build.rig.lines.count("tool cache build: toolCaches.widget step 1: warning: \"slow \\x1B[2J mirror\\nsecond line\"") == 1)
        #expect(build.rig.lines.count("tool cache build: toolCaches.widget: the steps asked to add nothing beyond what toolCaches.widget.env and .commands already give jobs") == 1)
    }

    @Test func theStepsRunAfterThePythonStepAndBeforeTheScript() async throws {
        let build = try await StepsBuild(.init(tools: .init(add: ["node": ["24.*"]]), steps: [.init(uses: "widget-org/setup-widget@v2", with: ["widget-version": "2.x"])], script: "widget --version"))

        _ = try await build.build(try await build.cycle.prepare(previous: nil))

        #expect(build.rig.stepNames == ["prepare", "tool1", "steps", "script", "prepare", "actions", "checks", "finish"])
        let script = try #require(build.rig.guest.texts.first { $0.contains("widget --version") })
        #expect(script.contains(". \"$HOME/.sand-tcb/work/script.env\""))
        #expect(build.rig.guest.texts.contains { $0.contains("SAND_TCB_STEP=checks") && $0.contains("SAND_TCB_PYTHON=") == false })
    }

    @Test func theChecksGetThePythonVersionsSandInstalledInTheirOwnText() async throws {
        let rig = try CycleRig(toolCache: .init(tools: .init(add: ["python": ["3.12.*"]])))

        _ = try await rig.build()

        #expect(rig.guest.texts.contains { $0.contains("SAND_TCB_STEP=checks") && $0.contains("SAND_TCB_PYTHON='3.12.10'\n") })
    }

    // A command the build left missing is not something jobs get, so the lock file and doctor do not say they do.
    @Test func whatJobsGetLeavesOutACommandTheBuildLeftMissingOrOutside() async throws {
        let commands = ["widget": "${volume}/widget/bin/widget", "widgetc": "${volume}/widget/bin/widgetc", "widgetd": "${volume}/widget/bin/widgetd"]
        let env = ["WIDGET_HOME": "${volume}/widget", "WIDGET_OUT": "${volume}/out", "WIDGET_LATER": "${volume}/later"]
        let build = try await StepsBuild(widget(env: env, commands: commands))
        let volume = "/Volumes/SandToolCache-widget"
        build.rig.answers.update {
            $0["SAND_TCB_STEP=checks"] = { _ in
                succeeded("""
                    SAND_TCB checked command.widget 1 1 \(base64("\(volume)/widget/bin/widget"))
                    SAND_TCB checked command.widgetc 0 1 \(base64("\(volume)/widget/bin/widgetc"))
                    SAND_TCB checked command.widgetd 1 0 \(base64("/usr/local/bin/widgetd"))
                    SAND_TCB checked env.WIDGET_HOME 1 1 \(base64("\(volume)/widget"))
                    SAND_TCB checked env.WIDGET_OUT 1 0 \(base64("/usr/local"))
                    SAND_TCB checked env.WIDGET_LATER 0 1 \(base64("\(volume)/later"))

                    """)
            }
        }

        let lock = try await build.build(try await build.cycle.prepare(previous: nil))

        #expect(lock.exported?.commands == ["widget": "${volume}/widget/bin/widget"])
        #expect(lock.exported?.env == ["WIDGET_HOME": "${volume}/widget", "WIDGET_LATER": "${volume}/later"])
        let doctor = ToolCacheDoctor.givenLines(build.cycle.target.spec, lock)
        #expect(doctor.first?.contains("jobs get WIDGET_HOME, WIDGET_LATER, the commands widget, and no tool-cache entries.") == true)
        #expect(doctor.contains("toolCaches.widget.commands.widgetc was not found in the last build"))
        #expect(doctor.contains("toolCaches.widget.commands.widgetd led outside the cache volume in the last build"))
        #expect(!doctor.contains { $0.contains("was added after the last build") })
    }

    // An entry a step or the script made carries only the builder's major, so every guest of that major links it.
    @Test func entriesAStepMadeCarryTheBuildersMajorAndANameNoGuestLinksIsLeftOut() {
        let entries = ToolCacheBuildCycle.entries(tools: [], found: ["Java_Temurin-Hotspot_jdk/21.0.5-11/arm64", "x/1/arm64\u{1B}[2J", "../1/arm64", "a/b"], builderMacOS: "15.6.1")
        #expect(entries == [.init(entry: "Java_Temurin-Hotspot_jdk/21.0.5-11/arm64", minimumOS: "15.0", madeBy: "steps")])
    }

    @Test func aScriptThatMadeEntriesSaysWhatJobsGetAtTheEndOfTheBuildAndInDoctor() async throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        rig.answers.update {
            $0["SAND_TCB_STEP=checks"] = { _ in succeeded("SAND_TCB entry node/20.19.0/arm64\n") }
        }

        let lock = try await rig.build()

        #expect(lock.toolCache?.last == .init(entry: "node/20.19.0/arm64", minimumOS: "26.0", madeBy: "steps"))
        #expect(rig.lines.lines.contains { $0.contains("tool cache build: toolCaches.github: tool-cache entries jobs get: ") && $0.hasSuffix(", node/20.19.0/arm64") })
        let doctor = ToolCacheDoctor.givenLines(rig.spec, lock)
        #expect(doctor.first?.contains("jobs get no variables, no commands, and the tool-cache entries ") == true)
        #expect(doctor.first?.hasSuffix(", node/20.19.0/arm64.") == true)
    }

    // MARK: Suggestions

    private static let volume = "/Volumes/SandToolCache-widget"

    private static func suggestions(_ env: [String: String], paths: [String] = [], cacheEnv: [String: String] = [:], linux: Bool = false, mount: String = volume, inside: Bool = true) -> ToolCacheSuggestions {
        var step = ToolCacheStepReport.Step(number: 1, result: "success")
        step.additions = .init(path: paths, env: env)
        var candidates: [ToolCacheStepReport.Candidate] = []
        var checks = ToolCacheChecks()
        for (index, name) in env.keys.sorted().enumerated() where (env[name] ?? "").hasPrefix("/") {
            candidates.append(.init(id: "e\(index)", step: 1, kind: "env", name: name, value: env[name] ?? ""))
            checks.resolved["e\(index)"] = .init(exists: true, inside: inside, resolved: env[name] ?? "")
        }
        for (index, path) in paths.enumerated() where path.hasPrefix("/") {
            candidates.append(.init(id: "p\(index)", step: 1, kind: "path", value: path))
            checks.resolved["p\(index)"] = .init(exists: true, inside: inside, resolved: path)
        }
        let report = ToolCacheStepReport(steps: [step], candidates: candidates)
        return ToolCacheSuggestions.make(cache: "widget", env: cacheEnv, commands: [:], mountPoint: mount, linux: linux, report: report, checks: checks)
    }

    @Test(arguments: ["ACTIONS_RUNNER_HOOK_JOB_STARTED", "BASH_ENV", "XDG_CONFIG_HOME", "DYLD_INSERT_LIBRARIES", "JAVA_HOME_21_ARM64_EXTRA"])
    func namesThatAreNoToolLocationAreNeverSuggested(name: String) {
        let found = Self.suggestions([name: "\(Self.volume)/widget/hook.sh"])
        #expect(found.suggested.isEmpty)
        #expect(found.notSuggested == [.init(step: 1, kind: "env", name: name, path: nil, reason: "not a tool location name; write it yourself if jobs need it")])
    }

    @Test(arguments: ["DOTNET_ROOT", "JAVA_HOME", "JAVA_HOME_21_ARM64", "JAVA_HOME_21_AARCH64", "JAVA_HOME_17_X64", "GRAALVM_HOME", "GOROOT", "ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_NDK_HOME"])
    func aToolLocationUnderTheVolumeIsSuggested(name: String) {
        #expect(Self.suggestions([name: "\(Self.volume)/sdk"]).suggested == [name: "${volume}/sdk"])
    }

    @Test func aMaskedValueIsNeverSuggested() {
        let found = Self.suggestions(["DOTNET_ROOT": "***"], paths: ["***"])
        #expect(found.suggested.isEmpty)
        #expect(found.notSuggested.map(\.reason) == ["holds a masked value", "holds a masked value"])
    }

    @Test func aValueGetsTheValueReason() {
        let found = Self.suggestions(["GOTOOLCHAIN": "local"])
        #expect(found.notSuggested == [.init(step: 1, kind: "env", name: "GOTOOLCHAIN", path: nil, reason: "a value, not a path inside the cache volume; write it yourself if jobs need it")])
    }

    @Test func theLinuxToolCacheFolderIsMappedIntoTheVolume() {
        let java = "/opt/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64"
        let found = Self.suggestions(["JAVA_HOME": java], paths: [java + "/bin"], linux: true, mount: "/mnt/sand-tool-cache/widget")
        #expect(found.suggested == ["JAVA_HOME": "${volume}/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64"])
        #expect(found.executables == [.init(step: 1, folder: "${volume}/hostedtoolcache/Java_Temurin-Hotspot_jdk/21.0.5-11/arm64/bin", names: [])])
        #expect(found.notSuggested.isEmpty)
        #expect(Self.suggestions([:], paths: [java + "/bin"], mount: "/mnt/sand-tool-cache/widget").notSuggested.map(\.reason) == ["outside the cache volume"])
    }

    @Test func eachOtherReasonIsGiven() {
        #expect(Self.suggestions(["JAVA_HOME": "/Library/Java/Home"]).notSuggested.map(\.reason) == ["outside the cache volume"])
        #expect(Self.suggestions(["JAVA_HOME": "\(Self.volume)/jdk"], inside: false).notSuggested.map(\.reason) == ["resolves outside the cache volume"])
        #expect(Self.suggestions(["JAVA_HOME": "\(Self.volume)/jdk dir"]).notSuggested.map(\.reason) == ["holds characters a cache's env cannot"])
        #expect(Self.suggestions(["RUNNER_TEMP": "\(Self.volume)/tmp"]).notSuggested.map(\.reason) == ["a name sand sets"])
        #expect(Self.suggestions(["DOTNET_ROOT": "\(Self.volume)/dotnet"], cacheEnv: ["DOTNET_ROOT": "${volume}/dotnet"]).notSuggested.map(\.reason) == ["env already sets DOTNET_ROOT to ${volume}/dotnet"])
        #expect(Self.suggestions([:], paths: ["/usr/local/bin"]).notSuggested.map(\.reason) == ["outside the cache volume"])
        #expect(Self.suggestions([:], paths: ["\(Self.volume)/bin"], inside: false).notSuggested.map(\.reason) == ["resolves outside the cache volume"])
        #expect(Self.suggestions([:], paths: ["bin"]).notSuggested.map(\.reason) == ["a value, not a path inside the cache volume; write it yourself if jobs need it"])
    }

    @Test func aPathWithEscapeAndNewlineIsPrintedEscapedOnOneLine() {
        let path = "/Users/admin/\u{1B}[2Jclear\nnext"
        let found = Self.suggestions([:], paths: [path])
        var step = ToolCacheStepReport.Step(number: 1, result: "success")
        step.additions = .init(path: [path])
        let lines = found.lines(cache: "widget", report: ToolCacheStepReport(steps: [step]), entries: [.init(entry: "x/1/arm64\u{1B}[2J", minimumOS: nil, madeBy: "steps")])
        let line = lines.first { $0.hasPrefix("  not suggested:") }
        #expect(line == "  not suggested: \"/Users/admin/\\x1B[2Jclear\\nnext\" (step 1): outside the cache volume")
        #expect(lines.last == "  tool-cache entries jobs get: x/1/arm64\\x1B[2J")
        #expect(!lines.joined().contains("\u{1B}"))
        #expect(lines.allSatisfy { !$0.contains("\n") })
    }

    @Test func stepTextSpellsOutControlCharactersAndCutsLongValues() {
        #expect(StepText.quoted("a\tb\u{7F}c\u{85}d\ne") == "\"a\\x09b\\x7Fc\\x85d\\ne\"")
        #expect(StepText.escaped(String(repeating: "x", count: 300)) == String(repeating: "x", count: 256) + "...")
        #expect(StepText.escaped("JAVA_HOME") == "JAVA_HOME")
    }

    @Test func theCommandAndEnvChecksSayWhatJobsDoNotGet() {
        var checks = ToolCacheChecks()
        checks.resolved["command.widget"] = .init(exists: false, inside: true, resolved: "\(Self.volume)/widget/bin/widget")
        checks.resolved["command.widgetc"] = .init(exists: true, inside: false, resolved: "/usr/local/bin/widgetc")
        checks.resolved["env.WIDGET_HOME"] = .init(exists: false, inside: true, resolved: "\(Self.volume)/widget")
        let commands = ["widget": "${volume}/widget/bin/widget", "widgetc": "${volume}/widget/bin/widgetc"]
        let env = ["WIDGET_HOME": "${volume}/widget"]
        let found = ToolCacheSuggestions.make(cache: "widget", env: env, commands: commands, mountPoint: Self.volume, report: nil, checks: checks)
        #expect(found.problems(cache: "widget", env: env, commands: commands) == [
            "toolCaches.widget.commands.widget: ${volume}/widget/bin/widget does not exist after the build; jobs do not get widget",
            "toolCaches.widget.commands.widgetc: ${volume}/widget/bin/widgetc resolves outside the cache volume (/usr/local/bin/widgetc); jobs do not get widgetc",
            "toolCaches.widget.env: WIDGET_HOME: ${volume}/widget does not exist after the build; jobs still get it, since a job may make it",
        ])
    }

    // MARK: The fingerprint

    @Test func theFingerprintFollowsEnvForAStepsCacheButNotForAToolsCacheAndNeverCommands() {
        let steps = Config.ToolCacheDefinition(steps: [.init(uses: "widget-org/setup-widget@v2", with: ["widget-version": "2.x"])], env: ["WIDGET_HOME": "${volume}/a"])
        var otherEnv = steps
        otherEnv.env = ["WIDGET_HOME": "${volume}/b"]
        var otherCommands = steps
        otherCommands.commands = ["widget": "${volume}/a/widget"]
        var otherWith = steps
        otherWith.steps = [.init(uses: "widget-org/setup-widget@v2", with: ["widget-version": "3.x"])]
        #expect(spec(steps).fingerprint != spec(otherEnv).fingerprint)
        #expect(spec(steps).fingerprint == spec(otherCommands).fingerprint)
        #expect(spec(steps).fingerprint != spec(otherWith).fingerprint)

        let tools = Config.ToolCacheDefinition(tools: .init(add: ["node": ["24.*"]]), env: ["NODE_EXTRA": "${volume}/a"])
        var toolsOtherEnv = tools
        toolsOtherEnv.env = ["NODE_EXTRA": "${volume}/b"]
        var toolsCommands = tools
        toolsCommands.commands = ["node24": "${volume}/hostedtoolcache/node/24.0.0/arm64/bin/node"]
        #expect(spec(tools).fingerprint == spec(toolsOtherEnv).fingerprint)
        #expect(spec(tools).fingerprint == spec(toolsCommands).fingerprint)

        let script = Config.ToolCacheDefinition(script: "make", env: ["A": "1"])
        var scriptOtherEnv = script
        scriptOtherEnv.env = ["A": "2"]
        #expect(spec(script).fingerprint != spec(scriptOtherEnv).fingerprint)
    }

    // MARK: The .NET example

    @Test func theDotNetExampleBuildsAsTheDesignSays() async throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/sample_runner_types_tool_cache_dotnet.yml").path
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(ConfigKeys.issues(yaml: text).isEmpty)
        let key = try TemporaryFolders.make("dotnet-example").appendingPathComponent("github-app.pem")
        try Data("key".utf8).writeUnsynced(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let config = try Config.load(data: Data(text.replacingOccurrences(of: "~/.config/sand/github-app.pem", with: key.path).utf8))
        let issues = ConfigValidator().validate(config)
        #expect(issues.isEmpty, "\(issues.map(\.message))")
        let definition = try #require(config.toolCaches.entries["dotnet"]?.definition)
        #expect(definition.steps?.first?.with == ["dotnet-version": "8.0.x\n10.0.x\n"])

        let build = try await StepsBuild(definition, action: ActionFixtures.gadgetSDK.replacingOccurrences(of: "gadget-version", with: "dotnet-version"))
        let volume = "/Volumes/SandToolCache-widget"
        let prepared = try await build.cycle.prepare(previous: nil)
        let step = try #require(prepared.steps?.steps.first)
        #expect(step.action.using == "node24")
        #expect(step.action.main == "dist/setup/index.js")
        #expect(step.action.post == "dist/cache-save/index.js")
        #expect(step.action.postIf == "success()")
        #expect(step.check.inputs["dotnet-version"] == .init(value: "8.0.x\n10.0.x\n"))
        #expect(!prepared.target.spec.buildsOnNewest)

        var ran = ToolCacheStepReport.Step(number: 1, seconds: 95, result: "success")
        ran.outputs = ["dotnet-version": "10.0.100"]
        ran.additions = .init(path: ["\(volume)/dotnet"], env: ["DOTNET_ROOT": "\(volume)/dotnet"])
        let report = ToolCacheStepReport(steps: [ran], candidates: [
            .init(id: "c1", step: 1, kind: "env", name: "DOTNET_ROOT", value: "\(volume)/dotnet"), .init(id: "c2", step: 1, kind: "path", value: "\(volume)/dotnet"),
        ])
        build.rig.answers.update {
            $0["SAND_TCB_STEP=steps"] = { _ in succeeded(try reportLine(report)) }
            $0["SAND_TCB_STEP=checks"] = { _ in
                succeeded("""
                    SAND_TCB checked command.dotnet 1 1 \(base64("\(volume)/dotnet/dotnet"))
                    SAND_TCB checked env.DOTNET_INSTALL_DIR 1 1 \(base64("\(volume)/dotnet"))
                    SAND_TCB checked env.DOTNET_ROOT 1 1 \(base64("\(volume)/dotnet"))
                    SAND_TCB checked c1 1 1 \(base64("\(volume)/dotnet"))
                    SAND_TCB checked c2 1 1 \(base64("\(volume)/dotnet"))
                    SAND_TCB exec c2 1 \(base64("dotnet"))

                    """)
            }
        }

        let lock = try await build.build(prepared)

        #expect(build.rig.stepNames == ["prepare", "steps", "script", "prepare", "actions", "checks", "finish"])
        let lines = build.rig.lines.lines
        #expect(lines.contains { $0.hasSuffix("toolCaches.widget: the steps asked to add 1 PATH entries and 1 variables; jobs get none of them, only toolCaches.widget.env and .commands. Read each line before you copy it, because it applies to every job of every type that takes this cache.") })
        #expect(lines.contains { $0.hasSuffix("  not suggested: \"DOTNET_ROOT\" (step 1): env already sets DOTNET_ROOT to ${volume}/dotnet") })
        #expect(lines.contains { $0.hasSuffix("  executables in \"${volume}/dotnet\" (step 1): dotnet; to expose one, write commands: { dotnet: ${volume}/dotnet/dotnet }") })
        #expect(lock.exported?.commands == ["dotnet": "${volume}/dotnet/dotnet"])
        #expect(lock.steps?.first?.outputs == ["dotnet-version": "10.0.100"])
        #expect(lock.actions.added.isEmpty)
        let doctor = ToolCacheDoctor.givenLines(prepared.target.spec, lock)
        #expect(doctor.first?.hasPrefix("toolCaches.widget (built ") == true)
        #expect(doctor.first?.contains("jobs get DOTNET_CHECK_LATEST, DOTNET_INSTALL_DIR, DOTNET_ROOT, the commands dotnet, and no tool-cache entries. The steps also asked for \"DOTNET_ROOT\", \"${volume}/dotnet\", which jobs do not get.") == true)
    }

    // MARK: The driver's own rules, read in this process with JavaScriptCore

    private static func driverContext() throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript(ToolCacheStepsDriver.source)
        #expect(context.exception == nil, "\(String(describing: context.exception))")
        return context
    }

    private static func call(_ context: JSContext, _ script: String) -> Any? {
        let value = context.evaluateScript("JSON.stringify(\(script))")
        return value.flatMap { $0.isUndefined ? nil : $0.toString() }.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: [.fragmentsAllowed]) }
    }

    @Test func theDriverParsesFileCommandsByTheRunnersRules() throws {
        let context = try Self.driverContext()
        let pairs = Self.call(context, #"parseKeyValues("A=1\nWIDGET_HOME<<EOF\n/v/a\n/v/b\nEOF\nB=x=y\nEMPTY<<END\nEND\n")"#) as? [[String]]
        #expect(pairs == [["A", "1"], ["WIDGET_HOME", "/v/a\n/v/b"], ["B", "x=y"], ["EMPTY", ""]])
        let unclosed = context.evaluateScript(#"(function () { try { parseKeyValues("A<<EOF\nx\n"); return 'parsed'; } catch (e) { return e.message; } })()"#)?.toString()
        #expect(unclosed == "Invalid value. Matching delimiter not found 'EOF'")
        let paths = Self.call(context, #"parsePaths("/a\n\n/b\r\n/c\r/d")"#) as? [String]
        #expect(paths == ["/a", "/b", "/c", "/d"])
        #expect(Self.call(context, #"[inputName("dotnet-version"), inputName("a b")]"#) as? [String] == ["INPUT_DOTNET-VERSION", "INPUT_A_B"])
        #expect(Self.call(context, #"[isSandSet("runner_temp"), isSandSet("CI"), isSandSet("AGENT_TOOLSDIRECTORY"), isSandSet("DOTNET_ROOT")]"#) as? [Bool] == [true, true, true, false])
    }

    @Test func theDriverMasksAndReadsOnlyTheCommandsTheRunnerReads() throws {
        let context = try Self.driverContext()
        let result = Self.call(context, #"""
            (function () {
              const masker = makeMasker();
              masker.add('tok');
              const notes = [];
              readCommands('::add-mask::s3cret\n::error file=a.js,line=1::bad s3cret tok\n::set-env name=X::1\n::add-path::/x\n::stop-commands::pause\n::error::hidden\n::pause::\n::warning::slow%0Anext', masker, (kind, text) => notes.push([kind, masker.apply(text)]));
              return { notes: notes, holds: masker.holds('a s3cret b'), output: masker.apply('s3cret and tok') };
            })()
            """#) as? [String: Any]
        #expect(result?["notes"] as? [[String]] == [["error", "bad *** ***"], ["warning", "slow\nnext"]])
        #expect(result?["holds"] as? Bool == true)
        #expect(result?["output"] as? String == "*** and ***")
        #expect(Self.call(context, "[holds('success()', false), holds('success()', true), holds('failure()', true), holds('always()', true), holds('cancelled()', false), holds('!cancelled()', true)]") as? [Bool] == [true, false, true, true, false, true])
    }

    @Test func aGitHubEnvLineNeverReplacesANameSandSetsAndNodeOptionsIsIgnored() throws {
        let context = try Self.driverContext()
        let result = Self.call(context, #"""
            (function () {
              const record = { additions: { path: [], env: {} } };
              const report = { kept: [], nodeOptions: [] };
              const added = {};
              readEnvFile('DOTNET_ROOT=/v/dotnet\nGITHUB_TOKEN=x\nRUNNER_TEMP=/tmp/x\nINPUT_TOKEN=y\nCI=false\nagent_toolsdirectory=/x\nNODE_OPTIONS=--require /tmp/x.js\nnode_options=-r x\n', 3, record, report, added);
              return { added: added, recorded: Object.keys(record.additions.env).sort(), kept: report.kept.map((k) => k.name), nodeOptions: report.nodeOptions };
            })()
            """#) as? [String: Any]
        #expect(result?["added"] as? [String: String] == ["DOTNET_ROOT": "/v/dotnet"])
        #expect(result?["recorded"] as? [String] == ["CI", "DOTNET_ROOT", "GITHUB_TOKEN", "INPUT_TOKEN", "RUNNER_TEMP", "agent_toolsdirectory"])
        #expect(result?["kept"] as? [String] == ["GITHUB_TOKEN", "RUNNER_TEMP", "INPUT_TOKEN", "CI", "agent_toolsdirectory"])
        #expect(result?["nodeOptions"] as? [Int] == [3, 3])
    }

    @Test func aValueALaterStepMasksIsMaskedInNamesAndValuesAlike() throws {
        let context = try Self.driverContext()
        let record = Self.call(context, #"""
            (function () {
              const masker = makeMasker();
              const record = { number: 1, lastLine: 'done with abc', outputs: { 'out_abc': 'v', plain: 'ok', 'key': '/x/abc' }, additions: { path: ['/Volumes/X/abc/bin', '/v/bin'], env: { JAVA_HOME: '/Volumes/X/abc', X_abc: '1' } } };
              masker.add('abc');
              return maskRecord(record, masker);
            })()
            """#) as? [String: Any]
        let additions = record?["additions"] as? [String: Any]
        #expect(additions?["env"] as? [String: String] == ["JAVA_HOME": "***", "X_***": "1"])
        #expect(additions?["path"] as? [String] == ["***", "/v/bin"])
        #expect(record?["outputs"] as? [String: String] == ["out_***": "v", "plain": "ok", "key": "***"])
        #expect(record?["lastLine"] as? String == "done with ***")
    }

    /// What the driver leaves for the script, as it writes it from the steps' additions.
    private static func scriptEnv(_ added: [String: String], prepend: [String], masks: [String] = []) throws -> String {
        let context = try driverContext()
        context.setObject(added, forKeyedSubscript: "testAdded" as NSString)
        context.setObject(prepend, forKeyedSubscript: "testPrepend" as NSString)
        context.setObject(masks, forKeyedSubscript: "testMasks" as NSString)
        let text = context.evaluateScript("(function () { const m = makeMasker(); testMasks.forEach((v) => m.add(v)); return scriptEnv(testAdded, testPrepend, m); })()")?.toString()
        return try #require(text)
    }

    @Test func theScriptEnvironmentQuotesEveryValueAndLeavesOutWhatAShellCannotTakeOrIsMasked() throws {
        let text = try Self.scriptEnv(
            ["DOTNET_ROOT": "/v/dotnet", "QUOTE": "it's $(here)", "dotnet-version": "8", "PATH": "/elsewhere", "AUTH": "ghp_tok", "LINES": "a\nb"],
            prepend: ["/v/first", "/v/it's", "/v/ghp_tok/bin"], masks: ["ghp_tok"]
        )
        #expect(text == """
            export DOTNET_ROOT='/v/dotnet'
            export LINES='a
            b'
            export QUOTE='it'\\''s $(here)'
            PATH='/v/it'\\''s:/v/first'"${PATH:+:$PATH}"
            export PATH

            """)
    }

    // The script runs after the steps with what they added, as the design's .NET example needs for dotnet --list-sdks.
    @Test func theScriptSeesTheCacheEnvAndWhatTheStepsAddedToPathAndTheEnvironment() async throws {
        let home = try TemporaryFolders.make("script-home")
        let tools = home.appendingPathComponent("sdk")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho '8.0.404 [sdk]'\n".utf8).writeUnsynced(to: tools.appendingPathComponent("dotnet"))
        chmod(tools.appendingPathComponent("dotnet").path, 0o755)
        let work = home.appendingPathComponent(".sand-tcb/work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data(try Self.scriptEnv(["DOTNET_ROOT": tools.path, "RUNNER_TOOL_CACHE": "/elsewhere"], prepend: [tools.path]).utf8)
            .writeUnsynced(to: work.appendingPathComponent(ToolCacheStepsDriver.scriptEnvName))
        let text = ToolCacheBuilderGuest.userScript(
            "dotnet --list-sdks\nprintf '%s\\n' \"$DOTNET_INSTALL_DIR\" \"$DOTNET_CHECK_LATEST\" \"$DOTNET_ROOT\" \"$RUNNER_TOOL_CACHE\"",
            name: "widget", env: ["DOTNET_INSTALL_DIR": "${volume}/dotnet", "DOTNET_CHECK_LATEST": "false"], steps: true
        )
        let script = home.appendingPathComponent("script.sh")
        try Data(text.utf8).writeUnsynced(to: script)

        let run = try await runChild("/usr/bin/env", ["-i", "HOME=\(home.path)", "PATH=/usr/bin:/bin", "/bin/sh", script.path])

        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout == "8.0.404 [sdk]\n/Volumes/SandToolCache-widget/dotnet\nfalse\n\(tools.path)\n/Volumes/SandToolCache-widget/hostedtoolcache\n")
    }

    @Test func aScriptWithoutStepsGetsTheCacheEnvAndOneAfterStepsNeedsWhatTheyLeft() async throws {
        let home = try TemporaryFolders.make("script-home")
        let script = home.appendingPathComponent("script.sh")
        try Data(ToolCacheBuilderGuest.userScript("echo \"$ANDROID_HOME\"", name: "android", env: ["ANDROID_HOME": "${volume}/android-sdk"]).utf8).writeUnsynced(to: script)
        let alone = try await runChild("/usr/bin/env", ["-i", "HOME=\(home.path)", "/bin/sh", script.path])
        #expect(alone.status == 0, "\(alone.stderr)")
        #expect(alone.stdout == "/Volumes/SandToolCache-android/android-sdk\n")

        try Data(ToolCacheBuilderGuest.userScript("echo ran", name: "android", steps: true).utf8).writeUnsynced(to: script)
        let missing = try await runChild("/usr/bin/env", ["-i", "HOME=\(home.path)", "/bin/sh", script.path])
        #expect(missing.status == 1)
        #expect(missing.stdout.isEmpty)
        #expect(missing.stderr == "the steps left no $HOME/.sand-tcb/work/script.env for the script\n".replacingOccurrences(of: "$HOME", with: home.path))
    }

    // MARK: The driver, run with this Mac's node

    /// A builder's own disk with the share's copy, a volume and stand-in actions, and the driver run against it.
    private struct DriverRun {
        let root: URL
        var input: URL { root.appendingPathComponent(".sand-tcb/in") }
        var work: URL { root.appendingPathComponent(".sand-tcb/work") }
        var token: URL { root.appendingPathComponent(".sand-tcb/token") }
        var volume: URL { root.appendingPathComponent("Volumes/SandToolCache-widget") }

        init() throws {
            root = try TemporaryFolders.make("driver")
            for folder in [input.appendingPathComponent("steps/node/node24"), work, volume] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try FileManager.default.createSymbolicLink(atPath: input.appendingPathComponent("steps/node/node24/node").path, withDestinationPath: try #require(testNode))
            try Data(ToolCacheStepsDriver.source.utf8).writeUnsynced(to: input.appendingPathComponent("steps/driver.js"))
        }

        func action(_ number: Int, _ files: [String: String]) async throws {
            let archive = input.appendingPathComponent("actions/widget-org_step\(number)-\(widgetSHA).tar.gz")
            try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await ActionFixtures.tarball(files, top: "widget-org-step\(number)-abc").writeUnsynced(to: archive)
        }

        func step(_ number: Int, pre: Bool = true, post: Bool = true, postIf: String = "always()", inputs: [String: String] = [:], tokenInputs: [String] = []) -> ToolCacheDriverInput.Step {
            .init(
                number: number, uses: "widget-org/step\(number)@v1", repository: "widget-org/step\(number)", ref: "v1",
                archive: "actions/widget-org_step\(number)-\(widgetSHA).tar.gz", path: "", node: "node24", main: "main.js", pre: pre ? "pre.js" : nil, post: post ? "post.js" : nil,
                preIf: "always()", postIf: postIf, inputs: inputs, tokenInputs: tokenInputs
            )
        }

        func run(_ steps: [ToolCacheDriverInput.Step], env: [String: String] = [:]) async throws -> (run: ChildRun, report: ToolCacheStepReport?) {
            let input = ToolCacheDriverInput(os: "macOS", env: env, steps: steps)
            try ToolCacheBuildSpec.canonicalJSON(input).writeUnsynced(to: self.input.appendingPathComponent("steps/steps.json"))
            let run = try await runChild(try #require(testNode), [self.input.appendingPathComponent("steps/driver.js").path, self.input.path, work.path, token.path, volume.path], environment: [
                "PATH": "/usr/bin:/bin", "HOME": root.path, "GITHUB_TOKEN": "from-the-login-shell", "NODE_OPTIONS": "--no-warnings",
            ])
            let line = run.stdout.split(separator: "\n").first { $0.hasPrefix("SAND_TCB stepsreport ") }.map { String($0.dropFirst("SAND_TCB stepsreport ".count)) }
            return (run, ToolCacheStepReport.decode(line))
        }

        func read(_ name: String) -> String {
            (try? String(contentsOf: volume.appendingPathComponent(name), encoding: .utf8)) ?? ""
        }
    }

    private static func stage(_ name: String, _ extra: String = "") -> String {
        """
        const fs = require('fs');
        fs.appendFileSync(process.env.ORDER_FILE, process.env.INPUT_NAME + ' \(name)\\n');
        \(extra)
        """
    }

    @Test(.enabled(if: testNode != nil)) func theDriverRunsPresThenMainsThenPostsInReverseWithTheRunnersFileCommands() async throws {
        let driver = try DriverRun()
        try await driver.action(1, [
            "pre.js": Self.stage("pre"),
            "main.js": Self.stage("main", """
                fs.appendFileSync(process.env.GITHUB_ENV, 'WIDGET_HOME<<EOF\\n/v/a\\n/v/b\\nEOF\\nNODE_OPTIONS=--require /tmp/x.js\\nRUNNER_TEMP=/tmp/elsewhere\\n');
                fs.appendFileSync(process.env.GITHUB_PATH, '/first/bin\\n');
                fs.appendFileSync(process.env.GITHUB_STATE, 'saved=from-main\\n');
                fs.appendFileSync(process.env.GITHUB_OUTPUT, 'widget-version=2.1.0\\n');
                """),
            "post.js": Self.stage("post", "fs.appendFileSync(process.env.ORDER_FILE, 'state ' + process.env.STATE_saved + '\\n');"),
        ])
        try await driver.action(2, [
            "pre.js": Self.stage("pre"),
            "main.js": Self.stage("main", """
                fs.appendFileSync(process.env.GITHUB_PATH, '/second/bin\\n/first/bin\\n');
                fs.appendFileSync(process.env.ORDER_FILE, 'temp ' + (process.env.RUNNER_TEMP.endsWith('/temp') ? 'sand' : 'step') + '\\n');
                fs.appendFileSync(process.env.ORDER_FILE, 'options ' + (process.env.NODE_OPTIONS || 'none') + '\\n');
                fs.appendFileSync(process.env.ORDER_FILE, 'home ' + JSON.stringify(process.env.WIDGET_HOME) + '\\n');
                fs.appendFileSync(process.env.ORDER_FILE, 'token ' + (process.env.GITHUB_TOKEN || 'none') + '\\n');
                """),
            "post.js": Self.stage("post", "fs.appendFileSync(process.env.ORDER_FILE, 'path ' + process.env.PATH.split(':').slice(0, 2).join(':') + '\\n');"),
        ])

        let (run, report) = try await driver.run(
            [driver.step(1, inputs: ["name": "first"]), driver.step(2, inputs: ["name": "second"])], env: ["ORDER_FILE": "${volume}/order.txt"]
        )

        #expect(run.status == 0, "\(run.stderr)")
        #expect(driver.read("order.txt") == """
            first pre
            second pre
            first main
            second main
            temp sand
            options none
            home "/v/a\\n/v/b"
            token none
            second post
            path /first/bin:/second/bin
            first post
            state from-main

            """)
        let first = try #require(report?.steps.first)
        #expect(first.additions.env == ["WIDGET_HOME": "/v/a\n/v/b", "RUNNER_TEMP": "/tmp/elsewhere"])
        #expect(first.additions.path == ["/first/bin"])
        #expect(first.outputs == ["widget-version": "2.1.0"])
        #expect(report?.nodeOptions == [1])
        #expect(report?.kept == [.init(step: 1, name: "RUNNER_TEMP")])
        #expect(report?.steps.map(\.result) == ["success", "success"])
        let scriptEnv = try String(contentsOf: driver.work.appendingPathComponent(ToolCacheStepsDriver.scriptEnvName), encoding: .utf8)
        #expect(scriptEnv == "export WIDGET_HOME='/v/a\n/v/b'\nPATH='/first/bin:/second/bin'\"${PATH:+:$PATH}\"\nexport PATH\n")
    }

    @Test(.enabled(if: testNode != nil)) func aStepThatExitsNonZeroFailsTheDriverWithItsLastErrorAndPostsStillRun() async throws {
        let driver = try DriverRun()
        try await driver.action(1, [
            "main.js": Self.stage("main", "console.log('::error::no widget 2.x for this macOS'); process.exit(3);"),
            "post.js": Self.stage("post"),
        ])
        try await driver.action(2, ["main.js": Self.stage("main"), "post.js": Self.stage("post")])

        let (run, report) = try await driver.run([
            driver.step(1, pre: false, inputs: ["name": "first"]), driver.step(2, pre: false, postIf: "success()", inputs: ["name": "second"]),
        ], env: ["ORDER_FILE": "${volume}/order.txt"])

        #expect(run.status == 1)
        #expect(run.stderr.contains("step 1: widget-org/step1@v1 (main) exited with 3: no widget 2.x for this macOS"))
        #expect(driver.read("order.txt") == "first main\nfirst post\n")
        #expect(report?.steps.map(\.result) == ["failure", "skipped"])
    }

    @Test(.enabled(if: testNode != nil)) func theTokenReachesOnlyItsInputsIsMaskedAndItsFileGoesBeforeAnyStep() async throws {
        let driver = try DriverRun()
        try Data("ghp_driverTok\n".utf8).writeUnsynced(to: driver.token)
        try await driver.action(1, [
            "main.js": Self.stage("main", """
                fs.appendFileSync(process.env.ORDER_FILE, 'length ' + process.env.INPUT_TOKEN.length + '\\n');
                fs.appendFileSync(process.env.ORDER_FILE, 'file ' + (fs.existsSync(process.env.TOKEN_FILE) ? 'there' : 'gone') + '\\n');
                console.log('::add-mask::s3cret');
                fs.appendFileSync(process.env.GITHUB_OUTPUT, 'echo=' + process.env.INPUT_TOKEN + '\\nhidden=s3cret-1\\nplain=ok\\n');
                fs.appendFileSync(process.env.GITHUB_PATH, '/v/\\u001b[2Jbad\\n');
                """),
        ])

        let (run, report) = try await driver.run(
            [driver.step(1, pre: false, post: false, inputs: ["name": "first"], tokenInputs: ["token"])], env: ["ORDER_FILE": "${volume}/order.txt", "TOKEN_FILE": driver.token.path]
        )

        #expect(run.status == 0, "\(run.stderr)")
        #expect(driver.read("order.txt") == "first main\nlength 13\nfile gone\n")
        #expect(report?.steps.first?.outputs == ["echo": "***", "hidden": "***", "plain": "ok"])
        #expect(report?.steps.first?.additions.path == ["/v/\u{1B}[2Jbad"])
        #expect(!FileManager.default.fileExists(atPath: driver.token.path))
        #expect(!run.stdout.contains("ghp_driverTok"))
        let log = (try? String(contentsOf: driver.work.appendingPathComponent("steps.log"), encoding: .utf8)) ?? ""
        #expect(!log.contains("s3cret"))
        let lines = ToolCacheSuggestions.make(cache: "widget", env: [:], commands: [:], mountPoint: driver.volume.path, report: report, checks: ToolCacheChecks())
            .lines(cache: "widget", report: report, entries: [])
        #expect(lines.contains("  not suggested: \"/v/\\x1B[2Jbad\" (step 1): outside the cache volume"))
    }

    @Test(.enabled(if: testNode != nil)) func aFileCommandTheRunnerCannotReadFailsTheStepWithTheTokenMasked() async throws {
        let driver = try DriverRun()
        try Data("ghp_driverTok\n".utf8).writeUnsynced(to: driver.token)
        try await driver.action(1, [
            "main.js": Self.stage("main", "fs.appendFileSync(process.env.GITHUB_ENV, process.env.INPUT_TOKEN + '\\n');"),
            "post.js": Self.stage("post"),
        ])

        let (run, report) = try await driver.run([driver.step(1, pre: false, inputs: ["name": "first"], tokenInputs: ["token"])], env: ["ORDER_FILE": "${volume}/order.txt"])

        #expect(run.status == 1)
        #expect(run.stderr == "step 1: widget-org/step1@v1 (main) wrote a file command the runner cannot read: GITHUB_ENV: Invalid format '***'\n")
        #expect(driver.read("order.txt") == "first main\nfirst post\n")
        #expect(report?.steps.map(\.result) == ["failure"])
        #expect(!run.stdout.contains("ghp_driverTok"))
    }

    // MARK: The end-of-build checks, run against a folder

    /// The builder script's checks step under /bin/sh, against a builder's own disk in a temporary folder, with a sudo
    /// that runs the command as this user.
    private struct ChecksRun {
        let root: URL
        var volume: URL { root.appendingPathComponent("Volumes/SandToolCache-widget") }
        var toolCache: URL { volume.appendingPathComponent("hostedtoolcache") }
        var input: URL { root.appendingPathComponent(".sand-tcb/in") }

        init() throws {
            root = try TemporaryFolders.make("checks")
            for folder in [toolCache, input, root.appendingPathComponent(".sand-tcb/work")] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data().writeUnsynced(to: input.appendingPathComponent("plan.tsv"))
        }

        func folder(_ path: String) throws {
            try FileManager.default.createDirectory(at: volume.appendingPathComponent(path), withIntermediateDirectories: true)
        }

        func file(_ path: String, _ text: String = "", executable: Bool = false) throws {
            let url = volume.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).writeUnsynced(to: url)
            chmod(url.path, executable ? 0o755 : 0o644)
        }

        func run(checks: [String] = [], candidates: [String] = [], scan: String? = nil, python: [String] = []) async throws -> ChildRun {
            try Data(checks.map { $0 + "\n" }.joined().utf8).writeUnsynced(to: input.appendingPathComponent(ToolCacheBuilderGuest.checksList))
            try Data(candidates.map { $0 + "\n" }.joined().utf8).writeUnsynced(to: input.appendingPathComponent(ToolCacheBuilderGuest.candidatesList))
            if let scan {
                try Data(scan.utf8).writeUnsynced(to: root.appendingPathComponent(".sand-tcb/scan"))
            }
            let sudo = root.appendingPathComponent("sudo")
            try Data("#!/bin/sh\n[ \"$1\" = -n ] && shift\nexec \"$@\"\n".utf8).writeUnsynced(to: sudo)
            chmod(sudo.path, 0o755)
            let script = root.appendingPathComponent("checks.sh")
            try Data(ToolCacheBuilderGuest.command(.checks, name: "widget", scan: scan != nil, python: python).utf8).writeUnsynced(to: script)
            return try await runChild("/usr/bin/env", ["-i", "HOME=\(root.path)", "SAND_TCB_ROOT=\(root.path)", "SAND_TCB_SUDO=\(sudo.path)", "/bin/sh", script.path], in: root)
        }

        var scanLeft: Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".sand-tcb/scan").path)
        }
    }

    @Test(arguments: ["node", "node/24.0.0", "node/24.0.0/arm64", "node/24.0.0/arm64.complete"])
    func aLinkAmongTheToolCacheEntriesFailsTheBuild(link: String) async throws {
        let checks = try ChecksRun()
        let outside = try TemporaryFolders.make("outside")
        let parts = link.split(separator: "/").map(String.init)
        if parts.count > 1 {
            try checks.folder("hostedtoolcache/" + parts.dropLast().joined(separator: "/"))
        }
        try FileManager.default.createSymbolicLink(atPath: checks.toolCache.appendingPathComponent(link).path, withDestinationPath: outside.path)

        let run = try await checks.run()

        #expect(run.status == 16)
        #expect(run.stderr == "hostedtoolcache/\(link) is a link (to \(outside.path))\n")
    }

    @Test(arguments: ["hostedtoolcache", "Library", "Library/Frameworks", "Library/Frameworks/Python.framework"])
    func aLinkInPlaceOfAFolderThatHoldsEntriesFailsTheBuild(folder: String) async throws {
        let checks = try ChecksRun()
        let outside = try TemporaryFolders.make("outside")
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("node/24.0.0/arm64"), withIntermediateDirectories: true)
        try Data().writeUnsynced(to: outside.appendingPathComponent("node/24.0.0/arm64.complete"))
        if folder == "hostedtoolcache" {
            try FileManager.default.removeItem(at: checks.toolCache)
        } else {
            try checks.folder((folder as NSString).deletingLastPathComponent)
        }
        try FileManager.default.createSymbolicLink(atPath: checks.volume.appendingPathComponent(folder).path, withDestinationPath: outside.path)

        let run = try await checks.run()

        #expect(run.status == 16)
        #expect(run.stderr == "\(folder) is a link (to \(outside.path))\n")
    }

    @Test func sandsOwnPythonEntriesMayLinkIntoTheirFramework() async throws {
        let checks = try ChecksRun()
        try checks.folder("hostedtoolcache/Python/3.12.10")
        try FileManager.default.createSymbolicLink(atPath: checks.toolCache.appendingPathComponent("Python/3.12.10/arm64").path, withDestinationPath: "/Library/Frameworks/Python.framework/Versions/3.12")

        #expect(try await checks.run(python: ["3.12.10"]).status == 0)
    }

    // The plan in the builder's copy of the share is written by the same user the steps run as, so only the versions
    // in the step's own text count, and only for a link into the framework.
    @Test func aPythonEntryOnlyThePlanOrAStepNamesMayNotBeALink() async throws {
        let forged = try ChecksRun()
        try Data("setup\tPython\t9.9.9\tpython.tar.gz\tPython\n".utf8).writeUnsynced(to: forged.input.appendingPathComponent("plan.tsv"))
        try forged.folder("hostedtoolcache/Python/9.9.9")
        try FileManager.default.createSymbolicLink(atPath: forged.toolCache.appendingPathComponent("Python/9.9.9/arm64").path, withDestinationPath: "/Library/Frameworks/Python.framework/Versions/9.9")
        let run = try await forged.run(python: ["3.12.10"])
        #expect(run.status == 16)
        #expect(run.stderr == "hostedtoolcache/Python/9.9.9/arm64 is a link (to /Library/Frameworks/Python.framework/Versions/9.9)\n")

        for target in ["/usr/local/x", "/Library/Frameworks/Python.framework/Versions/../../../../usr/local"] {
            let elsewhere = try ChecksRun()
            try elsewhere.folder("hostedtoolcache/Python/3.12.10")
            try FileManager.default.createSymbolicLink(atPath: elsewhere.toolCache.appendingPathComponent("Python/3.12.10/arm64").path, withDestinationPath: target)
            let refused = try await elsewhere.run(python: ["3.12.10"])
            #expect(refused.status == 16)
            #expect(refused.stderr == "hostedtoolcache/Python/3.12.10/arm64 is a link (to \(target))\n")
        }
    }

    @Test func realEntriesPassAndAreListedWithWhatThePathsResolveTo() async throws {
        let checks = try ChecksRun()
        try checks.folder("hostedtoolcache/Widget/2.1.0/arm64/bin")
        try checks.file("hostedtoolcache/Widget/2.1.0/arm64.complete")
        try checks.folder("hostedtoolcache/Half/1.0.0/arm64")
        try checks.file("widget/bin/widget", executable: true)
        try checks.file("widget/bin/README")
        try FileManager.default.createSymbolicLink(atPath: checks.volume.appendingPathComponent("widget/bin/escape").path, withDestinationPath: "/bin/sh")
        try FileManager.default.createSymbolicLink(atPath: checks.volume.appendingPathComponent("out").path, withDestinationPath: "/usr/bin")
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let real = try #require(realpath(checks.volume.path, &buffer).map { String(cString: $0) })

        let run = try await checks.run(
            checks: ["command.widget \(base64("/widget/bin/widget")) 0", "command.gone \(base64("/widget/bin/gone")) 0", "env.OUT \(base64("/out/x")) 0"],
            candidates: ["c1 \(base64(checks.volume.path + "/widget/bin")) 1"]
        )

        #expect(run.status == 0, "\(run.stderr)")
        let found = ToolCacheChecks(report: ToolCacheBuilderGuest.Report(stdout: run.stdout))
        #expect(found.entries == ["Widget/2.1.0/arm64"])
        #expect(found.resolved["command.widget"] == .init(exists: true, inside: true, resolved: "\(real)/widget/bin/widget"))
        #expect(found.resolved["command.gone"] == .init(exists: false, inside: true, resolved: "\(real)/widget/bin/gone"))
        #expect(found.resolved["env.OUT"]?.inside == false)
        #expect(found.executables["c1"]?.total == 1)
        #expect(found.executables["c1"]?.names == ["widget"])
    }

    @Test(arguments: ["plain", "base64", "base64 at offset 1", "base64 at offset 2", "x-access-token"])
    func theTokenScanFindsEachFormOfTheToken(form: String) async throws {
        let checks = try ChecksRun()
        let token = "ghp_scanTok3n"
        let text = switch form {
        case "plain": "//npm.example/:_authToken=\(token)\n"
        case "base64": "auth: \(base64(token))\n"
        case "base64 at offset 1": "auth: \(base64("{\(token)\"}"))\n"
        case "base64 at offset 2": "auth: \(base64("u:\(token)"))\n"
        default: "Authorization: basic \(base64("x-access-token:\(token)"))\n"
        }
        try checks.file("widget/.npmrc", text)
        try checks.file("widget/clean", "nothing here")

        let run = try await checks.run(scan: ToolCacheBuildCycle.tokenPatterns(token))

        #expect(run.status == 17)
        #expect(run.stderr == "${volume}/widget/.npmrc\n")
        #expect(!checks.scanLeft)
    }

    // The scan runs as root in the builder, so a file it still cannot read fails the build rather than pass unread.
    @Test func aFileTheScanCannotReadFailsTheBuild() async throws {
        let checks = try ChecksRun()
        try checks.file("widget/locked", "ghp_scanTok3n")
        chmod(checks.volume.appendingPathComponent("widget/locked").path, 0)
        defer { chmod(checks.volume.appendingPathComponent("widget/locked").path, 0o644) }

        let run = try await checks.run(scan: ToolCacheBuildCycle.tokenPatterns("ghp_scanTok3n"))

        #expect(run.status == 19)
        #expect(run.stderr.hasSuffix("widget/locked: Permission denied\n"))
        #expect(!checks.scanLeft)
    }

    @Test func aFIFOOnTheVolumeDoesNotHoldTheScanUp() async throws {
        let checks = try ChecksRun()
        try checks.file("widget/clean", "nothing here")
        #expect(mkfifo(checks.volume.appendingPathComponent("widget/pipe").path, 0o644) == 0)

        let run = try await checks.run(scan: ToolCacheBuildCycle.tokenPatterns("ghp_scanTok3n"))

        #expect(run.status == 0, "\(run.stderr)")
    }

    @Test func aCleanVolumePassesTheScanAndThePatternsGo() async throws {
        let checks = try ChecksRun()
        try checks.file("widget/clean", "nothing here")
        try FileManager.default.createSymbolicLink(atPath: checks.volume.appendingPathComponent("home").path, withDestinationPath: checks.root.appendingPathComponent(".sand-tcb").path)

        let run = try await checks.run(scan: ToolCacheBuildCycle.tokenPatterns("ghp_scanTok3n"))

        #expect(run.status == 0, "\(run.stderr)")
        #expect(!checks.scanLeft)
    }

    @Test func theStepsAndChecksScriptsAreValidShell() async throws {
        let folder = try TemporaryFolders.make("script")
        let file = folder.appendingPathComponent("checks.sh")
        try Data(ToolCacheBuilderGuest.command(.checks, name: "widget", scan: true).utf8).writeUnsynced(to: file)
        #expect(try await runChild("/bin/sh", ["-n", file.path]).status == 0)
        try Data(ToolCacheBuilderGuest.secretScript(ToolCacheBuilderGuest.tokenFile).utf8).writeUnsynced(to: file)
        #expect(try await runChild("/bin/sh", ["-n", file.path]).status == 0)
    }
}
