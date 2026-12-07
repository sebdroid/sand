import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ImageFactsTests {
    private let day: TimeInterval = 24 * 3_600

    @Test func anOCIImageIsKeyedByItsManifestDigest() throws {
        let tart = try TemporaryFolders.make("tart")
        let repository = tart.appendingPathComponent("cache/OCIs/ghcr.io/cirruslabs/macos-tahoe-xcode")
        let digest = "sha256:" + String(repeating: "ab", count: 32)
        try FileManager.default.createDirectory(at: repository.appendingPathComponent(digest), withIntermediateDirectories: true)
        try Data("{}".utf8).writeUnsynced(to: repository.appendingPathComponent(digest).appendingPathComponent("config.json"))
        try FileManager.default.createSymbolicLink(atPath: repository.appendingPathComponent("latest").path, withDestinationPath: digest)
        let detector = GuestOSDetector(tartHome: tart)

        let key = ImageFactsStore.key(for: .init(type: .oci, image: "ghcr.io/cirruslabs/macos-tahoe-xcode:latest", name: nil), detector: detector)

        #expect(key == "sha256_" + String(repeating: "ab", count: 32))
        #expect(ImageFactsStore.key(for: .init(type: .oci, image: "ghcr.io/cirruslabs/macos-tahoe-xcode@\(digest)", name: nil), detector: detector) == key)
    }

    @Test func aLocalVMIsKeyedByItsNameAndTheTimeItsConfigWasWritten() throws {
        let tart = try TemporaryFolders.make("tart")
        let config = tart.appendingPathComponent("vms/golden/config.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).writeUnsynced(to: config)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: config.path)
        let detector = GuestOSDetector(tartHome: tart)

        #expect(ImageFactsStore.key(for: .init(type: .local, image: nil, name: "golden"), detector: detector) == "golden-1700000000")
        #expect(ImageFactsStore.key(for: .init(type: .local, image: nil, name: "missing"), detector: detector) == nil)
        #expect(ImageFactsStore.key(for: .init(type: .oci, image: "ghcr.io/acme/not-pulled:1", name: nil), detector: detector) == nil)
    }

    @Test func theStepOutputGivesTheMacOSVersionOrTheLinuxReleaseAndSudo() {
        var macOS = ImageFacts()
        macOS.read(stepOutput: "os=Darwin\nversion=26.6.2\nsudo=yes\n")
        #expect(macOS == ImageFacts(macOS: "26.6.2", sudo: true))

        var linux = ImageFacts(grow: "ok")
        linux.read(stepOutput: "os=Linux\nversion=ubuntu 24.04\nsudo=no\n")
        #expect(linux == ImageFacts(os: "ubuntu 24.04", sudo: false, grow: "ok"))

        var nothing = ImageFacts(macOS: "15.7")
        nothing.read(stepOutput: "Darwin\narm64\n")
        #expect(nothing == ImageFacts(macOS: "15.7"))
    }

    private func given(_ mount: ImageFacts.RunnerCache.Mount, since: Date, version: String = "1") -> ImageFacts {
        ImageFacts(runnerCache: .init(mount: mount, code: 8, message: "needs root", since: since, sandVersion: version, failures: 2))
    }

    @Test func theOwnTagIsTriedAgainAfterSevenDays() {
        let now = Date()
        #expect(given(.defaultTag, since: now.addingTimeInterval(-6 * day)).ownTagGivenUp(now: now, sandVersion: "1")?.mount == .defaultTag)
        #expect(given(.defaultTag, since: now.addingTimeInterval(-7 * day)).ownTagGivenUp(now: now, sandVersion: "1") == nil)
        #expect(given(.ownTag, since: now).ownTagGivenUp(now: now, sandVersion: "1") == nil)
    }

    @Test func theOwnTagIsTriedAgainWhenSandChanges() {
        let now = Date()
        #expect(given(.copy, since: now).ownTagGivenUp(now: now, sandVersion: "1")?.mount == .copy)
        #expect(given(.copy, since: now).ownTagGivenUp(now: now, sandVersion: "2") == nil)
    }

    @Test func onlyTwoFailuresInARowOfTheSameKindAreStored() throws {
        let store = ImageFactsStore(directory: try TemporaryFolders.make("images"), sandVersion: "1")

        #expect(store.recordOwnTag("a", code: 8, message: "needs root", storedAs: .defaultTag)?.mount == .ownTag)
        #expect(store.recordOwnTag("a", code: 8, message: "needs root", storedAs: .defaultTag)?.mount == .defaultTag)

        store.recordOwnTag("b", code: 8, message: "needs root", storedAs: .defaultTag)
        store.recordOwnTag("b", code: 127, message: "no mount_virtiofs", storedAs: .defaultTag)
        #expect(store.load("b")?.runnerCache?.failures == 1)
        store.recordOwnTag("b", code: 0, message: "", storedAs: nil)
        #expect(store.recordOwnTag("b", code: 127, message: "no mount_virtiofs", storedAs: .defaultTag)?.mount == .ownTag)

        store.recordOwnTag("c", code: 5, message: "no sudo", storedAs: .copy)
        let linux = try #require(store.recordOwnTag("c", code: 5, message: "no sudo", storedAs: .copy))
        #expect([linux.mount.rawValue, String(linux.code), linux.message, linux.sandVersion, String(linux.failures)] == ["copy", "5", "no sudo", "1", "2"])
    }

    @Test func theFileKeepsWhatItDoesNotChange() throws {
        let store = ImageFactsStore(directory: try TemporaryFolders.make("images"), sandVersion: "1")
        let mount = ImageFacts.ToolCacheMount(result: "ok", image: .init(size: 512, modifiedSeconds: 1, modifiedNanoseconds: 0), hostOSBuild: "25A1")
        _ = store.update("a") { $0.toolCacheMount = ["/caches/github/macos-arm64.img": mount] }

        _ = store.update("a") { $0.read(stepOutput: "os=Darwin\nversion=26.6.2\nsudo=yes\n") }

        #expect(store.load("a") == ImageFacts(macOS: "26.6.2", sudo: true, toolCacheMount: ["/caches/github/macos-arm64.img": mount]))
        let text = try String(contentsOf: store.directory.appendingPathComponent("a.json"), encoding: .utf8)
        #expect(text.contains("\"macOS\" : \"26.6.2\""))
    }

    @Test func aCacheThatDidNotMountStaysOffUntilTheCacheImageOrThisMacsMacOSChanges() {
        let stamp = ToolCacheDisk.Stamp(size: 512, modifiedSeconds: 1, modifiedNanoseconds: 0, device: 1, inode: 7)
        let image = "/caches/github/macos-arm64.img"
        let facts = ImageFacts(toolCacheMount: [image: .init(result: "Volume on disk4s1 failed to mount", image: stamp, hostOSBuild: "25A1")])

        #expect(facts.toolCacheMountFailure(image: image, stamp: stamp, hostOSBuild: "25A1") == "Volume on disk4s1 failed to mount")
        var rebuilt = stamp
        rebuilt.inode = 8
        #expect(facts.toolCacheMountFailure(image: image, stamp: rebuilt, hostOSBuild: "25A1") == nil)
        #expect(facts.toolCacheMountFailure(image: image, stamp: stamp, hostOSBuild: "25B2") == nil)
        #expect(facts.toolCacheMountFailure(image: "/caches/dotnet/macos-arm64.img", stamp: stamp, hostOSBuild: "25A1") == nil)
        let mounted = ImageFacts(toolCacheMount: [image: .init(result: "ok", image: stamp, hostOSBuild: "25A1")])
        #expect(mounted.toolCacheMountFailure(image: image, stamp: stamp, hostOSBuild: "25A1") == nil)
    }
}
