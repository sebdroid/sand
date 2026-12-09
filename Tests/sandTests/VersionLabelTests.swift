import Foundation
import Testing
@testable import sand

// The version label names the system a runner's VM runs: macos-<major>, or <ID>-<VERSION_ID> of a Linux guest. A
// runner takes it from its own VM, a route from what sand has read of its image, and a job that asks for one sand has
// not read yet waits rather than finds no route.
@Suite(.removesTemporaryFolders)
struct VersionLabelTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")
    private static let image = "ghcr.io/my-org/macos-xcode:latest"
    private static let linuxImage = "ghcr.io/my-org/ubuntu-box:latest"
    private static let groups = ["my-org": OrganizationGroups(groups: [runnerGroup(1, "Default", isDefault: true)], selectedRepositories: [:], unreadable: [:], visibleGroups: [:])]
    private static let myOrg = RunnerScope.organization("my-org")

    private let tart: URL
    private let state: URL
    private let detector: GuestOSDetector
    private let facts: ImageFactsStore

    init() throws {
        tart = try TemporaryFolders.make("tart")
        state = try TemporaryFolders.make("state")
        detector = GuestOSDetector(tartHome: tart)
        facts = ImageFactsStore.standard(stateDirectory: state)
    }

    private static func config(_ types: [String]) -> String {
        """
        runnerTypes:
        \(types.joined(separator: "\n"))
        github:
          - name: work
            serverUrl: https://example.ghe.com
            clientId: Iv23liExampleWorkApp
            privateKeyPath: /tmp/work.pem
            organizations: [my-org]
        """
    }

    private func load(_ types: String...) throws -> Config {
        try Config.load(path: writeTempFile(contents: Self.config(types)).path)
    }

    // What a pull leaves on the Mac: the image's folder under its digest, and its tag linked to it, as Tart keeps them.
    private func pull(_ image: String, digest: String, os: String = "darwin") throws {
        let path = try #require(GuestOSDetector.ociCachePath(image))
        let parent = path.dropLast().reduce(tart.appendingPathComponent("cache/OCIs")) { $0.appendingPathComponent($1) }
        let folder = parent.appendingPathComponent("sha256:\(digest)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #"{"os":"\#(os)"}"#.writeUnsynced(to: folder.appendingPathComponent("config.json"), atomically: true)
        let tag = parent.appendingPathComponent(path[path.count - 1])
        try? FileManager.default.removeItem(at: tag)
        try FileManager.default.createSymbolicLink(at: tag, withDestinationURL: folder)
    }

    // A VM in Tart's list, as a local source names it.
    private func local(_ name: String, os: String = "darwin") throws {
        let folder = tart.appendingPathComponent("vms/\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #"{"os":"\#(os)"}"#.writeUnsynced(to: folder.appendingPathComponent("config.json"), atomically: true)
    }

    // What every boot of a VM of the source writes, as VMLifecycle.readFacts does: the facts of the image as it is now,
    // and the last system of the source.
    private func boot(_ source: Config.VMSource, macOS: String? = nil, linux: String? = nil) throws {
        let key = try #require(ImageFactsStore.key(for: source, detector: detector))
        let output = macOS.map { "os=Darwin\nversion=\($0)\nsudo=yes\n" } ?? "os=Linux\nversion=\(linux ?? "")\nsudo=yes\n"
        let written = facts.update(key) { $0.read(stepOutput: output) }
        facts.recordSystem(source: source, facts: written)
    }

    private func oci(_ image: String = VersionLabelTests.image) -> Config.VMSource {
        Config.VMSource(type: .oci, image: image, name: nil)
    }

    private func routes(_ config: Config) -> [RunnerRoute] {
        config.routes(guest: detector.guest(for:), notPulled: detector.notPulled, version: ImageFactsStore.versionReader(facts, detector: detector))
    }

    private func context(_ config: Config) -> DemandContext {
        let detector = detector
        return DemandContext(
            routes: DemandRoute.routes(
                config: config, entries: [0], guest: { detector.guest(for: $0) }, notPulled: { detector.notPulled($0) },
                version: ImageFactsStore.versionReader(facts, detector: detector)
            ),
            listedRepositories: [],
            repositories: ["my-org/app": repositoryInfo("my-org/app", id: 10)],
            groups: Self.groups
        )
    }

    private func match(_ labels: [String], _ context: DemandContext) -> RouteMatch {
        JobRouting.match(queuedJob(labels, repository: "my-org/app"), context: context)
    }

    private func waiting(_ labels: [String], _ kind: ImageWaitRoute.Kind, type: String = "macos-xcode", image: String = VersionLabelTests.image) -> RouteMatch {
        .unmatched(.waitingForImage(labels: labels, routes: [ImageWaitRoute(index: 0, title: "\(type) on work (my-org)", typeName: type, image: image, kind: kind)]))
    }

    // MARK: The label

    @Test func versionLabelSpelling() {
        #expect(VersionLabel.label(os: .macos, system: "27.1") == "macos-27")
        #expect(VersionLabel.label(os: .macos, system: "26.4.1") == "macos-26")
        #expect(VersionLabel.label(os: .macos, system: "27") == "macos-27")
        #expect(VersionLabel.label(os: .linux, system: "ubuntu 24.04") == "ubuntu-24.04")
        #expect(VersionLabel.label(os: .linux, system: "debian 12") == "debian-12")
        #expect(VersionLabel.label(os: .linux, system: "opensuse-leap 15.6") == "opensuse-leap-15.6")
        #expect(VersionLabel.label(os: .linux, system: "Fedora 41") == "fedora-41")
    }

    // A system with no version, or one a label cannot hold, gives none: there is nothing to wait for.
    @Test func noVersionLabelForAMissingPartOrOddCharacters() {
        for (os, system) in [(GuestOS.macos, ""), (.macos, "abc"), (.macos, "²7.1"), (.linux, "arch"), (.linux, "ubuntu"), (.linux, " 24.04"), (.linux, "ubuntu 24/04"), (.linux, "my distro 1")] {
            #expect(VersionLabel.label(os: os, system: system) == nil, "\(os) \(system)")
        }
    }

    // Kept narrow, so that an everyday label never makes a job wait, and a job written for GitHub's own arm runners,
    // whose VERSION_ID never holds -arm, does not either.
    @Test func couldBeKnowsOnlyMacOSAndTheListedLinuxIDs() {
        for label in ["node-20", "gpu-1", "xcode-26", "macos-xcode", "macos-27.1", "macos-", "ubuntu-24.04-arm", "ubuntu-", "mylinux-1.0", "arch-1", "macos-latest"] {
            #expect(!VersionLabel.couldBe(label, guest: nil), "\(label)")
        }
        for label in ["macos-27", "MACOS-15", "ubuntu-24.04", "debian-12", "opensuse-leap-15.6", "alpine-3.20.0", "amzn-2023"] {
            #expect(VersionLabel.couldBe(label, guest: nil), "\(label)")
        }
        #expect(VersionLabel.couldBe("macos-27", guest: .macos) && !VersionLabel.couldBe("macos-27", guest: .linux))
        #expect(VersionLabel.couldBe("ubuntu-24.04", guest: .linux) && !VersionLabel.couldBe("ubuntu-24.04", guest: .macos))
    }

    // MARK: A runner's own version

    @Test func aRunnerTakesTheVersionItsOwnVMSays() {
        let labels = RunnerLabels(typeName: "macos-xcode", changes: [LabelChange(add: ["xcode"])], routeFacts: .route(guest: .macos))
        #expect(labels.resolved(RunnerFacts(platform: "osx-arm64", system: "27.1")) == ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-27", "xcode"])
        #expect(labels.resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "xcode"])
        #expect(labels.resolved(RunnerFacts(platform: "linux-arm64", system: "ubuntu 24.04")) == ["self-hosted", "Linux", "ARM64", "sand", "macos-xcode", "ubuntu-24.04", "xcode"])
        #expect(RunnerFacts(platform: "linux-arm64", system: "27.1").version == nil)
        #expect(RunnerFacts(platform: "osx-arm64", system: "ubuntu 24.04").version == nil)
    }

    @Test func theRegistrationCommandReadsTheVersionBeforeUnameAndTheLastVersionLineCounts() {
        #expect(VMLifecycle.runnerSystemCommand == "\(ImageFacts.versionCommand); uname -s; uname -m")
        #expect(ImageFacts.stepCommand.contains(ImageFacts.versionCommand))
        let output = "motd: version=1 of the banner\nversion=bad\nversion=26.4.1\nDarwin\narm64\n"
        #expect(ImageFacts.version(in: output) == "26.4.1")
        #expect(Runner.runnerPlatform(unameOutput: output) == "osx-arm64")
        #expect(ImageFacts.version(in: "version=\nLinux\naarch64\n") == nil)
        #expect(ImageFacts.version(in: "Darwin\narm64\n") == nil)
    }

    @Test func anOnDemandRunnerRegistersWithItsOwnVersion() async throws {
        let f = try await OnDemandFixture(uname: "version=26.4.1\nDarwin\narm64\n")
        try await f.startListening()
        #expect(f.registrations.registeredLabels == [["self-hosted", "macOS", "ARM64", "sand", "macos-27", "macos-26"]])
        #expect(await f.tracker.view.labels == ["self-hosted", "macOS", "ARM64", "sand", "macos-27", "macos-26"])
    }

    // MARK: The switch

    @Test func theVersionSwitchLeavesOutAnyVersionAndTheMostSpecificLevelWins() {
        let on = RunnerFacts(platform: "osx-arm64", system: "27.1")
        let off = RunnerLabels(typeName: "mac", changes: [LabelChange(version: false)])
        #expect(off.resolved(on) == ["self-hosted", "macOS", "ARM64", "sand", "mac"])
        #expect(off.resolved(RunnerFacts(platform: "osx-arm64", system: "28.0")) == ["self-hosted", "macOS", "ARM64", "sand", "mac"])
        #expect(RunnerLabels(changes: [LabelChange(version: false), LabelChange(add: ["x"]), LabelChange(version: true)]).resolved(on).contains("macos-27"))
        #expect(!RunnerLabels(changes: [LabelChange(version: true), LabelChange(version: false)]).resolved(on).contains("macos-27"))
        #expect(RunnerLabels(changes: [LabelChange(remove: ["macos-27"])]).resolved(on) == ["self-hosted", "macOS", "ARM64", "sand"])
        #expect(RunnerLabels(changes: [LabelChange(remove: ["macos-27"]), LabelChange(add: ["macos-27"])]).resolved(on) == ["self-hosted", "macOS", "ARM64", "sand", "macos-27"])
        #expect(RunnerLabels(typeName: "mac").configuredCount == RunnerLabels(typeName: "mac", changes: [LabelChange(version: false)]).configuredCount)
    }

    // The changes are a github entry's and a type's, or a type's and an overrides entry's. The label comes back after the
    // name.
    @Test func aVersionSwitchOutweighsALessSpecificLevelsRemove() {
        let on = RunnerFacts(platform: "osx-arm64", system: "27.1")
        let entryRemoves = RunnerLabels(typeName: "mac", changes: [LabelChange(add: ["xcode"], remove: ["macos-27"]), LabelChange(version: true)])
        #expect(entryRemoves.resolved(on) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "macos-27", "xcode"])
        #expect(entryRemoves.keepsVersion && entryRemoves.keeps(version: "macos-27"))
        let overridesRemove = RunnerLabels(typeName: "mac", changes: [LabelChange(version: true), LabelChange(remove: ["macos-27"])])
        #expect(overridesRemove.resolved(on) == ["self-hosted", "macOS", "ARM64", "sand", "mac"])
        #expect(!overridesRemove.keeps(version: "macos-27") && overridesRemove.keeps(version: "macos-28"))
        #expect(RunnerLabels(typeName: "mac", changes: [LabelChange(version: false), LabelChange(add: ["macos-27"])]).resolved(on) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "macos-27"])
        #expect(RunnerLabels(typeName: "mac", changes: [LabelChange(remove: ["macos-27"], version: true)]).resolved(on) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "macos-27"])
    }

    @Test func theSwitchIsWrittenBackInTheLabelsMapAndExtraLabelsKeepsIt() {
        #expect(LabelChange(add: ["x"], version: false).flowYAML == "{ add: [x], version: false }")
        #expect(LabelChange.level(extraLabels: ["a,b"], labels: LabelChange(version: false)) == LabelChange(add: ["a", "b"], version: false))
    }

    // MARK: A route's version

    // A pull that brings a new copy of a tag keeps the version sand read for the source until a VM of that copy says its
    // own, so jobs do not stop matching at every refresh.
    @Test func aRefreshToANewCopyKeepsTheLastKnownVersionUntilAVMOfItSaysItsOwn() throws {
        let config = try load("  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image) }, guest: macos } }")
        let vm = try #require(config.resolvedRunnerTypes.first?.vm)
        #expect(facts.routeVersion(vm, guest: .macos, detector: detector) == .unknown)

        try pull(Self.image, digest: "aaa")
        #expect(facts.routeVersion(vm, guest: .macos, detector: detector) == .unknown)
        try boot(oci(), macOS: "26.4")
        #expect(facts.routeVersion(vm, guest: .macos, detector: detector) == .known("macos-26"))
        #expect(facts.lastSystem(for: oci())?.macOS == "26.4")

        try pull(Self.image, digest: "bbb")
        #expect(facts.routeVersion(vm, guest: .macos, detector: detector) == .lastKnown("macos-26"))

        try boot(oci(), macOS: "27.1")
        #expect(facts.routeVersion(vm, guest: .macos, detector: detector) == .known("macos-27"))
        #expect(facts.routeVersion(vm, guest: .linux, detector: detector) == .known(nil))
    }

    // Each setting through the three moments of a moving tag: macOS 26 known, a background re-pull that brings a macOS 27
    // copy, and the first boot of that copy. The first VM of the new copy registers with its own version all along.
    @Test(arguments: [
        ("", [["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-26"], ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-26"], ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-27"]]),
        (", labels: { version: false }", [["self-hosted", "macOS", "ARM64", "sand", "macos-xcode"], ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode"], ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode"]]),
        (", labels: { remove: [macos-26] }", [["self-hosted", "macOS", "ARM64", "sand", "macos-xcode"], ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode"], ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-27"]]),
        (", labels: { name: false }", [["self-hosted", "macOS", "ARM64", "sand", "macos-26"], ["self-hosted", "macOS", "ARM64", "sand", "macos-26"], ["self-hosted", "macOS", "ARM64", "sand", "macos-27"]]),
    ])
    func aMovingTagUnderEachSetting(labels: String, moments: [[String]]) throws {
        let config = try load("  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image), refresh: 1d }, guest: macos }\(labels) }")
        let keeps = config.routes().first?.labels.keepsVersion == true
        let removes26 = labels.contains("macos-26")
        let old = ["self-hosted", "macos-26"]
        let new = ["self-hosted", "macos-27"]

        try pull(Self.image, digest: "aaa")
        try boot(oci(), macOS: "26.4")
        let before = context(config)
        #expect(routes(config).map(\.resolvedLabels) == [moments[0]])
        #expect(match(old, before) == (keeps && !removes26 ? .matched(routeIndex: 0, scope: Self.myOrg) : .unmatched(.noRouteWithLabels(old))))
        #expect(match(new, before) == .unmatched(.noRouteWithLabels(new)))

        try pull(Self.image, digest: "bbb")
        let repulled = context(config)
        #expect(routes(config).map(\.resolvedLabels) == [moments[1]])
        #expect(match(old, repulled) == (keeps && !removes26 ? .matched(routeIndex: 0, scope: Self.myOrg) : .unmatched(.noRouteWithLabels(old))))
        // A route whose labels remove the old version never carried it, so doctor does not say it does.
        #expect(match(new, repulled) == (keeps ? waiting(new, removes26 ? .version : .pulledAgain("macos-26")) : .unmatched(.noRouteWithLabels(new))))
        let firstVM = try #require(routes(config).first).labels.resolved(RunnerFacts(platform: "osx-arm64", system: "27.1"))
        #expect(firstVM == moments[2])

        try boot(oci(), macOS: "27.1")
        let booted = context(config)
        #expect(routes(config).map(\.resolvedLabels) == [moments[2]])
        #expect(match(old, booted) == .unmatched(.noRouteWithLabels(old)))
        #expect(match(new, booted) == (keeps ? .matched(routeIndex: 0, scope: Self.myOrg) : .unmatched(.noRouteWithLabels(new))))
    }

    // MARK: A job that waits for a version

    @Test func aJobThatAsksForAVersionSandHasNotReadWaitsOnlyWhenItCouldBeThatRoutes() throws {
        try local("golden")
        try local("box", os: "linux")
        let mac = context(try load("  - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }"))
        #expect(mac.routes[0].version == .unknown)
        #expect(match(["self-hosted", "macos-27"], mac) == waiting(["self-hosted", "macos-27"], .version, type: "mac", image: "golden"))
        #expect(match(["self-hosted", "macOS", "macos-15"], mac) == waiting(["self-hosted", "macOS", "macos-15"], .version, type: "mac", image: "golden"))
        // A job written for GitHub's own runners asks for nothing else of the route, and two versions cannot both be its.
        for labels in [["macos-27"], ["macos-15"], ["self-hosted", "macos-26", "macos-27"], ["self-hosted", "node-20"], ["self-hosted", "xcode-26"], ["self-hosted", "ubuntu-24.04"]] {
            #expect(match(labels, mac) == .unmatched(.noRouteWithLabels(labels)), "\(labels)")
        }
        for keys in [", labels: { version: false }", ", labels: { remove: [macos-27] }"] {
            let off = context(try load("  - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }\(keys) }"))
            #expect(match(["self-hosted", "macos-27"], off) == .unmatched(.noRouteWithLabels(["self-hosted", "macos-27"])), "\(keys)")
        }

        let box = context(try load("  - { name: box, vm: { source: { type: local, name: box }, guest: linux } }"))
        #expect(match(["self-hosted", "ubuntu-24.04"], box) == waiting(["self-hosted", "ubuntu-24.04"], .version, type: "box", image: "box"))
        for labels in [["self-hosted", "ubuntu-24.04-arm"], ["self-hosted", "macos-27"], ["self-hosted", "mylinux-1.0"]] {
            #expect(match(labels, box) == .unmatched(.noRouteWithLabels(labels)), "\(labels)")
        }
    }

    // The type's version: true outweighs its github entry's remove of macos-27, so a job for macos-27 waits for the
    // version as it would with neither.
    @Test func aJobWaitsForAVersionItsEntryRemovesWhenItsTypeSwitchesTheVersionOn() throws {
        try local("golden")
        let yaml = Self.config(["  - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, labels: { version: true } }"]) + "\n    labels: { remove: [macos-27] }"
        let config = try Config.load(path: writeTempFile(contents: yaml).path)
        let demand = context(config)
        #expect(demand.routes[0].version == .unknown)
        #expect(routes(config).map(\.waitsForVersion) == [true])
        #expect(match(["self-hosted", "macos-27"], demand) == waiting(["self-hosted", "macos-27"], .version, type: "mac", image: "golden"))
        #expect(try #require(routes(config).first).labels.resolved(RunnerFacts(platform: "osx-arm64", system: "27.1")) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "macos-27"])
    }

    // An image that is not pulled yet waits for its pull first, version and all.
    @Test func aJobThatAsksForTheOSAndAVersionOfAnImageNotPulledWaitsForThePull() throws {
        let config = try load("  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image) } } }")
        for labels in [["self-hosted", "macOS", "macos-27"], ["self-hosted", "macos-27"], ["self-hosted", "Linux", "ubuntu-24.04"]] {
            #expect(match(labels, context(config)) == waiting(labels, .guestThenVersion), "\(labels)")
        }
        #expect(match(["self-hosted", "macOS"], context(config)) == waiting(["self-hosted", "macOS"], .guest))
        let off = try load("  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image) } }, labels: { version: false } }")
        #expect(match(["self-hosted", "macOS", "macos-27"], context(off)) == .unmatched(.noRouteWithLabels(["self-hosted", "macOS", "macos-27"])))
    }

    // A route whose type is named like a version label is the one a job for that name waits for, before a route that
    // could carry the version once sand reads it.
    @Test func aJobWaitsFirstForTheRouteThatNeedsOnlyItsPull() throws {
        let config = try load(
            "  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image) } } }",
            "  - { name: macos-26, vm: { source: { type: oci, image: \(Self.linuxImage) } } }"
        )
        guard case .unmatched(.waitingForImage(_, let routes, _)) = match(["self-hosted", "macOS", "macos-26"], context(config)) else {
            Issue.record("the job does not wait")
            return
        }
        #expect(routes.map(\.typeName) == ["macos-26", "macos-xcode"])
        #expect(routes.map(\.kind) == [.guest, .guestThenVersion])
    }

    // A guest that names no system, such as a Linux without /etc/os-release, has no version label once its system check
    // ran, so nothing waits for one.
    @Test func aSystemCheckThatNamesNoSystemLeavesNothingToWaitFor() throws {
        try local("box", os: "linux")
        let config = try load("  - { name: box, vm: { source: { type: local, name: box }, guest: linux } }")
        let source = Config.VMSource(type: .local, image: nil, name: "box")
        #expect(match(["self-hosted", "ubuntu-24.04"], context(config)) == waiting(["self-hosted", "ubuntu-24.04"], .version, type: "box", image: "box"))

        try boot(source)

        #expect(context(config).routes[0].version == .known(nil))
        #expect(match(["self-hosted", "ubuntu-24.04"], context(config)) == .unmatched(.noRouteWithLabels(["self-hosted", "ubuntu-24.04"])))
        #expect(facts.lastSystem(for: source) == nil)
    }

    // A version never holds back a job that a route takes now, so it never moves a job between routes.
    @Test func aVersionNeverMovesAJobThatARouteTakesNow() throws {
        try local("golden")
        try local("other")
        try boot(Config.VMSource(type: .local, image: nil, name: "other"), macOS: "27.1")
        let config = try load(
            "  - { name: mac-a, vm: { source: { type: local, name: golden }, guest: macos } }",
            "  - { name: mac-b, vm: { source: { type: local, name: other }, guest: macos } }"
        )
        let demand = context(config)
        #expect(demand.routes.map(\.version) == [.unknown, .known("macos-27")])
        #expect(match(["self-hosted", "macos-27"], demand) == .matched(routeIndex: 1, scope: Self.myOrg))
        #expect(match(["self-hosted", "macOS"], demand) == .matched(routeIndex: 0, scope: Self.myOrg))
        #expect(demand.routes.map(\.preference) == DemandRoute.routes(config: config, entries: [0], guest: { $0.guestOverride }).map(\.preference))
    }

    // Before, only the type named macos-27 took a job for macos-27. Once the other type's image is known to run macOS 27
    // too, the job still goes to the type it names, and a job for the version alone goes by the usual order.
    @Test func aJobForATypeNamedLikeAVersionStaysWithThatType() throws {
        try local("golden")
        try boot(Config.VMSource(type: .local, image: nil, name: "golden"), macOS: "27.1")
        let config = try load(
            "  - { name: macos-xcode, vm: { source: { type: local, name: golden }, guest: macos } }",
            "  - { name: macos-27, vm: { source: { type: local, name: golden }, guest: macos } }"
        )
        let demand = context(config)
        #expect(demand.routes.map(\.labels) == [
            ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-27"], ["self-hosted", "macOS", "ARM64", "sand", "macos-27"],
        ])
        #expect(match(["self-hosted", "macos-27"], demand) == .matched(routeIndex: 1, scope: Self.myOrg))
        #expect(match(["self-hosted", "macOS"], demand) == .matched(routeIndex: 0, scope: Self.myOrg))
    }

    // For every fixture, a job gets the route it got before, whatever sand knows of the versions.
    @Test func everyFixtureGivesEachJobTheRouteItGotBefore() throws {
        let manager = FileManager.default
        let top = try manager.contentsOfDirectory(at: Self.fixtures, includingPropertiesForKeys: nil).filter { $0.pathExtension == "yml" }
        let moving = try manager.contentsOfDirectory(at: Self.fixtures.appendingPathComponent("moving-from-runners"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".new.yml") }
        var compared = 0
        for file in (top + moving).sorted(by: { $0.path < $1.path }) {
            guard let config = try? Config.load(path: file.path) else {
                continue
            }
            for entry in config.github.indices {
                let today = DemandRoute.routes(config: config, entries: [entry], guest: { $0.guestOverride })
                let readers: [(String, RouteVersion)] = [("known", .known("macos-27")), ("unknown", .unknown), ("last known", .lastKnown("macos-26"))]
                let server = config.github[entry]
                let listed = Set(server.repositories.map { $0.lowercased() })
                let named = ConfigValidator.unique(today.compactMap(\.runnerGroup))
                let groups = [runnerGroup(1, "Default", isDefault: true)] + named.enumerated().map { runnerGroup($0.offset + 2, $0.element) }
                let scopes: [(RunnerScope, String)] = server.organizations.map { (.organization($0.lowercased()), "\($0.lowercased())/fixture-app") }
                    + server.repositories.map { (.repository($0.lowercased()), $0.lowercased()) }
                for (scope, repository) in scopes {
                    func demand(_ routes: [DemandRoute]) -> DemandContext {
                        DemandContext(
                            routes: routes,
                            listedRepositories: listed,
                            repositories: [repository: repositoryInfo(repository, id: 10)],
                            groups: [JobRouting.owner(of: repository): OrganizationGroups(groups: groups, selectedRepositories: [:], unreadable: [:], visibleGroups: [:])]
                        )
                    }
                    let covering = JobRouting.routes(covering: scope, in: today)
                    var jobs = [["self-hosted"], ["self-hosted", "macOS", "ARM64"], ["self-hosted", "Linux", "ARM64"]]
                    jobs += covering.map(\.labels) + covering.flatMap { $0.labels.map { [$0] } }
                    for labels in jobs {
                        let job = queuedJob(labels, repository: repository)
                        let before = JobRouting.match(job, context: demand(today))
                        guard case .matched = before else {
                            continue
                        }
                        for (name, version) in readers {
                            let versioned = DemandRoute.routes(config: config, entries: [entry], guest: { $0.guestOverride }, version: { _, guest in
                                guest == .linux && version != .unknown ? .known("ubuntu-24.04") : version
                            })
                            #expect(JobRouting.match(job, context: demand(versioned)) == before, "\(file.lastPathComponent) github[\(entry)] \(scope) \(labels) \(name)")
                            compared += 1
                        }
                    }
                }
            }
        }
        #expect(compared > 100)
    }

    // MARK: What sand says

    @Test func doctorJobsSaysWhichImageAJobWaitsForAndWhatSandDoesAboutIt() {
        let work = ImageWaitRoute(index: 0, title: "macos-xcode on work (my-org)", typeName: "macos-xcode", image: Self.image, kind: .version)
        let dotcom = ImageWaitRoute(index: 1, title: "macos-xcode on dotcom (my-org)", typeName: "macos-xcode", image: Self.image, kind: .version)
        let box = ImageWaitRoute(index: 2, title: "box on work (my-org)", typeName: "box", image: Self.linuxImage, kind: .version)
        let labels = ["self-hosted", "macos-27"]
        let describe = { (routes: [ImageWaitRoute]) in DoctorJobs.describe(.waitingForImage(labels: labels, routes: routes)) }

        #expect(describe([work]) == "no route here has all of self-hosted, macos-27 yet: sand learns which system macos-xcode on work (my-org) runs when a VM of its image, ghcr.io/my-org/macos-xcode:latest, boots, or with a short system check boot once this Mac is not busy")
        #expect(describe([work, dotcom]) == "no route here has all of self-hosted, macos-27 yet: sand learns which system macos-xcode on work (my-org) and macos-xcode on dotcom (my-org) run when a VM of their image, ghcr.io/my-org/macos-xcode:latest, boots, or with a short system check boot once this Mac is not busy")
        #expect(describe([work, box]) == "no route here has all of self-hosted, macos-27 yet: sand learns which system macos-xcode on work (my-org) and box on work (my-org) run when a VM of each of their images, ghcr.io/my-org/macos-xcode:latest and ghcr.io/my-org/ubuntu-box:latest, boots, or with a short system check boot of each once this Mac is not busy")

        var again = work
        again.kind = .pulledAgain("macos-26")
        var otherAgain = box
        otherAgain.kind = .pulledAgain("ubuntu-22.04")
        #expect(describe([again]) == "no route here has all of self-hosted, macos-27 yet: macos-xcode on work (my-org) carries macos-26 from before its image, ghcr.io/my-org/macos-xcode:latest, was pulled again, and sand learns which system the new copy runs when a VM of it boots, or with a short system check boot once this Mac is not busy")
        #expect(describe([again, otherAgain]) == "no route here has all of self-hosted, macos-27 yet: macos-xcode on work (my-org) and box on work (my-org) carry macos-26 and ubuntu-22.04 from before their images, ghcr.io/my-org/macos-xcode:latest and ghcr.io/my-org/ubuntu-box:latest, were pulled again, and sand learns which system each new copy runs when a VM of it boots, or with a short system check boot once this Mac is not busy")

        var warmOnly = work
        warmOnly.onDemand = false
        #expect(describe([warmOnly]) == "no route here has all of self-hosted, macos-27 yet: sand learns which system macos-xcode on work (my-org) runs when a VM of its image, ghcr.io/my-org/macos-xcode:latest, boots")
        var warmAgain = again
        warmAgain.onDemand = false
        #expect(describe([warmAgain]) == "no route here has all of self-hosted, macos-27 yet: macos-xcode on work (my-org) carries macos-26 from before its image, ghcr.io/my-org/macos-xcode:latest, was pulled again, and sand learns which system the new copy runs when a VM of it boots")
        var boxWarm = box
        boxWarm.onDemand = false
        #expect(describe([work, boxWarm]) == "no route here has all of self-hosted, macos-27 yet: sand learns which system macos-xcode on work (my-org) and box on work (my-org) run when a VM of each of their images, ghcr.io/my-org/macos-xcode:latest and ghcr.io/my-org/ubuntu-box:latest, boots, or with a short system check boot once this Mac is not busy")

        var pullThenVersion = dotcom
        pullThenVersion.kind = .guestThenVersion
        #expect(describe([pullThenVersion]) == "no route here has all of self-hosted, macos-27 yet: sand learns whether macos-xcode on dotcom (my-org) runs macOS or Linux from its image, ghcr.io/my-org/macos-xcode:latest, which is not pulled yet. sand run pulls it before other images and logs why if a pull is refused, then reads which system it runs once a VM of it boots")

        var pull = dotcom
        pull.kind = .guest
        #expect(describe([pull, box]) == "no route here has all of self-hosted, macos-27 yet: sand learns whether macos-xcode on dotcom (my-org) runs macOS or Linux from its image, ghcr.io/my-org/macos-xcode:latest, which is not pulled yet. sand run pulls it before other images and logs why if a pull is refused; vm.guest on macos-xcode avoids the wait; sand learns which system box on work (my-org) runs when a VM of its image, ghcr.io/my-org/ubuntu-box:latest, boots, or with a short system check boot once this Mac is not busy")
    }

    @Test func theRouteTableShowsTheVersionOnceKnownAndSaysWhenItIsNot() throws {
        try local("golden")
        try local("other")
        try boot(Config.VMSource(type: .local, image: nil, name: "golden"), macOS: "27.1")
        try pull(Self.linuxImage, digest: "aaa", os: "linux")
        try boot(oci(Self.linuxImage), linux: "ubuntu 22.04")
        try pull(Self.linuxImage, digest: "bbb", os: "linux")
        let config = try load(
            "  - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }",
            "  - { name: unread, vm: { source: { type: local, name: other }, guest: macos } }",
            "  - { name: quiet, vm: { source: { type: local, name: other }, guest: macos }, labels: { version: false } }",
            "  - { name: box, vm: { source: { type: oci, image: \(Self.linuxImage) }, guest: linux }, maxRunners: 1 }"
        )

        let lines = RouteTable.lines(config, routes: routes(config))
        let text = lines.joined(separator: " ")

        #expect(lines.contains { $0.contains("labels self-hosted, macOS, ARM64, sand, mac, macos-27") })
        #expect(lines.contains { $0.contains("labels self-hosted, macOS, ARM64, sand, unread") && !$0.contains("macos-") })
        #expect(lines.contains { $0.contains("labels self-hosted, Linux, ARM64, sand, box, ubuntu-22.04") })
        #expect(text.contains("sand does not know yet which system the image of unread runs, so its labels leave out the version label, such as macos-27. sand run adds it once a VM of the image boots; a job that asks for it waits until then."))
        #expect(text.contains("ubuntu-22.04 on box is what its image ran before its last pull; sand reads the system of the new copy once a VM of it boots."))
        #expect(!text.contains("quiet runs"))
        #expect(RouteTable.lines(config, routes: config.routes()).joined(separator: " ").contains("sand does not know yet") == false)
    }

    // Known only once a VM of the image said its system: a type named like another version than its image runs, or an
    // added label of that shape, makes its runners carry both.
    @Test func aNameOrAnAddThatLooksLikeAnotherVersionIsWarnedOnceTheVersionIsKnown() throws {
        try local("golden")
        let type = { (name: String, keys: String) in try self.load("  - { name: \(name), vm: { source: { type: local, name: golden }, guest: macos }\(keys) }") }
        let issues = { (config: Config) in ConfigValidator.versionLookalikeIssues(config, only: [], detector: self.detector, facts: self.facts).map(\.message) }
        #expect(issues(try type("macos-26", "")).isEmpty)

        try boot(Config.VMSource(type: .local, image: nil, name: "golden"), macOS: "27.1")
        #expect(issues(try type("macos-26", "")) == [
            "runnerType macos-26: its name looks like a version label, but its image runs macOS 27, so its runners carry both macos-26 and macos-27; rename the type, or switch one off with labels: { name: false } or labels: { version: false }.",
        ])
        #expect(issues(try type("mac", ", labels: { add: [macos-26] }")) == [
            "runnerType mac: its labels add macos-26, which looks like a version label, but its image runs macOS 27, so its runners carry both macos-26 and macos-27; take macos-26 out of labels.add, or switch the version label off with labels: { version: false }.",
        ])
        for (name, keys) in [("macos-27", ""), ("macos-26", ", labels: { name: false }"), ("macos-26", ", labels: { version: false }"), ("macos-26", ", labels: { remove: [macos-27] }"), ("macos-xcode", "")] {
            #expect(issues(try type(name, keys)).isEmpty, "\(name)\(keys)")
        }
        let file = try writeTempFile(contents: "host: { memory: unlimited }\n" + Self.config(["  - { name: macos-26, vm: { source: { type: local, name: golden }, guest: macos } }"])).path
        let validate = try Validate.parse(["--host-memory-gb", "16", "--host-cores", "8"])
            .issues(try Config.load(path: file), path: file, detector: detector, diskReading: FakeDiskReading(freeBytes: 1 << 40), stateDirectory: state)
        #expect(validate.contains { $0.message.hasPrefix("runnerType macos-26: its name looks like a version label") && $0.severity == .warning })
    }

    // A version label is carried once sand reads a system, so removing one is never warned as removing nothing.
    @Test func aRemoveOfAVersionLabelIsNotWarnedAsRemovingNothing() throws {
        let config = try load("  - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, labels: { remove: [macos-26, ubuntu-24.04, macos-xcod] } }")
        #expect(ConfigValidator().validate(config).map(\.message).filter { $0.contains("removes nothing") } == [
            "runnerType mac: labels.remove: 'macos-xcod' is not a label that sand or this config gives any runner, so it removes nothing.",
        ])
    }

    // MARK: The system check boot

    @Test func onlyServedImagesWhoseVersionIsNotReadNeedASystemCheckBoot() throws {
        try local("golden")
        try local("other")
        try boot(Config.VMSource(type: .local, image: nil, name: "golden"), macOS: "27.1")
        let config = try load(
            "  - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }",
            "  - { name: unread, vm: { source: { type: local, name: other }, guest: macos } }",
            "  - { name: quiet, vm: { source: { type: local, name: other }, guest: macos }, labels: { version: false } }"
        )
        let unknown = { (only: [String]) in
            ToolCacheBuilds.unknownVersions(config: config, only: only, guest: { $0.guestOverride }, facts: self.facts, detector: self.detector).map(\.resolvedSource)
        }
        #expect(unknown([]) == ["other"])
        #expect(unknown(["quiet"]).isEmpty)
        #expect(ToolCacheBuilds.unknownVersions(config: config, only: [], guest: { $0.guestOverride }, facts: nil, detector: detector).isEmpty)
    }
}
