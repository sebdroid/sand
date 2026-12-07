import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RunnerCacheConfigTests {
    private let key: String
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    init() throws {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        key = url.path
    }

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key), suffix: ".yml").path)
    }

    private func issues(_ yaml: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try load(yaml))
    }

    private func loadProblems(_ yaml: String) throws -> [String] {
        let path = try writeTempFile(contents: yaml, suffix: ".yml").path
        let failure = #expect(throws: CommandFailure.self) { try Config.loadForCommand(path: path) }
        return failure?.problems.map { $0.replacingOccurrences(of: "\(path): ", with: "") } ?? []
    }

    private func types(defaults: String = "", type: String = "", host: String = "", mounts: String = "") -> String {
        let vm = [type, mounts].filter { !$0.isEmpty }.joined(separator: ", ")
        return """
        \(host)
        defaults:
          vm: { source: { type: local, name: golden }, guest: macos\(defaults) }
        runnerTypes:
          - { name: macos-26, vm: { \(vm) } }
        github:
          - { appId: 42, privateKeyPath: KEY, organizations: [ios], offers: [macos-26] }
        """
    }

    @Test(arguments: [("linked", RunnerCacheMode.linked), ("copy", .copy), ("false", .off)])
    func eachValueDecodes(text: String, mode: RunnerCacheMode) throws {
        let config = try load(types(type: "runnerCache: \(text)"))
        #expect(config.resolvedRunnerTypes[0].vm?.runnerCache == mode)
        #expect(try issues(types(type: "runnerCache: \(text)")) == [])
    }

    // YAML 1.1 reads off, no, on and yes as booleans too; only the word false turns the runner cache off.
    @Test(arguments: ["true", "links", "share", "\"false\"", "off", "no", "on", "yes"])
    func otherValuesAreRefused(text: String) throws {
        #expect(try loadProblems(types(type: "runnerCache: \(text)")) == [
            "runnerTypes[0].vm.runnerCache: expected linked, copy or false, found \(text.replacingOccurrences(of: "\"", with: ""))"
        ])
    }

    @Test func theDefaultIsLinked() throws {
        #expect(try load(types()).resolvedRunnerTypes[0].vm?.runnerCache == .linked)
        let runners = try load("""
        runners:
          - { name: slot, vm: { source: { type: local, name: golden } }, provisioner: { type: script, config: { run: "true" } } }
        """)
        #expect(runners.runners[0].vm.runnerCache == .linked)
    }

    @Test func aRunnerTypeOverridesDefaultsAndARunnersEntryKeepsItsOwn() throws {
        let config = try load("""
        defaults:
          vm: { source: { type: local, name: golden }, guest: macos, runnerCache: copy }
        runnerTypes:
          - { name: plain, vm: { runnerCache: false } }
          - { name: copied, vm: {} }
        runners:
          - { name: slot, vm: { source: { type: local, name: golden }, runnerCache: false }, provisioner: { type: script, config: { run: "true" } } }
        """)
        #expect(config.resolvedRunnerTypes.map { $0.vm?.runnerCache } == [.off, .copy])
        #expect(config.runners[0].vm.runnerCache == .off)
    }

    @Test func theRunnerCacheFolderIsOnePerMac() throws {
        let unset = try load(types())
        #expect(unset.host?.caches == nil)
        #expect(unset.resolvedRunnerTypes[0].vm?.runnerCacheFolder == "\(home)/.cache/sand/actions-runner")

        let set = try load(types(host: "host: { caches: { runner: ~/runner-cache } }"))
        #expect(set.host?.caches?.runner == "\(home)/runner-cache")
        #expect(set.resolvedRunnerTypes[0].vm?.runnerCacheFolder == "\(home)/runner-cache")
        #expect(try issues(types(host: "host: { caches: { runner: ~/runner-cache } }")) == [])
    }

    @Test func aColonOrAFileIsRefused() throws {
        #expect(try issues(types(host: "host: { caches: { runner: /tmp/a:b } }")) == [
            .init(severity: .error, message: "host.caches.runner must not contain ':', because tart run --dir reads ':' as a separator: /tmp/a:b.")
        ])
        let file = try writeTempFile(contents: "x")
        #expect(try issues(types(host: "host: { caches: { runner: \(file.path) } }")) == [
            .init(severity: .error, message: "host.caches.runner must be a directory: \(file.path).")
        ])
        #expect(try issues(types(host: "host: { caches: { runner: \"\" } }")) == [
            .init(severity: .error, message: "host.caches.runner must not be empty.")
        ])
    }

    @Test func vmCacheHostIsTheFolderForOneReleaseWhenEveryVMAgrees() throws {
        let yaml = types(defaults: ", cache: { host: ~/old-cache }", type: "cache: { host: ~/old-cache }")
        #expect(try load(yaml).resolvedRunnerTypes[0].vm?.runnerCacheFolder == "\(home)/old-cache")
        #expect(try issues(yaml) == [.init(severity: .warning, message: "vm.cache.host is now host.caches.runner")])
    }

    @Test func vmCacheHostOnDifferentPathsIsAnError() throws {
        #expect(try issues("""
        defaults:
          vm: { source: { type: local, name: golden }, guest: macos, cache: { host: /tmp/a } }
        runnerTypes:
          - { name: inherits, vm: {} }
          - { name: own, vm: { cache: { host: /tmp/b } } }
        github:
          - { appId: 42, privateKeyPath: KEY, organizations: [ios] }
        """) == [
            .init(severity: .error, message: "vm.cache.host differs between VMs (/tmp/a, /tmp/b); the runner cache is now one folder per Mac, set in host.caches.runner")
        ])
        #expect(try issues(types(type: "cache: { host: /tmp/b }", host: "host: { caches: { runner: /tmp/a } }")) == [
            .init(severity: .error, message: "vm.cache.host /tmp/b differs from host.caches.runner /tmp/a; the runner cache is now one folder per Mac, set in host.caches.runner")
        ])
        #expect(try issues(types(type: "cache: { host: /tmp/a }", host: "host: { caches: { runner: /tmp/a } }")) == [
            .init(severity: .warning, message: "vm.cache.host is now host.caches.runner")
        ])
    }

    // Only a VM that installs a runner gave its cache folder upstream: a script runner's vm.cache was ignored, and a
    // defaults block counts through the types that inherit it.
    @Test func onlyVMsThatInstallARunnerNameTheFolder() throws {
        let yaml = """
        runners:
          - { name: lint, vm: { source: { type: local, name: golden }, cache: { host: /tmp/runner-cache } }, provisioner: { type: script, config: { run: "true" } } }
          - name: mac
            vm: { source: { type: local, name: golden }, cache: { host: /opt/a } }
            provisioner: { type: github, config: { appId: 42, organization: ios, privateKeyPath: KEY, runnerName: mac } }
        """
        let config = try load(yaml)
        #expect(config.runners.map(\.vm.runnerCacheFolder) == ["/opt/a", "/opt/a"])
        #expect(try issues(yaml) == [
            .init(severity: .warning, message: "vm.cache.host is now host.caches.runner"),
            .runnersSection,
            .init(severity: .warning, message: "runner lint: vm.cache is set but provisioner is not github; cache will be ignored."),
        ])

        let overridden = types(defaults: ", cache: { host: /tmp/a }", type: "cache: { host: /tmp/b }")
        #expect(try load(overridden).resolvedRunnerTypes[0].vm?.runnerCacheFolder == "/tmp/b")
        #expect(try issues(overridden) == [.init(severity: .warning, message: "vm.cache.host is now host.caches.runner")])
    }

    @Test func vmCacheNameIsIgnoredWithAWarning() throws {
        #expect(try issues(types(type: "cache: { name: runner-cache }")) == [
            .init(severity: .warning, message: "runnerType macos-26: vm.cache.name is ignored and goes in the next release")
        ])
    }

    @Test func theRetiredShareKeysAreErrors() throws {
        let yaml = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden }, cache: { host: /tmp/c, share: true, shareLayout: links } }
            provisioner: { type: script, config: { run: "true" } }
        """
        #expect(try issues(yaml).filter { $0.severity == .error } == [
            .init(severity: .error, message: "runner slot: vm.cache.share is now vm.runnerCache: linked (the default) or copy"),
            .init(severity: .error, message: "runner slot: vm.cache.shareLayout is gone: links is now vm.runnerCache: linked; mixed and copy were removed"),
        ])
    }

    @Test func aMountNamedLikeTheRunnerShareIsRefused() throws {
        let mounts = "mounts: [{ host: /tmp/tools, name: Sand-Actions-Runner, mode: ro }]"
        #expect(try issues(types(mounts: mounts)) == [
            .init(severity: .error, message: "runnerType macos-26: vm.mounts name Sand-Actions-Runner is the name of the runner cache's shared folder; give the mount another name.")
        ])
        #expect(try issues(types(type: "runnerCache: copy", mounts: mounts)) == [])
        #expect(try issues("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden }, guest: linux, \(mounts) } }
        script:
          - { name: buildkite, runnerType: agent, run: "true" }
        """) == [])
    }

    // On its own tag the runner share is a device of its own, so a writable folder beside it is no reason to refuse.
    @Test func aWritableMountBesideTheLinkedRunnerIsAllowed() throws {
        #expect(try issues(types(mounts: "mounts: [{ host: /tmp/data, name: data, mode: rw }]")) == [])
    }

    @Test func aWritableMountOverTheRunnerCacheIsRefusedWhileItIsLinked() throws {
        let cache = try TemporaryFolders.make("cache")
        let parent = cache.deletingLastPathComponent().path
        let inside = cache.appendingPathComponent("inside").path
        let host = "host: { caches: { runner: \(cache.path) } }"
        func mount(_ path: String) -> String {
            "mounts: [{ host: \(path), name: m, mode: rw }]"
        }

        #expect(try issues(types(host: host, mounts: mount(parent))) == [
            .init(severity: .error, message: "runnerType macos-26: vm.mounts \(parent) is writable and contains the runner cache \(cache.path), whose unpacked runner vm.runnerCache: linked hands to later VMs; a job could change the runner they run. Set mode: ro, or move host.caches.runner elsewhere.")
        ])
        #expect(try issues(types(host: host, mounts: mount(inside))) == [
            .init(severity: .error, message: "runnerType macos-26: vm.mounts \(inside) is writable and inside the runner cache \(cache.path), whose unpacked runner vm.runnerCache: linked hands to later VMs; a job could change the runner they run. Set mode: ro, or move the mount out of host.caches.runner.")
        ])
        #expect(try issues(types(type: "runnerCache: copy", host: host, mounts: mount(parent))) == [
            .init(severity: .warning, message: "runnerType macos-26: vm.mounts \(parent) is writable and contains the runner cache \(cache.path); a job could plant a runner tarball that later runs trust. Set mode: ro, or move host.caches.runner elsewhere.")
        ])
        #expect(try issues(types(type: "runnerCache: copy", host: host, mounts: mount(inside))) == [])
    }

    @Test func validatePrintsEachTypesRunnerCache() throws {
        let config = try load("""
        host: { caches: { runner: /tmp/runners } }
        defaults:
          vm: { source: { type: local, name: golden }, guest: macos }
        runnerTypes:
          - { name: macos-26, vm: {} }
          - { name: plain, vm: { runnerCache: false } }
          - { name: ubuntu, vm: { guest: linux, runnerCache: copy } }
          - { name: agent, vm: { guest: linux } }
        github:
          - { appId: 42, privateKeyPath: KEY, organizations: [ios], offers: [macos-26, plain, ubuntu] }
        script:
          - { name: buildkite, runnerType: agent, run: "true" }
        runners:
          - { name: lint, vm: { source: { type: local, name: golden } }, provisioner: { type: script, config: { run: "true" } } }
        """)
        #expect(RouteTable.runnerCacheLines(config) == [
            "Runner cache: /tmp/runners",
            "  macos-26  linked",
            "  plain     false",
            "  ubuntu    copy",
        ])
        #expect(RouteTable.runnerCacheLines(config, only: ["ubuntu"]) == ["Runner cache: /tmp/runners", "  ubuntu  copy"])
        #expect(RouteTable.runnerCacheLines(try load("""
        runners:
          - { name: lint, vm: { source: { type: local, name: golden } }, provisioner: { type: script, config: { run: "true" } } }
        """)) == [])
    }

    @Test func theFixturesUseTheNewKeys() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures")
        let full = try Config.load(path: fixtures.appendingPathComponent("sample_full_config.yml").path)
        #expect(full.keyIssues == [])
        #expect(full.host?.caches?.runner == "\(home)/.cache/sand/actions-runner")
        #expect(full.runners.allSatisfy { $0.vm.runnerCache == .linked })
        #expect(full.runners.allSatisfy { $0.vm.cache == nil })
        let types = try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path)
        #expect(types.keyIssues == [])
        #expect(types.host?.caches?.runner == "\(home)/.cache/sand/actions-runner")
        #expect(types.resolvedRunnerTypes.contains { $0.vm?.runnerCache == .copy })
        #expect(types.resolvedRunnerTypes.allSatisfy { $0.vm?.cache == nil })
    }
}
