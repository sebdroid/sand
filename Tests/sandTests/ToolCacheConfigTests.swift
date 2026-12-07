import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ToolCacheConfigTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private let key: String
    private let tools: String

    init() throws {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        key = url.path
        tools = try TemporaryFolders.make("tool-cache").path
    }

    // Two macOS types and a Linux one under one server, with host.caches.tools in a folder of the test's own.
    private func yaml(caches: String = "", defaults: String = "", mac: String = "", legacy: String = "", linux: String = "") -> String {
        """
        host: { caches: { tools: \(tools) } }
        \(caches.isEmpty ? "" : "toolCaches:\n" + caches)
        defaults:
          vm: { source: { type: local, name: golden }, guest: macos\(defaults) }
        runnerTypes:
          - { name: mac, vm: { \(mac) } }
          - { name: legacy, vm: { \(legacy) } }
          - { name: ubuntu, maxRunners: 2, vm: { source: { type: local, name: noble }, guest: linux\(linux) } }
        github:
          - { appId: 42, privateKeyPath: \(key), organizations: [ios] }
        """
    }

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml, suffix: ".yml").path)
    }

    private func issues(_ yaml: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try load(yaml))
    }

    private func messages(_ yaml: String, _ severity: ConfigValidationIssue.Severity = .error) throws -> [String] {
        try issues(yaml).filter { $0.severity == severity }.map(\.message)
    }

    private func names(_ config: Config) -> [[String]] {
        config.resolvedRunnerTypes.map { $0.vm?.resolvedToolCaches.map(\.name) ?? [] }
    }

    @Test func noToolCachesGivesTheBuiltInGithubToEveryType() throws {
        let config = try load(yaml())

        #expect(try issues(yaml()) == [])
        #expect(names(config) == [["github"], ["github"], ["github"]])
        let github = try #require(config.resolvedRunnerTypes[0].vm?.resolvedToolCaches.first)
        #expect(github.image == "\(tools)/github/macos-arm64.img")
        let spec = try #require(ToolCacheBuildSpec(github))
        #expect(spec.defaults == .github)
        #expect(spec.refresh == ToolCacheBuildSpec.Refresh("7d"))
        #expect(Config.ToolCacheCatalog.defaultBuildTimeout == "90m")
        #expect(RouteTable.toolCacheLines(config, guest: { $0.guestOverride }).last == "  github  built by sand, buildTimeout 90m")
    }

    @Test func aBareOrEmptyGithubIsTheBuiltInAndFalseTurnsItOff() throws {
        for written in ["  github:\n", "  github: {}\n"] {
            #expect(try issues(yaml(caches: written)) == [])
            #expect(names(try load(yaml(caches: written))) == [["github"], ["github"], ["github"]])
        }
        #expect(try messages(yaml(caches: "  github: true\n")) == ["toolCaches.github: true is not needed; leave github out or write github: {}"])
        let off = try load(yaml(caches: "  github: false\n"))
        #expect(try issues(yaml(caches: "  github: false\n")) == [])
        #expect(names(off) == [[], [], []])
        #expect(off.toolCacheCatalog.names(nil) == [])
    }

    @Test func aWrittenGithubChangesTheBuiltInKeyByKey() throws {
        let config = try load(yaml(caches: "  github: { tools: { remove: { go: [\"*\"] } } }\n"))
        let spec = try #require(ToolCacheBuildSpec(config.resolvedRunnerTypes[0].vm?.resolvedToolCaches.first))

        #expect(spec.defaults == .github)
        #expect(spec.remove == [.go: ["*"]])
        #expect(spec.add.isEmpty)
        #expect(spec.refresh == ToolCacheBuildSpec.Refresh("7d"))
        #expect(spec.image == "\(tools)/github/macos-arm64.img")
    }

    @Test func fromNoneUnderGithubIsAnError() throws {
        #expect(try messages(yaml(caches: "  github: { from: none }\n")) == [
            "toolCaches.github: from: none would empty the built-in; write github: false to turn it off"
        ])
    }

    @Test func aCacheOfYourOwnThatHoldsNothingIsAnErrorAndFalseIsOnlyForGithub() throws {
        for written in ["  dotnet: {}\n", "  dotnet:\n", "  dotnet: { env: { DOTNET_ROOT: \"${volume}/dotnet\" }, commands: { dotnet: \"${volume}/dotnet/dotnet\" } }\n"] {
            #expect(try messages(yaml(caches: written, mac: "toolCaches: [dotnet]")) == ["toolCaches.dotnet holds nothing"])
        }
        #expect(try messages(yaml(caches: "  dotnet: false\n")) == ["toolCaches.dotnet: false is only for github; delete the entry to remove dotnet"])
    }

    @Test func aCacheOfYourOwnStartsEmptyAndRemoveFromAnEmptyListIsAnError() throws {
        let added = yaml(caches: "  legacy: { tools: { add: { python: [\"3.9.*\"] } } }\n", legacy: "toolCaches: [legacy]")
        #expect(try issues(added) == [])
        let spec = try #require(ToolCacheBuildSpec(try load(added).resolvedRunnerTypes[1].vm?.resolvedToolCaches.first))
        #expect(spec.defaults == ToolCacheBuildSpec.Defaults.none)
        #expect(spec.add == [.python: ["3.9.*"]])

        let removing = yaml(caches: "  legacy: { tools: { add: { node: [\"20.*\"] }, remove: { go: [\"*\"] } }, actions: { remove: [github/codeql-action] } }\n", legacy: "toolCaches: [legacy]")
        #expect(try messages(removing) == [
            "toolCaches.legacy.tools.remove removes from an empty list: legacy starts empty, so list only what it holds in tools.add",
            "toolCaches.legacy.actions.remove removes from an empty list: legacy starts empty, so list only what it holds in actions.add",
        ])
        #expect(try messages(yaml(caches: "  legacy: { from: github, tools: { remove: { go: [\"*\"] } } }\n", legacy: "toolCaches: [legacy]")) == [])
    }

    @Test(arguments: ["5m", "7h", "never", "soon"])
    func aBuildTimeoutOutsideTenMinutesToSixHoursIsAnError(timeout: String) throws {
        #expect(try messages(yaml(caches: "  github: { buildTimeout: \(timeout) }\n")) == [
            "toolCaches.github.buildTimeout must be from 10m to 6h; a build always has a limit, because it holds a place a job may need"
        ])
        #expect(try messages(yaml(caches: "  github: { buildTimeout: 10m }\n")) == [])
        #expect(try messages(yaml(caches: "  github: { buildTimeout: 6h }\n")) == [])
    }

    @Test func anImageBesideBuilderKeysIsAnErrorButEnvAndCommandsAreAllowed() throws {
        let image = try TemporaryFolders.make("images").appendingPathComponent("tools.img")
        try Data("img".utf8).writeUnsynced(to: image)
        #expect(try messages(yaml(caches: "  handmade: { image: \(image.path), buildTimeout: 2h, script: echo }\n", mac: "toolCaches: [handmade]")) == [
            "toolCaches.handmade.image is a hand-made image that sand never builds, so toolCaches.handmade.script and toolCaches.handmade.buildTimeout would never be read; remove them, or remove image"
        ])
        let allowed = yaml(caches: "  handmade: { image: \(image.path), env: { JAVA_HOME: /Volumes/HandmadeTools/jdk }, commands: { java17: \"${volume}/jdk/bin/java\" } }\n", mac: "toolCaches: [handmade]")
        #expect(try issues(allowed) == [])
        let cache = try #require(try load(allowed).resolvedRunnerTypes[0].vm?.resolvedToolCaches.first)
        #expect(!cache.builds)
        #expect(cache.image == image.path)
    }

    @Test func twoCachesOnOneImageAreAnError() throws {
        let image = try TemporaryFolders.make("images").appendingPathComponent("tools.img")
        try Data("img".utf8).writeUnsynced(to: image)
        let caches = "  a: { image: \(image.path) }\n  b: { image: \(image.deletingLastPathComponent().path)/./TOOLS.img }\n"

        #expect(try messages(yaml(caches: caches, mac: "toolCaches: [b, a]")) == [
            "toolCaches.a and toolCaches.b use the same image \(image.deletingLastPathComponent().path)/./TOOLS.img; each cache needs an image of its own, because a guest finds a cache's volume by the cache's name"
        ])
        #expect(try messages(yaml(caches: "  github: { image: \(tools)/legacy/macos-arm64.img }\n  legacy: { tools: { add: { node: [\"20.*\"] } } }\n", mac: "toolCaches: [legacy]")) == [
            "toolCaches.github and toolCaches.legacy use the same image \(tools)/legacy/macos-arm64.img; each cache needs an image of its own, because a guest finds a cache's volume by the cache's name"
        ])
    }

    @Test func theEarlierFormsGiveTheirErrors() throws {
        let list = "runnerTypes: []\ntoolCaches:\n  - name: standard\n"
        #expect(ConfigKeys.issues(yaml: list).map(\.message) == ["toolCaches is now a map keyed by the cache's name: write <name>: { ... }"])
        #expect(try load(list).toolCaches.entries.isEmpty)
        #expect(try messages(yaml(caches: "  github: { actions: { dotComTokenPath: ~/token } }\n")) == [
            "toolCaches.github.actions.dotComTokenPath is now host.caches.dotComTokenPath"
        ])
        #expect(try messages(yaml(mac: "toolCache: { enabled: true }")) == [
            "runnerType mac: vm.toolCache is now a toolCaches entry keyed by its name; list the name in vm.toolCaches, or rely on the built-in github cache"
        ])
    }

    @Test func listingGithubWhileItIsOffIsAnError() throws {
        #expect(try messages(yaml(caches: "  github: false\n", mac: "toolCaches: [github]")) == ["runner type mac lists github, which toolCaches.github turns off"])
    }

    @Test func aListReplacesTheDefaultAsAWhole() throws {
        let caches = "  dotnet: { steps: [{ uses: actions/setup-dotnet@v4, with: { dotnet-version: 8.0.x } }] }\n"
        let config = try load(yaml(caches: caches, defaults: ", toolCaches: [github, dotnet]", mac: "toolCaches: [dotnet]", legacy: "toolCaches: []"))
        #expect(names(config) == [["dotnet"], [], ["github", "dotnet"]])
        #expect(config.resolvedRunnerTypes[0].vm?.resolvedToolCaches.map(\.name) == ["dotnet"])
        #expect(config.resolvedRunnerTypes[1].vm?.resolvedToolCaches.isEmpty == true)
    }

    // The implicit github is a VM's like a written one; only whether it is written decides the safeguards it gets.
    @Test func theImplicitGithubIsResolvedAndTold() throws {
        let config = try load(yaml())
        #expect(config.resolvedRunnerTypes[0].vm?.resolvedToolCaches.map(\.name) == ["github"])
        #expect(config.resolvedRunnerTypes[0].vm?.toolCaches == nil)
        #expect(try load(yaml(mac: "toolCaches: [github]")).resolvedRunnerTypes[0].vm?.toolCaches == ["github"])
    }

    @Test func unknownRepeatedAndTooManyNamesAreErrors() throws {
        let caches = (1...5).map { "  c\($0): { tools: { add: { node: [\"20.*\"] } } }\n" }.joined()
        #expect(try messages(yaml(caches: caches, mac: "toolCaches: [c1, c1]", legacy: "toolCaches: [c1, c2, c3, c4, c5, nope]")) == [
            "runner type mac: vm.toolCaches lists c1 more than once",
            "runner type legacy: vm.toolCaches lists 6 caches; at most 4 are allowed",
            "runner type legacy: vm.toolCaches names nope, which toolCaches does not define; known: github, c1, c2, c3, c4, c5.",
        ])
    }

    @Test func cacheNamesFollowTheNameRule() throws {
        let body = "{ tools: { add: { node: [\"20.*\"] } } }"
        #expect(try messages(yaml(caches: "  9lives: \(body)\n  my_cache: \(body)\n  \(String(repeating: "a", count: 33)): \(body)\n")) == [
            "toolCaches.9lives: a cache name starts with a letter, holds only letters, digits and -, and has at most 32 characters",
            "toolCaches.\(String(repeating: "a", count: 33)): a cache name starts with a letter, holds only letters, digits and -, and has at most 32 characters",
            "toolCaches.my_cache: a cache name starts with a letter, holds only letters, digits and -, and has at most 32 characters",
        ])
        #expect(try messages(yaml(caches: "  Legacy: \(body)\n  legacy: \(body)\n  GitHub: \(body)\n")) == [
            "toolCaches.GitHub: github is the built-in cache's name; write it in lower case",
            "toolCaches.Legacy and toolCaches.legacy differ only in case; cache names must be unique ignoring case, because each names a volume and macOS volume names ignore case",
        ])
    }

    @Test func stepsRefuseExpressionsLocalAndContainerActions() throws {
        let caches = """
              dotnet:
                steps:
                  - { uses: actions/setup-dotnet@v4, with: { dotnet-version: "${{ matrix.dotnet }}" } }
                  - { uses: ./local-action }
                  - { uses: "docker://alpine:3" }
                  - { uses: actions/setup-dotnet }

            """
        #expect(try messages(yaml(caches: caches, mac: "toolCaches: [dotnet]")) == [
            "toolCaches.dotnet step 1: actions/setup-dotnet@v4 input dotnet-version holds an expression, and sand evaluates no expressions in a cache build; write the value itself",
            "toolCaches.dotnet step 2: ./local-action is a local action; a cache build has no checkout of a repository, so name it as owner/repo@ref",
            "toolCaches.dotnet step 3: docker://alpine:3 is a container action; sand runs no containers in a cache build",
            "toolCaches.dotnet step 4: 'actions/setup-dotnet' is not owner/repo@ref or owner/repo/path@ref",
        ])
    }

    // A Linux type takes github by default, and boots without it until a boot of its image records Ubuntu and sudo.
    @Test func aLinuxOnlyHostShowsWhatItsTypeTakesAndWhyItBootsWithoutThem() throws {
        let yaml = """
            host: { caches: { tools: \(tools) } }
            runnerTypes:
              - { name: ubuntu, maxRunners: 2, vm: { source: { type: local, name: noble }, guest: linux } }
            github:
              - { appId: 42, privateKeyPath: \(key), organizations: [ios] }
            """
        let config = try load(yaml)
        #expect(try issues(yaml) == [])
        #expect(RouteTable.toolCacheLines(config, guest: { $0.guestOverride }) == [
            "Tool caches: \(tools)",
            "  ubuntu  github; boots without them",
            "Each tool cache:",
            "  github  built by sand, buildTimeout 90m",
        ])
        #expect(RouteTable.toolCacheNotes(config, guest: { $0.guestOverride }, facts: { _ in nil }) == [
            "runner type ubuntu: sand does not know yet which Linux image noble is; it boots without tool caches until a boot of it finds out",
        ])
        #expect(try messages(self.yaml(caches: "  android: { script: echo }\n", linux: ", toolCaches: [android]"), .warning) == [])
        let none = try load(yaml.replacingOccurrences(of: "guest: linux }", with: "guest: linux, toolCaches: [] }"))
        #expect(RouteTable.toolCacheLines(none, guest: { $0.guestOverride }) == [])
        #expect(RouteTable.toolCacheNotes(none, guest: { $0.guestOverride }, facts: { _ in nil }) == [])
    }

    enum LinuxFacts: String, CaseIterable, Sendable {
        case ubuntu, debian, noSudo
    }

    @Test(arguments: LinuxFacts.allCases)
    func aLinuxTypesRowNamesItsUbuntuOrANoteSaysWhyItHasNone(facts: LinuxFacts) throws {
        let config = try load(yaml(mac: "toolCaches: [github]"))
        let recorded: ImageFacts = switch facts {
        case .ubuntu: ImageFacts(os: "ubuntu 24.04", sudo: true)
        case .debian: ImageFacts(os: "debian 12", sudo: true)
        case .noSudo: ImageFacts(os: "ubuntu 24.04", sudo: false)
        }
        let lookup = { (source: Config.VMSource) in source.resolvedSource == "noble" ? recorded : nil }
        let row = RouteTable.toolCacheLines(config, guest: { $0.guestOverride }, facts: lookup).first { $0.hasPrefix("  ubuntu") }
        let notes = RouteTable.toolCacheNotes(config, guest: { $0.guestOverride }, facts: lookup)
        switch facts {
        case .ubuntu:
            #expect(row == "  ubuntu  github; Ubuntu 24.04 image")
            #expect(notes.isEmpty)
        case .debian:
            #expect(row == "  ubuntu  github; boots without them")
            #expect(notes == ["runner type ubuntu: Linux tool caches need an Ubuntu guest, and image noble is debian 12; it boots without them"])
        case .noSudo:
            #expect(row == "  ubuntu  github; boots without them")
            #expect(notes == ["runner type ubuntu: image noble has no passwordless sudo, which a Linux guest needs to mount tool caches; it boots without them"])
        }
    }

    // validate reads the facts boots recorded from sand's state folder, as sand run and sand doctor do.
    @Test func validatesToolCacheBlockReadsTheFactsFiles() throws {
        let tart = try TemporaryFolders.make("tart")
        let folder = tart.appendingPathComponent("vms/noble")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"os\":\"linux\"}".utf8).writeUnsynced(to: folder.appendingPathComponent("config.json"))
        let detector = GuestOSDetector(tartHome: tart)
        let state = try TemporaryFolders.make("state")
        let source = Config.VMSource(type: .local, image: nil, name: "noble")
        _ = ImageFactsStore.standard(stateDirectory: state).update(try #require(ImageFactsStore.key(for: source, detector: detector))) { $0.os = "debian 12"; $0.sudo = true }
        let path = try writeTempFile(contents: yaml(mac: "toolCaches: [github]"), suffix: ".yml").path

        #expect(try Validate.parse(["--config", path]).toolCacheBlock(try load(yaml(mac: "toolCaches: [github]")), detector: detector, stateDirectory: state) == [
            "Tool caches: \(tools)",
            "  mac     github",
            "  legacy  github",
            "  ubuntu  github; boots without them",
            "Each tool cache:",
            "  github  built by sand, buildTimeout 90m",
            "- [info] runner type ubuntu: Linux tool caches need an Ubuntu guest, and image noble is debian 12; it boots without them",
        ])
    }

    @Test func aScriptTakenByMacOSAndLinuxTypesIsAWarning() throws {
        #expect(try messages(yaml(caches: "  android: { script: echo }\n", mac: "toolCaches: [android]", linux: ", toolCaches: [android]"), .warning) == [
            "toolCaches.android.script runs in a macOS builder and in an Ubuntu builder, since both macOS and Linux runner types take the cache; make it work on both, reading SAND_TOOL_CACHE_PLATFORM, or give each a cache of its own."
        ])
        #expect(try messages(yaml(caches: "  android: { tools: { add: { node: [\"24.*\"] } } }\n", mac: "toolCaches: [android]", linux: ", toolCaches: [android]"), .warning) == [])
    }

    @Test func aHandMadeImageTakenByALinuxTypeIsAWarning() throws {
        let image = try TemporaryFolders.make("hand").appendingPathComponent("tools.img")
        try Data().writeUnsynced(to: image)
        let written = yaml(caches: "  tools: { image: \(image.path) }\n", mac: "toolCaches: [tools]", linux: ", toolCaches: [tools]")
        #expect(try messages(written, .warning) == [
            "toolCaches.tools.image is a macOS disk, so runner type ubuntu boots without it; a Linux type takes only a cache sand builds."
        ])
        // Its row says so too, whatever Ubuntu the image runs.
        let ubuntu = { (_: Config.VMSource) in ImageFacts(os: "ubuntu 24.04", sudo: true) }
        let row = RouteTable.toolCacheLines(try load(written), guest: { $0.guestOverride }, facts: ubuntu).first { $0.hasPrefix("  ubuntu") }
        #expect(row == "  ubuntu  tools; leaves out github; boots without them")
    }

    // A rolling distribution has no VERSION_ID, which the line leaves out.
    @Test func aLinuxImageWithoutAVersionIsNamedByItsIDAlone() throws {
        let config = try load(yaml(mac: "toolCaches: [github]"))
        let notes = RouteTable.toolCacheNotes(config, guest: { $0.guestOverride }, facts: { _ in ImageFacts(os: "arch", sudo: true) })
        #expect(notes == ["runner type ubuntu: Linux tool caches need an Ubuntu guest, and image noble is arch; it boots without them"])
    }

    @Test func aWrittenCacheNoTypeTakesIsAWarningButTheUnwrittenGithubIsNot() throws {
        #expect(try messages(yaml(caches: "  legacy: { tools: { add: { node: [\"20.*\"] } } }\n"), .warning) == [
            "toolCaches.legacy is used by no runner type; sand never builds it."
        ])
        #expect(try messages(yaml(defaults: ", toolCaches: []"), .warning) == [])
    }

    @Test func twoCachesThatBothHoldGitHubsListAreAWarning() throws {
        #expect(try messages(yaml(caches: "  mirror: { from: github }\n", mac: "toolCaches: [github, mirror]"), .warning) == [
            "runner type mac takes toolCaches github and mirror, which all hold GitHub's list; only the first one's copies are linked."
        ])
    }

    @Test func hostCachesDefaultAndExpand() throws {
        let plain = try load("runnerTypes: []\n")
        #expect(plain.toolCacheCatalog.root == Config.expandPath("~/.cache/sand/tool-cache"))
        #expect(plain.toolCacheCatalog.dotComTokenPath == nil)
        let set = try load("host: { caches: { tools: ~/caches/tools, dotComTokenPath: ~/.config/sand/dotcom } }\nrunnerTypes: []\n")
        #expect(set.host?.caches?.tools == Config.expandPath("~/caches/tools"))
        #expect(set.toolCacheCatalog.dotComTokenPath == Config.expandPath("~/.config/sand/dotcom"))
        #expect(set.toolCacheCatalog.resolve("github")?.dotComTokenPath == Config.expandPath("~/.config/sand/dotcom"))
    }

    @Test func hostCachesToolsAndTheTokenPathAreChecked() throws {
        let file = try writeTempFile(contents: "x").path
        func errors(_ caches: String) throws -> [String] {
            try messages(yaml().replacingOccurrences(of: "host: { caches: { tools: \(tools) } }", with: "host: { caches: { \(caches) } }"))
        }
        #expect(try errors("tools: \"\"") == ["host.caches.tools must not be empty."])
        #expect(try errors("tools: /tmp/a:b") == ["host.caches.tools must not contain ':', which Tart reads as the start of disk options: /tmp/a:b."])
        #expect(try errors("tools: \(file)") == ["host.caches.tools must be a directory: \(file)."])
        #expect(try errors("dotComTokenPath: \" \"") == ["host.caches.dotComTokenPath must not be empty when set."])
    }

    // With a cache disk attached, sand grows the guest's own disk in place of Tart's agent.
    @Test func aDiskSizeBesideACacheIsNoWarning() throws {
        #expect(try messages(yaml(mac: "diskSizeGb: 120, toolCaches: [github]", legacy: "diskSizeGb: 120"), .warning).isEmpty)
    }

    @Test func validatePrintsWhatEachTypeTakesAndEachCachesLimitEnvAndCommands() throws {
        let caches = """
              dotnet:
                steps: [{ uses: actions/setup-dotnet@v4, with: { dotnet-version: 8.0.x } }]
                env: { DOTNET_ROOT: "${volume}/dotnet", DOTNET_CHECK_LATEST: "false" }
                commands: { dotnet: "${volume}/dotnet/dotnet" }
                buildTimeout: 2h

            """
        let config = try load(yaml(caches: caches, mac: "toolCaches: [github, dotnet]", legacy: "toolCaches: [dotnet]"))
        #expect(RouteTable.toolCacheLines(config, guest: { $0.guestOverride }) == [
            "Tool caches: \(tools)",
            "  mac     github, dotnet",
            "  legacy  dotnet; leaves out github",
            "  ubuntu  github; boots without them",
            "Each tool cache:",
            "  github  built by sand, buildTimeout 90m",
            "  dotnet  built by sand, buildTimeout 2h; env DOTNET_CHECK_LATEST, DOTNET_ROOT; commands dotnet",
        ])
    }

    @Test func commandsFollowTheirRules() throws {
        let commands = """
            { dotnet: "${volume}/dotnet/dotnet", Git: "${volume}/git", bash: "${volume}/bash", git-lfs: "${volume}/bin/git-lfs",
              -x: "${volume}/x", lit: /usr/local/bin/tool, dots: "${volume}/../escape", slash: "${volume}/bin/", colon: "${volume}/a:b" }
            """
        let found = try issues(yaml(caches: "  dotnet: { script: echo, commands: \(commands) }\n", mac: "toolCaches: [dotnet]"))
        #expect(found.filter { $0.severity == .error }.map(\.message) == [
            "toolCaches.dotnet.commands: -x is not a valid command name; use A-Z a-z 0-9 . _ + -, starting with a letter or digit, at most 64 characters",
            "toolCaches.dotnet.commands: Git is run by the runner, its shells or checkout in every job, so a cache cannot provide it",
            "toolCaches.dotnet.commands: bash is run by the runner, its shells or checkout in every job, so a cache cannot provide it",
            "toolCaches.dotnet.commands.colon: ${volume}/a:b may only use A-Z a-z 0-9 _ . / , = + @ - after ${volume}, with no . or .. folder, no trailing /, and at most 1024 characters",
            "toolCaches.dotnet.commands.dots: ${volume}/../escape may only use A-Z a-z 0-9 _ . / , = + @ - after ${volume}, with no . or .. folder, no trailing /, and at most 1024 characters",
            "toolCaches.dotnet.commands.lit: /usr/local/bin/tool must start with ${volume}/; jobs get commands only from inside the cache's own volume",
            "toolCaches.dotnet.commands.slash: ${volume}/bin/ may only use A-Z a-z 0-9 _ . / , = + @ - after ${volume}, with no . or .. folder, no trailing /, and at most 1024 characters",
        ])
        #expect(found.filter { $0.severity == .warning }.map(\.message) == [
            "toolCaches.dotnet.commands: git-lfs is a git helper; git runs it during any job's checkout when the image has none of its own"
        ])
    }

    @Test func aCacheMayNameAtMost32Commands() throws {
        let commands = (1...33).map { "c\($0): \"${volume}/bin/c\($0)\"" }.joined(separator: ", ")
        #expect(try messages(yaml(caches: "  tools: { script: echo, commands: { \(commands) } }\n", mac: "toolCaches: [tools]")) == [
            "toolCaches.tools.commands has 33 entries; at most 32 are allowed"
        ])
    }

    @Test func twoCachesOfOneTypeNamingOneCommandIsAWarningAndTheFirstWins() throws {
        let caches = """
              a: { script: echo, commands: { node: "${volume}/node/bin/node" } }
              b: { script: echo, commands: { node: "${volume}/bin/node" } }

            """
        #expect(try messages(yaml(caches: caches, mac: "toolCaches: [a, b]", legacy: "toolCaches: [b]"), .warning) == [
            "runner type mac: the command node is in the commands of a and b; the first listed wins"
        ])
    }

    @Test func twoCachesOfOneTypeNamingOneCommandInAnotherCaseIsAWarning() throws {
        let caches = """
              a: { script: echo, commands: { node: "${volume}/node/bin/node" } }
              b: { script: echo, commands: { Node: "${volume}/bin/node" } }

            """
        #expect(try messages(yaml(caches: caches, mac: "toolCaches: [a, b]", legacy: "toolCaches: [b]"), .warning) == [
            "runner type mac: the command Node is in the commands of a and b; the first listed wins"
        ])
    }

    @Test func oneCacheNamingACommandTwiceInDifferentCasesIsAnError() throws {
        let caches = "  a: { script: echo, commands: { node: \"${volume}/node/bin/node\", Node: \"${volume}/bin/node\" } }\n"
        let yaml = yaml(caches: caches, mac: "toolCaches: [a]")
        #expect(try messages(yaml) == [
            "toolCaches.a.commands: Node and node differ only in case; the folder sand links commands into ignores case on macOS, so only one could be linked"
        ])
        #expect(try messages(yaml, .warning) == [])
    }

    // A cache only steps fill is built like any other, and on the oldest served macOS, since sand cannot know what its
    // steps need.
    @Test func aCacheOnlyStepsFillIsBuiltOnTheOldestMacOS() throws {
        let caches = """
              dotnet: { steps: [{ uses: actions/setup-dotnet@v4, with: { dotnet-version: 8.0.x } }] }
              both: { tools: { add: { node: ["20.*"] } }, steps: [{ uses: actions/setup-dotnet@v4 }] }

            """
        let yaml = yaml(caches: caches, mac: "toolCaches: [dotnet]", legacy: "toolCaches: [both]")
        let config = try load(yaml)

        #expect(try messages(yaml, .warning) == [])
        let dotnet = try #require(ToolCacheBuildSpec(config.resolvedRunnerTypes[0].vm?.resolvedToolCaches.first))
        #expect(dotnet.steps.map(\.action.text) == ["actions/setup-dotnet@v4"])
        #expect(dotnet.steps.first?.with == ["dotnet-version": "8.0.x"])
        #expect(!dotnet.buildsOnNewest)
        let both = try #require(ToolCacheBuildSpec(config.resolvedRunnerTypes[1].vm?.resolvedToolCaches.first))
        #expect(both.add == [.node: ["20.*"]])
        #expect(both.buildsOnNewest)
        let targets = ToolCacheBuilds.targets(vms: config.resolvedRunnerTypes.compactMap(\.vm).map { ($0, nil) }, guest: { $0.guestOverride }, token: { _ in nil })
        #expect(targets.map(\.spec.name).sorted() == ["both", "dotnet"])
    }

    @Test(arguments: ["off", "no", "on", "yes"])
    func otherBooleanSpellingsOfACacheAreRefused(text: String) throws {
        let path = try writeTempFile(contents: yaml(caches: "  github: \(text)\n"), suffix: ".yml").path
        let failure = #expect(throws: CommandFailure.self) { try Config.loadForCommand(path: path) }
        #expect(failure?.problems.map { $0.replacingOccurrences(of: "\(path): ", with: "") } == ["toolCaches.github: expected a map, false or nothing, found \(text)"])
    }

    @Test func aHandMadeImageNoTypeTakesSaysNoVMClonesIt() throws {
        #expect(try messages(yaml(caches: "  handmade: { image: \(tools)/hand.img }\n"), .warning) == [
            "toolCaches.handmade is taken by no runner type, so no VM clones its image."
        ])
    }

    @Test func theFullFixtureUsesTheMapAndLoadsClean() throws {
        let path = Self.fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!text.contains("toolCache:"))
        #expect(text.contains("toolCaches:"))
        let config = try Config.load(path: path)
        #expect(!config.toolCaches.entries.isEmpty)
        #expect(ConfigKeys.issues(yaml: text).isEmpty)
        let definitions = config.toolCaches.entries.values.compactMap(\.definition)
        #expect(definitions.contains { $0.image != nil && $0.env != nil })
        #expect(definitions.contains { $0.steps != nil })
        #expect(definitions.contains { $0.from == nil && $0.tools?.add != nil && $0.env != nil && $0.commands != nil })
        #expect(config.toolCaches.entries["github"]?.definition?.refresh == "7d")
        #expect(!ConfigValidator().validate(config).contains { $0.message.contains("toolCaches.legacy") })
    }

    @Test func aMistypedKeyInsideACacheIsNamedWithTheClosestOne() {
        #expect(ConfigKeys.issues(yaml: "toolCaches:\n  github: { buildTimout: 2h }\n").map(\.message) == [
            "unknown key 'toolCaches.github.buildTimout'; did you mean 'toolCaches.github.buildTimeout'?"
        ])
    }

    // MARK: Images per platform

    private static let filled = Config.ToolCacheDefinition(
        tools: .init(add: ["node": ["20.*"]], remove: ["go": ["1.24.*"]]),
        actions: .init(add: ["actions/checkout@v5"], remove: ["actions/cache"]),
        steps: [.init(uses: "actions/setup-dotnet@v6.1.0", with: ["dotnet-version": "8.0.x"])],
        script: "dotnet --list-sdks",
        env: ["DOTNET_INSTALL_DIR": "${volume}/dotnet"]
    )

    // A cache serves macOS and Ubuntu images from one list, so the refusal names no platform.
    @Test func aFreeThreadedPythonIsRefusedForEveryPlatform() throws {
        #expect(try messages(yaml(caches: "  legacy: { tools: { add: { python: [\"3.13t\"] } } }\n", legacy: "toolCaches: [legacy]")) == [
            "toolCaches.legacy.tools.add.python: the version pattern '3.13t' names a free-threaded build, which sand does not install; write it as GitHub's toolset files do, such as 3.12.*."
        ])
    }

    @Test func macOSFingerprintsAndImagesStayAsTheyWere() throws {
        let plain = try #require(ToolCacheBuildSpec(.built("/t/github/macos-arm64.img")))
        let filled = try #require(ToolCacheBuildSpec(.built("/t/apps/macos-arm64.img", name: "apps", definition: Self.filled)))
        #expect(plain.fingerprint == "48068bc24f6058ad49aa90e2fe9974a865dcc4c8a6797a7c10726d3f3f2085bb")
        #expect(filled.fingerprint == "4edbc2205d122a9195df6f54ff1f318d6255079c107d25c72f696c26533ddd78")
        #expect(plain.image == "/t/github/macos-arm64.img")
        #expect(plain.platform == .macOS)
        #expect(try load(yaml()).resolvedRunnerTypes[0].vm?.resolvedToolCaches.map(\.image) == ["\(tools)/github/macos-arm64.img"])
    }

    @Test func anUbuntuImageSitsBesideTheMacOSOneWithAFingerprintOfItsOwn() throws {
        let cache = Config.ToolCache.built("/t/apps/macos-arm64.img", name: "apps", definition: Self.filled)
        #expect(cache.image(for: .macOS) == "/t/apps/macos-arm64.img")
        #expect(cache.image(for: .ubuntu("24.04")) == "/t/apps/linux-arm64-ubuntu24.04.img")
        let mac = try #require(ToolCacheBuildSpec(cache))
        let noble = try #require(ToolCacheBuildSpec(cache, platform: .ubuntu("24.04")))
        let jammy = try #require(ToolCacheBuildSpec(cache, platform: .ubuntu("22.04")))
        #expect(noble.platform == .ubuntu("24.04"))
        #expect(noble.image == "/t/apps/linux-arm64-ubuntu24.04.img")
        #expect(ToolCacheFiles(image: noble.image).lockFile == "/t/apps/linux-arm64-ubuntu24.04.img.lock.json")
        #expect(Set([mac.fingerprint, noble.fingerprint, jammy.fingerprint]).count == 3)
        #expect(ToolCacheBuildSpec.builderVM(image: noble.image) != ToolCacheBuildSpec.builderVM(image: mac.image))
    }

    @Test func aHandMadeImageIsAMacOSDiskThatLinuxGuestsDoNotGet() {
        let cache = Config.ToolCache.handMade("/disks/tools.img")
        #expect(cache.image(for: .macOS) == "/disks/tools.img")
        #expect(cache.image(for: .ubuntu("24.04")) == nil)
        #expect(ToolCacheBuildSpec(cache, platform: .ubuntu("24.04")) == nil)
    }

    @Test func aWritableMountOverTheToolsFolderIsRefused() throws {
        let mount = ", mounts: [{ host: \(tools), name: cache, mode: rw }]"
        #expect(try messages(yaml(defaults: mount)).contains("runnerType mac: the tool cache image \(tools)/github/macos-arm64.img is inside the writable mount \(tools); a job could change the image that every later VM clones. Set mode: ro, or move the image out of the mount."))
    }
}
