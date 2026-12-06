import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
final class GuestOSDetectorTests {
    private let home: URL
    private let detector: GuestOSDetector

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    init() throws {
        home = try TemporaryFolders.make("tart-home")
        detector = GuestOSDetector(tartHome: home)
    }

    private func write(_ contents: String, at path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func oci(_ image: String) -> Config.VMSource {
        Config.VMSource(type: .oci, image: image, name: nil)
    }

    private func local(_ name: String) -> Config.VMSource {
        Config.VMSource(type: .local, image: nil, name: name)
    }

    @Test func readsTheOSOfACachedImage() throws {
        try write(#"{"version":1,"os":"linux"}"#, at: "cache/OCIs/ghcr.io/cirruslabs/ubuntu/22.04/config.json")
        try write(#"{"version":1,"os":"darwin"}"#, at: "cache/OCIs/ghcr.io/cirruslabs/macos-runner/tahoe/config.json")
        #expect(detector.guest(for: oci("ghcr.io/cirruslabs/ubuntu:22.04")) == .linux)
        #expect(detector.guest(for: oci("ghcr.io/cirruslabs/macos-runner:tahoe")) == .macos)
    }

    @Test func aMissingOSMeansMacOS() throws {
        try write(#"{"version":1}"#, at: "vms/golden/config.json")
        #expect(detector.guest(for: local("golden")) == .macos)
    }

    @Test func findsTheCacheEntryForEveryFormOfImageName() throws {
        try write(#"{"os":"linux"}"#, at: "cache/OCIs/ghcr.io/org/team/img/latest/config.json")
        try write(#"{"os":"linux"}"#, at: "cache/OCIs/ghcr.io/org/img/sha256:abc123/config.json")
        try write(#"{"os":"linux"}"#, at: "cache/OCIs/registry.local%3A5000/img/v1/config.json")
        #expect(detector.guest(for: oci("ghcr.io/org/team/img")) == .linux)
        #expect(detector.guest(for: oci("oci://ghcr.io/org/team/img:latest")) == .linux)
        #expect(detector.guest(for: oci("ghcr.io/org/img@sha256:abc123")) == .linux)
        #expect(detector.guest(for: oci("registry.local:5000/img:v1")) == .linux)
        #expect(detector.guest(for: oci("registry.local:5000/img")) == nil)
    }

    @Test func followsTheTagLinkTartCreates() throws {
        try write(#"{"os":"linux"}"#, at: "cache/OCIs/ghcr.io/org/img/sha256:abc123/config.json")
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("cache/OCIs/ghcr.io/org/img/latest"),
            withDestinationURL: home.appendingPathComponent("cache/OCIs/ghcr.io/org/img/sha256:abc123")
        )
        #expect(detector.guest(for: oci("ghcr.io/org/img:latest")) == .linux)
    }

    @Test func anythingUnexpectedIsUnknown() throws {
        try write("not json", at: "vms/garbage/config.json")
        try write(#"["darwin"]"#, at: "vms/array/config.json")
        try write(#"{"os":"windows"}"#, at: "vms/windows/config.json")
        try write(#"{"os":1}"#, at: "vms/number/config.json")
        try write(#"{"os":null}"#, at: "vms/null/config.json")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("vms/folder/config.json"), withIntermediateDirectories: true)
        try write(#"{"os":"linux","pad":"\#(String(repeating: "x", count: GuestOSDetector.maxConfigBytes))"}"#, at: "vms/huge/config.json")
        for name in ["garbage", "array", "windows", "number", "null", "folder", "huge", "missing"] {
            #expect(detector.guest(for: local(name)) == nil, "\(name)")
        }
    }

    @Test func malformedNamesAreUnknownWithoutLeavingTartHome() throws {
        try write(#"{"os":"linux"}"#, at: "vms/golden/config.json")
        try write(#"{"os":"linux"}"#, at: "cache/OCIs/img/latest/config.json")
        for image in ["img", "ghcr.io/../img", "ghcr.io//img", "ghcr.io/img:", "ghcr.io/img@", "/img", ""] {
            #expect(detector.guest(for: oci(image)) == nil, "\(image)")
        }
        for name in ["../vms/golden", "a/b", "..", ""] {
            #expect(detector.guest(for: local(name)) == nil, "\(name)")
        }
    }

    @Test func tartHomeFollowsTheEnvironment() {
        #expect(GuestOSDetector(environment: ["TART_HOME": "/srv/tart"]).tartHome.path == "/srv/tart")
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tart").path
        #expect(GuestOSDetector(environment: [:]).tartHome.path == home)
        #expect(GuestOSDetector(environment: ["TART_HOME": ""]).tartHome.path == home)
    }

    @Test func vmGuestOverridesTheImage() throws {
        try write(#"{"os":"darwin"}"#, at: "vms/golden/config.json")
        let vm = Config.VM(source: local("golden"), hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard, guest: "linux")
        #expect(detector.guest(for: vm) == .linux)
        let unknown = Config.VM(source: local("missing"), hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard, guest: "macos")
        #expect(detector.guest(for: unknown) == .macos)
    }

    @Test func vmGuestIsDecodedAndValidated() throws {
        let yaml = """
        runners:
          - name: runner-1
            vm:
              source:
                type: local
                name: golden
              guest: linux
            provisioner:
              type: script
              config:
                run: "true"
          - name: runner-2
            vm:
              source:
                type: local
                name: golden
              guest: windows
            provisioner:
              type: script
              config:
                run: "true"
        """
        let config = try Config.load(path: try writeTempFile(contents: yaml).path)
        #expect(config.runners[0].vm.guestOverride == .linux)
        #expect(config.runners[1].vm.guestOverride == nil)
        let errors = ConfigValidator().validate(config).filter { $0.severity == .error }.map(\.message)
        #expect(errors == ["runner runner-2: vm.guest must be macos or linux, not 'windows'."])
    }

    private func vm(_ source: Config.VMSource, ramGb: Int? = nil) -> Config.VM {
        Config.VM(
            source: source,
            hardware: ramGb.map { Config.Hardware(ramGb: $0, cpuCores: nil, display: nil, audio: nil) },
            mounts: [],
            cache: nil,
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
    }

    @Test func theMemorySizeComesFromRamGbWithoutReadingAnything() {
        #expect(detector.memoryMb(for: vm(oci("ghcr.io/cirruslabs/ubuntu:latest"), ramGb: 6)) == .known(6144, from: .ramGb))
    }

    @Test func theMemorySizeOfACachedImageAndALocalVMIsTheirMemorySizeInMiB() throws {
        try write(#"{"os":"linux","memorySize":4294967296}"#, at: "cache/OCIs/ghcr.io/cirruslabs/ubuntu/latest/config.json")
        try write(#"{"memorySize":8589934592}"#, at: "vms/golden/config.json")

        #expect(detector.memoryMb(for: vm(oci("ghcr.io/cirruslabs/ubuntu:latest"))) == .known(4096, from: .image))
        #expect(detector.memoryMb(for: vm(local("golden"))) == .known(8192, from: .image))
        #expect(detector.memoryMb(vmNamed: "golden") == 8192)
    }

    @Test func aMissingImageIsNotPulledButAMissingLocalVMOrABadFileIsUnreadable() throws {
        let path = { (relative: String) in self.home.appendingPathComponent(relative).path }
        #expect(detector.memoryMb(for: vm(oci("ghcr.io/cirruslabs/ubuntu:latest"))) == .notPulled)
        #expect(detector.memoryMb(for: vm(local("golden"))) == .unreadable(path("vms/golden/config.json")))
        #expect(detector.memoryMb(vmNamed: "golden") == nil)

        let cases = [
            "nosize": #"{"os":"linux"}"#,
            "text": #"{"memorySize":"8 GB"}"#,
            "fraction": #"{"memorySize":1.5}"#,
            "negative": #"{"memorySize":-1}"#,
            "flag": #"{"memorySize":true}"#,
            "broken": #"{"memorySize":"#,
            "huge": #"{"memorySize":4294967296,"pad":""# + String(repeating: "x", count: GuestOSDetector.maxConfigBytes) + #""}"#,
        ]
        for (name, contents) in cases {
            try write(contents, at: "vms/\(name)/config.json")
            #expect(detector.memoryMb(for: vm(local(name))) == .unreadable(path("vms/\(name)/config.json")), "\(name)")
            #expect(detector.memoryMb(vmNamed: name) == nil, "\(name)")
        }
    }

    @Test func aSizeThatIsNotAWholeNumberOfMiBRoundsUpAndTheLargestSizeDoesNotOverflow() {
        #expect(GuestOSDetector.memoryMb(bytes: NSNumber(value: UInt64(1_048_577))) == 2)
        #expect(GuestOSDetector.memoryMb(bytes: NSNumber(value: UInt64(1_048_576))) == 1)
        #expect(GuestOSDetector.memoryMb(bytes: NSNumber(value: UInt64.max)) == 17_592_186_044_416)
    }

    @Test func theCoreCountComesFromCpuCoresOrTheCpuCountOfTheImageOrLocalVM() throws {
        try write(#"{"os":"linux","cpuCount":4,"memorySize":4294967296}"#, at: "cache/OCIs/ghcr.io/cirruslabs/ubuntu/latest/config.json")
        try write(#"{"cpuCount":8}"#, at: "vms/golden/config.json")

        #expect(detector.cpuCount(for: vm(oci("ghcr.io/cirruslabs/ubuntu:latest"))) == 4)
        #expect(detector.cpuCount(for: vm(local("golden"))) == 8)
        #expect(detector.cpuCount(vmNamed: "golden") == 8)
        var withCores = vm(local("golden"))
        withCores = Config.VM(source: withCores.source, hardware: Config.Hardware(ramGb: nil, cpuCores: 2, display: nil, audio: nil), mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard)
        #expect(detector.cpuCount(for: withCores) == 2)
        #expect(detector.cpuCount(for: vm(oci("ghcr.io/acme/missing:latest"))) == nil)

        let cases = ["none": #"{"os":"linux"}"#, "text": #"{"cpuCount":"4"}"#, "fraction": #"{"cpuCount":1.5}"#, "zero": #"{"cpuCount":0}"#, "flag": #"{"cpuCount":true}"#, "broken": #"{"cpuCount":"#, "absurd": #"{"cpuCount":100000}"#]
        for (name, contents) in cases {
            try write(contents, at: "vms/\(name)/config.json")
            #expect(detector.cpuCount(vmNamed: name) == nil, "\(name)")
        }
    }

    @Test func aHugeRamGbIsClampedInsteadOfOverflowing() {
        #expect(detector.memoryMb(for: vm(oci("ghcr.io/cirruslabs/ubuntu:latest"), ramGb: Int.max)).mb == HostFacts.mb(gb: 1 << 40))
    }

    @Test func aNewPullThatChangesTheSizeIsReadAgain() throws {
        let path = "cache/OCIs/ghcr.io/acme/mac/latest/config.json"
        try write(#"{"memorySize":8589934592}"#, at: path)
        #expect(detector.memoryMb(for: vm(oci("ghcr.io/acme/mac"))) == .known(8192, from: .image))

        try write(#"{"memorySize":12884901888}"#, at: path)

        #expect(detector.memoryMb(for: vm(oci("ghcr.io/acme/mac"))) == .known(12288, from: .image))
    }
}
