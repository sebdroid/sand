import Foundation
import Testing
import Yams
@testable import sand

struct ConfigSafetyTests {
    private func runner(mounts: [Config.DirectoryMount], cache: Config.Cache? = nil) -> Config.RunnerConfig {
        Config.RunnerConfig(
            name: "runner-1",
            vm: Config.VM(
                source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
                hardware: nil,
                mounts: mounts,
                cache: cache,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard
            ),
            provisioner: Config.Provisioner(type: .script, script: Config.Provisioner.Script(run: "true"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: nil
        )
    }

    private func warnings(_ config: Config) -> [String] {
        ConfigValidator().validate(config).filter { $0.severity == .warning }.map(\.message)
    }

    private func mountTempDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test func mountWithoutModeDecodesAsNil() throws {
        let yaml = """
        runners:
          - name: r
            vm:
              source:
                type: oci
                image: img
              mounts:
                - host: /tmp/a
                - host: /tmp/b
                  mode: ro
            provisioner:
              type: script
              config:
                run: "true"
        """
        let config = try YAMLDecoder().decode(Config.self, from: yaml)
        let modes = config.runners[0].vm.mounts.map(\.mode)
        #expect(modes == [nil, .ro])
    }

    @Test func mountWithoutModeWarns() throws {
        let host = try mountTempDirectory()
        let config = Config(runners: [runner(mounts: [.init(hostPath: host, name: "data", mode: nil)])])
        let messages = warnings(config)
        #expect(messages.contains { $0.contains("vm.mounts data has no mode and defaults to rw") })
    }

    @Test func explicitModesDoNotWarn() throws {
        let host = try mountTempDirectory()
        let config = Config(runners: [runner(mounts: [
            .init(hostPath: host, name: "rw", mode: .rw),
            .init(hostPath: host, name: "ro", mode: .ro),
        ])])
        #expect(warnings(config).isEmpty)
    }
}

extension ConfigSafetyTests {
    private static let privateKeyPath: String = {
        let url = try! writeTempFile(contents: "key", suffix: ".pem")
        try! FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url.path
    }()

    private func githubRunner(name: String, mounts: [Config.DirectoryMount] = [], cacheHost: String?) -> Config.RunnerConfig {
        let github = GitHubProvisionerConfig(
            appId: 1,
            organization: "acme",
            repository: nil,
            privateKeyPath: Self.privateKeyPath,
            runnerName: name,
            extraLabels: nil
        )
        return Config.RunnerConfig(
            name: name,
            vm: Config.VM(
                source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
                hardware: nil,
                mounts: mounts,
                cache: cacheHost.map { Config.Cache(hostPath: $0, name: nil) },
                run: .default,
                diskSizeGb: nil,
                ssh: .standard
            ),
            provisioner: Config.Provisioner(type: .github, script: nil, github: github),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: nil
        )
    }

    private func overlapWarnings(_ config: Config) -> [String] {
        ConfigValidator().validate(config).map(\.message).filter { $0.contains("runner cache") }
    }

    private func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func tempRoot() throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try makeDirectory(root)
        return root
    }

    @Test func writableMountOverDefaultCacheWarns() {
        let cache = Config.expandPath(Config.Cache.defaultHostPath)
        let config = Config(runners: [githubRunner(
            name: "gh",
            mounts: [.init(hostPath: cache, name: "c", mode: .rw)],
            cacheHost: nil
        )])
        let messages = overlapWarnings(config)
        #expect(messages.count == 1)
        #expect(messages.first?.contains(cache) == true)
        #expect(ConfigValidator().validate(config).allSatisfy { !$0.message.contains("runner cache") || $0.severity == .warning })
    }

    @Test func mountWithoutModeOverCacheWarns() throws {
        let root = try tempRoot()
        let config = Config(runners: [githubRunner(
            name: "gh",
            mounts: [.init(hostPath: root, name: "c", mode: nil)],
            cacheHost: root + "/cache"
        )])
        #expect(overlapWarnings(config).count == 1)
    }

    @Test func writableParentOfCacheWarnsButReadOnlyDoesNot() throws {
        let root = try tempRoot()
        let cache = root + "/a/cache"
        try makeDirectory(cache)
        let rw = Config(runners: [githubRunner(name: "gh", mounts: [.init(hostPath: root, name: "m", mode: .rw)], cacheHost: cache)])
        let ro = Config(runners: [githubRunner(name: "gh", mounts: [.init(hostPath: root, name: "m", mode: .ro)], cacheHost: cache)])
        #expect(overlapWarnings(rw).count == 1)
        #expect(overlapWarnings(ro).isEmpty)
    }

    @Test func siblingWithSharedPrefixDoesNotWarn() throws {
        let root = try tempRoot()
        try makeDirectory(root + "/cache")
        try makeDirectory(root + "/cache-other")
        let config = Config(runners: [githubRunner(
            name: "gh",
            mounts: [.init(hostPath: root + "/cache-other", name: "m", mode: .rw)],
            cacheHost: root + "/cache"
        )])
        #expect(overlapWarnings(config).isEmpty)
    }

    @Test func mountInsideCacheDoesNotWarn() throws {
        let root = try tempRoot()
        try makeDirectory(root + "/cache/sub")
        let config = Config(runners: [githubRunner(
            name: "gh",
            mounts: [.init(hostPath: root + "/cache/sub", name: "m", mode: .rw)],
            cacheHost: root + "/cache"
        )])
        #expect(overlapWarnings(config).isEmpty)
    }

    @Test func scriptRunnerMountOverGithubCacheWarnsOnScriptRunner() throws {
        let root = try tempRoot()
        let cache = root + "/cache"
        try makeDirectory(cache)
        let script = runner(mounts: [.init(hostPath: root, name: "m", mode: .rw)])
        let config = Config(runners: [script, githubRunner(name: "gh", cacheHost: cache)])
        let messages = ConfigValidator().validate(config).map(\.message).filter { $0.contains("runner cache") }
        #expect(messages.count == 1)
        #expect(messages.first?.hasPrefix("runner runner-1:") == true)
    }

    @Test func noGithubRunnerMeansNoOverlapWarning() throws {
        let root = try tempRoot()
        let config = Config(runners: [runner(mounts: [.init(hostPath: root, name: "m", mode: .rw)])])
        #expect(overlapWarnings(config).isEmpty)
    }

    @Test func caseDifferenceAndTrailingSlashAndDotDotWarn() throws {
        let root = try tempRoot()
        let cache = root + "/Cache"
        try makeDirectory(cache)
        for host in [root + "/cache", root + "/Cache/", root + "/x/../Cache"] {
            let config = Config(runners: [githubRunner(name: "gh", mounts: [.init(hostPath: host, name: "m", mode: .rw)], cacheHost: cache)])
            #expect(overlapWarnings(config).count == 1, "\(host)")
        }
    }

    @Test func symlinkedMountHostWarns() throws {
        let root = try tempRoot()
        let cache = root + "/cache"
        try makeDirectory(cache)
        let link = root + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: cache)
        let config = Config(runners: [githubRunner(name: "gh", mounts: [.init(hostPath: link, name: "m", mode: .rw)], cacheHost: cache)])
        #expect(overlapWarnings(config).count == 1)
    }

    @Test func cacheNotCreatedYetUnderSymlinkedParentWarns() throws {
        let root = try tempRoot()
        try makeDirectory(root + "/real")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        let config = Config(runners: [githubRunner(
            name: "gh",
            mounts: [.init(hostPath: root + "/real", name: "m", mode: .rw)],
            cacheHost: root + "/link/sand/actions-runner"
        )])
        #expect(overlapWarnings(config).count == 1)
    }

    @Test func sharedCacheDirectoryWarnsOncePerMount() throws {
        let root = try tempRoot()
        let cache = root + "/cache"
        try makeDirectory(cache)
        let config = Config(runners: [
            githubRunner(name: "a", mounts: [.init(hostPath: root, name: "m", mode: .rw)], cacheHost: cache),
            githubRunner(name: "b", cacheHost: cache),
            githubRunner(name: "c", cacheHost: cache + "/")
        ])
        #expect(overlapWarnings(config).count == 1)
    }
}
