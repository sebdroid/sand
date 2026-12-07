import Foundation
import Testing
@testable import sand

// What a cache's env may give every job of every type that takes the cache.
@Suite(.removesTemporaryFolders)
struct ToolCacheEnvNameTests {
    private static let reach = "A cache's env reaches every program of every job of every type that takes the cache"

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml, suffix: ".yml").path)
    }

    // The issues about one env name of one cache, with the cache taken by a macOS type.
    private func envIssues(_ name: String, value: String = "x", cache: String = "tools", entry: String? = nil) throws -> [ConfigValidationIssue] {
        let body = entry ?? "{ script: echo, env: { \(name): \"\(value)\" } }"
        let config = try load("""
            toolCaches:
              \(cache): \(body)
            runnerTypes:
              - { name: box, vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [\(cache)] } }
            script:
              - { name: slot, runnerType: box, run: ./job.sh }
            """)
        return ConfigValidator().validate(config).filter { $0.message.hasPrefix("toolCaches.\(cache).env:") }
    }

    private func message(_ name: String, cache: String = "tools") throws -> String? {
        try envIssues(name, cache: cache).first?.message
    }

    @Test func sandsOwnNamesHaveTheirOwnMessages() throws {
        #expect(try envIssues("PATH") == [.init(severity: .error, message: "toolCaches.tools.env: PATH cannot be set here; name the programs inside the cache under toolCaches.tools.commands, and sand adds them to the end of PATH")])
        #expect(try envIssues("HOME") == [.init(severity: .error, message: "toolCaches.tools.env: HOME cannot be set here; every login, SSH command and tool in the guest depends on it")])
        for name in ["RUNNER_TOOL_CACHE", "AGENT_TOOLSDIRECTORY", "ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE"] {
            #expect(try envIssues(name) == [.init(severity: .error, message: "toolCaches.tools.env: \(name) is set by sand for the tool cache links, so a cache cannot set it")])
        }
    }

    @Test(arguments: [
        "ACTIONS_RUNNER_HOOK_JOB_STARTED", "ACTIONS_RUNNER_HOOK_JOB_COMPLETED", "ACTIONS_ALLOW_UNSECURE_COMMANDS",
        "ACTIONS_ALLOW_UNSECURE_STOPCOMMAND_TOKENS", "ACTIONS_RUNNER_CONTAINER_HOOKS", "ACTIONS_RUNNER_REQUIRE_JOB_CONTAINER",
        "ACTIONS_RUNNER_FORCE_ACTIONS_NODE_VERSION", "ACTIONS_STEP_DEBUG",
    ])
    func namesTheRunnerReadsAreRefused(name: String) throws {
        #expect(try envIssues(name) == [.init(severity: .error, message: "toolCaches.tools.env: \(name) is read by the runner from its own environment and changes how every job runs. \(Self.reach), so it cannot be set here; a setting meant for the whole fleet belongs in the image or in preRun.")])
    }

    @Test(arguments: ["NODE_OPTIONS", "GITHUB_TOKEN", "GITHUB_WORKSPACE", "RUNNER_TEMP"])
    func namesTheRunnerSetsAreRefused(name: String) throws {
        #expect(try envIssues(name) == [.init(severity: .error, message: "toolCaches.tools.env: \(name) is a name the runner sets itself or keeps out of GITHUB_ENV. \(Self.reach), so it cannot be set here; a setting meant for the whole fleet belongs in the image or in preRun.")])
    }

    @Test(arguments: [
        "BASH_ENV", "ENV", "ZDOTDIR", "SHELLOPTS", "BASHOPTS", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "LD_PRELOAD", "LD_LIBRARY_PATH",
        "DOTNET_STARTUP_HOOKS", "DOTNET_ADDITIONAL_DEPS", "CORECLR_ENABLE_PROFILING", "CORECLR_PROFILER", "CORECLR_PROFILER_PATH",
        "JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "PYTHONPATH", "PYTHONHOME", "RUBYOPT", "RUBYLIB", "PERL5OPT", "PERL5LIB",
        "XDG_CONFIG_HOME", "GIT_CONFIG_COUNT", "GIT_CONFIG_GLOBAL", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "GIT_SSH", "GIT_SSH_COMMAND",
        "GIT_ASKPASS", "GIT_SSL_NO_VERIFY", "NUGET_PLUGIN_PATHS", "NUGET_NETCORE_PLUGIN_PATHS", "NUGET_CREDENTIALPROVIDERS_PATH",
    ])
    func namesThatChangeWhatProgramsLoadOrHowShellsStartAreRefused(name: String) throws {
        #expect(try envIssues(name) == [.init(severity: .error, message: "toolCaches.tools.env: \(name) changes what programs load or how shells start. \(Self.reach), so it cannot be set here; a setting meant for the whole fleet belongs in the image or in preRun.")])
    }

    @Test(arguments: ["HTTPS_PROXY", "NO_PROXY", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "NPM_CONFIG_REGISTRY"])
    func namesThatChangeWhereToolsFetchFromAreWarningsAndTheConfigStillLoads(name: String) throws {
        #expect(try envIssues(name) == [.init(severity: .warning, message: "toolCaches.tools.env: \(name) changes where tools fetch from or which certificates they trust. \(Self.reach); if this is meant for the whole fleet, as proxy and CA settings often are, it belongs in the image or in preRun.")])
    }

    @Test func everyListedMessageSaysWhatACachesEnvReachesAndWhereAFleetSettingBelongs() throws {
        let names = ToolCacheEnvNames.table.filter { ![.path, .home, .sandSets].contains($0.group) }.map { $0.prefix ? $0.name + "X" : $0.name }
        for name in names {
            let text = try #require(try message(name), "\(name)")
            #expect(text.contains(Self.reach), "\(name)")
            #expect(text.contains("the image or in preRun"), "\(name)")
        }
    }

    @Test func lowerCaseNamesAreRefusedByTheNameRuleWithTheMatchingEntrysSentence() throws {
        #expect(try envIssues("http_proxy") == [.init(severity: .error, message: "toolCaches.tools.env: http_proxy is not a valid name; use A-Z, 0-9 and _, starting with a letter or _. Lower-case names cannot be set in a cache's env. It changes where tools fetch from or which certificates they trust. \(Self.reach); a setting meant for the whole fleet belongs in the image or in preRun.")])
        #expect(try envIssues("npm_config_registry") == [.init(severity: .error, message: "toolCaches.tools.env: npm_config_registry is not a valid name; use A-Z, 0-9 and _, starting with a letter or _. Lower-case names cannot be set in a cache's env. It changes where tools fetch from or which certificates they trust. \(Self.reach); a setting meant for the whole fleet belongs in the image or in preRun.")])
        #expect(try envIssues("pythonLocation") == [.init(severity: .error, message: "toolCaches.tools.env: pythonLocation is not a valid name; use A-Z, 0-9 and _, starting with a letter or _. Lower-case names cannot be set in a cache's env.")])
        #expect(try envIssues("9LIVES").map(\.severity) == [.error])
    }

    @Test(arguments: [
        "DOTNET_ROOT", "DOTNET_INSTALL_DIR", "DOTNET_CHECK_LATEST", "JAVA_HOME", "JAVA_HOME_21_ARM64", "JAVA_HOME_21_AARCH64",
        "GRAALVM_HOME", "GOROOT", "ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_NDK_HOME",
    ])
    func toolLocationNamesAreAllowed(name: String) throws {
        #expect(try envIssues(name, value: "${volume}/tool") == [])
    }

    @Test func theListsMatchIgnoringCaseAndExactEntriesComeBeforePrefixes() {
        #expect(ToolCacheEnvNames.group(of: "http_proxy") == .fetchOrTrust)
        #expect(ToolCacheEnvNames.group(of: "Bash_Env") == .loadOrShell)
        #expect(ToolCacheEnvNames.group(of: "dyld_insert_libraries") == .loadOrShell)
        #expect(ToolCacheEnvNames.group(of: "actions_step_debug") == .runnerReads)
        #expect(ToolCacheEnvNames.group(of: "runner_tool_cache") == .sandSets)
        #expect(ToolCacheEnvNames.group(of: "RUNNER_TOOL_CACHE") == .sandSets)
        #expect(ToolCacheEnvNames.group(of: "ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE") == .sandSets)
        #expect(ToolCacheEnvNames.group(of: "path") == .path)
        #expect(ToolCacheEnvNames.group(of: "DOTNET_ROOT") == nil)
        #expect(ToolCacheEnvNames.group(of: "XDG_DATA_HOME") == nil)
    }

    @Test func theRulesApplyToGithubAndToAHandMadeImage() throws {
        #expect(try message("BASH_ENV", cache: "github")?.hasPrefix("toolCaches.github.env: BASH_ENV changes what programs load") == true)
        let image = try TemporaryFolders.make("images").appendingPathComponent("tools.img")
        try Data("img".utf8).writeUnsynced(to: image)
        let found = try envIssues("NODE_OPTIONS", entry: "{ image: \(image.path), env: { NODE_OPTIONS: --x } }")
        #expect(found.map(\.message) == ["toolCaches.tools.env: NODE_OPTIONS is a name the runner sets itself or keeps out of GITHUB_ENV. \(Self.reach), so it cannot be set here; a setting meant for the whole fleet belongs in the image or in preRun."])
    }

    @Test func valuesAreLiteralOrStayInsideTheVolume() throws {
        let chars = "toolCaches.tools.env: JAVA_HOME may only use A-Z a-z 0-9 _ . / : , = + @ - after an optional leading ${volume}, with no other $, and at most 1024 characters"
        #expect(try envIssues("JAVA_HOME", value: "${volume}/jdk/Contents/Home") == [])
        #expect(try envIssues("JAVA_HOME", value: "${volume}") == [])
        #expect(try envIssues("JAVA_HOME", value: "/Library/Java/jdk-21.jdk/Contents/Home") == [])
        #expect(try envIssues("JAVA_HOME", value: "${volume}/../escape").map(\.message) == ["toolCaches.tools.env: JAVA_HOME uses a . or .. folder after ${volume}; a value under ${volume} must stay inside the volume"])
        #expect(try envIssues("JAVA_HOME", value: "${volume}/./jdk").map(\.message) == ["toolCaches.tools.env: JAVA_HOME uses a . or .. folder after ${volume}; a value under ${volume} must stay inside the volume"])
        #expect(try envIssues("JAVA_HOME", value: "${volume}jdk").map(\.message) == ["toolCaches.tools.env: JAVA_HOME must be ${volume} alone or start with ${volume}/"])
        for value in ["$HOME/jdk", "a b", "it's", "/jdk/${volume}", String(repeating: "a", count: 1025)] {
            #expect(try envIssues("JAVA_HOME", value: value).map(\.message) == [chars], "\(value)")
        }
    }

    // At host preparation, before any slot is used, a build whose env holds the token is refused.
    @Test func aValueHoldingTheTokenIsRefusedAtHostPreparation() async throws {
        #expect(ToolCacheEnvNames.tokenIssues(cache: "tools", env: ["A": "x", "B": "pre-ghp_secret-post"], token: "ghp_secret\n") == [
            "toolCaches.tools.env: B holds the token from host.caches.dotComTokenPath; a cache's env reaches every job, so it cannot hold a token"
        ])
        #expect(ToolCacheEnvNames.tokenIssues(cache: "tools", env: ["A": "x"], token: "") == [])

        let token = try writeTempFile(contents: "ghp_secret")
        let rig = try CycleRig()
        let definition = Config.ToolCacheDefinition(env: ["MIRROR": "https://x:ghp_secret@example.com"])
        let spec = try #require(ToolCacheBuildSpec(Config.ToolCache(name: "github", definition: definition, image: rig.image, dotComTokenPath: token.path)))
        let cycle = ToolCacheBuildCycle(target: ToolCacheBuildTarget(spec: spec), environment: rig.environment())
        await #expect(throws: ToolCacheBuildFailure(step: "resolve", reason: "toolCaches.github.env: MIRROR holds the token from host.caches.dotComTokenPath; a cache's env reaches every job, so it cannot hold a token")) {
            _ = try await cycle.prepare(previous: nil)
        }
    }
}
