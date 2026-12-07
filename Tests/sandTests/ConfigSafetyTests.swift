import Foundation
import Testing
import Yams
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigSafetyTests {
    private func mountText(_ mounts: [(host: String, name: String, mode: String?)]) -> String {
        "mounts: [" + mounts.map { mount in
            "{ host: \(mount.host), name: \(mount.name)" + (mount.mode.map { ", mode: \($0)" } ?? "") + " }"
        }.joined(separator: ", ") + "]"
    }

    private func script(mounts: [(host: String, name: String, mode: String?)]) throws -> Config {
        try Config.load(data: Data(ConfigYAML.script(vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest }, \(mountText(mounts)) }").utf8))
    }

    private func warnings(_ config: Config) -> [String] {
        ConfigValidator().validate(config).filter { $0.severity == .warning }.map(\.message)
    }

    private func mountTempDirectory() throws -> String {
        try TemporaryFolders.make("mount").path
    }

    @Test func mountWithoutModeDecodesAsNil() throws {
        let yaml = """
        runnerTypes:
          - name: box
            vm:
              source:
                type: oci
                image: img
              mounts:
                - host: /tmp/a
                - host: /tmp/b
                  mode: ro
        script:
          - { name: slot, runnerType: box, run: "true" }
        """
        let config = try YAMLDecoder().decode(Config.self, from: yaml)
        let modes = config.runnerTypes[0].vm?.mounts?.map(\.mode)
        #expect(modes == [nil, .ro])
    }

    @Test func mountWithoutModeWarns() throws {
        let host = try mountTempDirectory()
        let config = try script(mounts: [(host, "data", nil)])
        let messages = warnings(config)
        #expect(messages.contains { $0.contains("vm.mounts data has no mode and defaults to rw") })
    }

    @Test func explicitModesDoNotWarn() throws {
        let host = try mountTempDirectory()
        let config = try script(mounts: [(host, "rw", "rw"), (host, "ro", "ro")])
        #expect(warnings(config).isEmpty)
    }
}

extension ConfigSafetyTests {
    private var privateKeyPath: String {
        let url = try! writeTempFile(contents: "key", suffix: ".pem")
        try! FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url.path
    }

    private func githubWarm(mounts: [(host: String, name: String, mode: String?)] = [], cacheHost: String? = nil) throws -> Config {
        let yaml = ConfigYAML.githubWarm(
            "gh",
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy, \(mountText(mounts)) }",
            key: "privateKeyPath: \(privateKeyPath)"
        ) + (cacheHost.map { "host: { caches: { runner: \($0) } }\n" } ?? "")
        return try Config.load(data: Data(yaml.utf8))
    }

    private func overlapWarnings(_ config: Config) -> [String] {
        ConfigValidator().validate(config).map(\.message).filter { $0.contains("runner cache") }
    }

    private func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func tempRoot() throws -> String {
        try TemporaryFolders.make("root").path
    }

    @Test func writableMountOverDefaultCacheWarns() throws {
        let cache = Config.expandPath(HostConfig.Caches.defaultRunner)
        let config = try githubWarm(mounts: [(cache, "c", "rw")])
        let messages = overlapWarnings(config)
        #expect(messages.count == 1)
        #expect(messages.first?.contains(cache) == true)
        #expect(ConfigValidator().validate(config).allSatisfy { !$0.message.contains("runner cache") || $0.severity == .warning })
    }

    @Test func mountWithoutModeOverCacheWarns() throws {
        let root = try tempRoot()
        let config = try githubWarm(mounts: [(root, "c", nil)], cacheHost: root + "/cache")
        #expect(overlapWarnings(config).count == 1)
    }

    @Test func writableParentOfCacheWarnsButReadOnlyDoesNot() throws {
        let root = try tempRoot()
        let cache = root + "/a/cache"
        try makeDirectory(cache)
        let rw = try githubWarm(mounts: [(root, "m", "rw")], cacheHost: cache)
        let ro = try githubWarm(mounts: [(root, "m", "ro")], cacheHost: cache)
        #expect(overlapWarnings(rw).count == 1)
        #expect(overlapWarnings(ro).isEmpty)
    }

    @Test func siblingWithSharedPrefixDoesNotWarn() throws {
        let root = try tempRoot()
        try makeDirectory(root + "/cache")
        try makeDirectory(root + "/cache-other")
        let config = try githubWarm(mounts: [(root + "/cache-other", "m", "rw")], cacheHost: root + "/cache")
        #expect(overlapWarnings(config).isEmpty)
    }

    @Test func mountInsideCacheDoesNotWarn() throws {
        let root = try tempRoot()
        try makeDirectory(root + "/cache/sub")
        let config = try githubWarm(mounts: [(root + "/cache/sub", "m", "rw")], cacheHost: root + "/cache")
        #expect(overlapWarnings(config).isEmpty)
    }

    @Test func scriptRunnerMountOverGithubCacheWarnsOnScriptRunner() throws {
        let root = try tempRoot()
        let cache = root + "/cache"
        try makeDirectory(cache)
        let config = try Config.load(data: Data("""
            runnerTypes:
              - { name: agent, vm: { source: { type: oci, image: ghcr.io/acme/vm:latest }, \(mountText([(root, "m", "rw")])) } }
              - { name: gh, vm: { source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy } }
            script:
              - { name: slot, runnerType: agent, run: "true" }
            github:
              - { appId: 1, privateKeyPath: \(privateKeyPath), organizations: [acme], offers: [gh], overrides: [{ runnerType: gh, warm: 1 }] }
            host: { caches: { runner: \(cache) } }
            """.utf8))
        let messages = ConfigValidator().validate(config).map(\.message).filter { $0.contains("runner cache") }
        #expect(messages.count == 1)
        #expect(messages.first?.hasPrefix("runnerType agent:") == true)
    }

    @Test func noGithubRunnerMeansNoOverlapWarning() throws {
        let root = try tempRoot()
        let config = try script(mounts: [(root, "m", "rw")])
        #expect(overlapWarnings(config).isEmpty)
    }

    @Test func caseDifferenceAndTrailingSlashAndDotDotWarn() throws {
        let root = try tempRoot()
        let cache = root + "/Cache"
        try makeDirectory(cache)
        for host in [root + "/cache", root + "/Cache/", root + "/x/../Cache"] {
            let config = try githubWarm(mounts: [(host, "m", "rw")], cacheHost: cache)
            #expect(overlapWarnings(config).count == 1, "\(host)")
        }
    }

    @Test func symlinkedMountHostWarns() throws {
        let root = try tempRoot()
        let cache = root + "/cache"
        try makeDirectory(cache)
        let link = root + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: cache)
        let config = try githubWarm(mounts: [(link, "m", "rw")], cacheHost: cache)
        #expect(overlapWarnings(config).count == 1)
    }

    @Test func cacheNotCreatedYetUnderSymlinkedParentWarns() throws {
        let root = try tempRoot()
        try makeDirectory(root + "/real")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        let config = try githubWarm(mounts: [(root + "/real", "m", "rw")], cacheHost: root + "/link/sand/actions-runner")
        #expect(overlapWarnings(config).count == 1)
    }

    @Test func sharedCacheDirectoryWarnsOncePerMount() throws {
        let root = try tempRoot()
        let cache = root + "/cache"
        try makeDirectory(cache)
        let config = try Config.load(data: Data("""
            runnerTypes:
              - { name: a, vm: { source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy, \(mountText([(root, "m", "rw")])) } }
              - { name: b, vm: { source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy } }
              - { name: c, vm: { source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy } }
            github:
              - { appId: 1, privateKeyPath: \(privateKeyPath), organizations: [acme], overrides: [{ runnerType: a, warm: 1 }, { runnerType: b, warm: 1 }, { runnerType: c, warm: 1 }] }
            host: { caches: { runner: \(cache) } }
            """.utf8))
        #expect(overlapWarnings(config).count == 1)
    }
}
