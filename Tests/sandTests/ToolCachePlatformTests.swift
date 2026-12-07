import Foundation
import Testing
@testable import sand

struct ToolCachePlatformTests {
    @Test func ubuntu2404GivesItsOwnPlatform() throws {
        let facts = ImageFacts(os: "ubuntu 24.04", sudo: true)
        #expect(facts.toolCachePlatform(guest: .linux) == .supported(.ubuntu("24.04")))
        let platform = ToolCachePlatform.ubuntu("24.04")
        #expect(platform.stem == "linux-arm64-ubuntu24.04")
        #expect(platform.imageName == "linux-arm64-ubuntu24.04.img")
        #expect(platform.guest == .linux)
        #expect(platform.title == "Ubuntu 24.04")
        #expect(platform.mountPoint(for: "dotnet") == "/mnt/sand-tool-cache/dotnet")
        #expect(platform.buildToolFolder(for: "dotnet") == "/opt/hostedtoolcache")
        #expect(platform.jobToolFolder == "/opt/hostedtoolcache")
        #expect(platform.toolsetFolder == "images/ubuntu/toolsets")
        #expect(platform.manifestPlatform == "linux")
        #expect(platform.manifestVersion == "24.04")
        #expect(platform.runnerAsset == "linux-arm64")
        #expect(platform.runnerOS == "Linux")
        #expect(platform.rubyAsset("3.4.7") == "ruby-3.4.7-ubuntu-24.04-arm64.tar.gz")
    }

    @Test func anotherDistributionIsUnsupportedWithItsIDAndVersion() {
        #expect(ImageFacts(os: "debian 12").toolCachePlatform(guest: .linux) == .unsupported(id: "debian", version: "12"))
        #expect(ImageFacts(os: "arch").toolCachePlatform(guest: .linux) == .unsupported(id: "arch", version: ""))
    }

    // The version becomes part of a file name under host.caches.tools.
    @Test(arguments: ["../../x", "24.04/..", "24", "24.04.1", "24.04 LTS", ""])
    func anUbuntuVersionThatIsNotTwoNumbersIsUnsupported(_ version: String) {
        let facts = ImageFacts(os: version.isEmpty ? "ubuntu" : "ubuntu \(version)")
        #expect(facts.toolCachePlatform(guest: .linux) == .unsupported(id: "ubuntu", version: version))
    }

    @Test func aLinuxImageWhoseFactsAreUnknownHasNoPlatformYet() {
        #expect(ImageFacts().toolCachePlatform(guest: .linux) == nil)
        #expect(ImageFacts(sudo: true).toolCachePlatform(guest: .linux) == nil)
    }

    @Test func aMacOSGuestTakesTheMacOSImageWhateverItsFacts() {
        #expect(ImageFacts().toolCachePlatform(guest: .macos) == .supported(.macOS))
        #expect(ImageFacts(macOS: "15.6").toolCachePlatform(guest: .macos) == .supported(.macOS))
        let platform = ToolCachePlatform.macOS
        #expect(platform.stem == "macos-arm64")
        #expect(platform.imageName == "macos-arm64.img")
        #expect(platform.guest == .macos)
        #expect(platform.title == "macOS")
        #expect(platform.mountPoint(for: "dotnet") == "/Volumes/SandToolCache-dotnet")
        #expect(platform.buildToolFolder(for: "dotnet") == "/Volumes/SandToolCache-dotnet/hostedtoolcache")
        #expect(platform.jobToolFolder == "/Users/runner/hostedtoolcache")
        #expect(platform.toolsetFolder == "images/macos/toolsets")
        #expect(platform.manifestPlatform == "darwin")
        #expect(platform.manifestVersion == nil)
        #expect(platform.runnerAsset == "osx-arm64")
        #expect(platform.runnerOS == "macOS")
        #expect(platform.rubyAsset("3.4.7") == "ruby-3.4.7-darwin-arm64.tar.gz")
    }
}
