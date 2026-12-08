import Foundation
import Testing
@testable import sand

// A route's OS label is its guest's, from vm.guest or from Tart's configuration for the image. It waits only while an
// OCI image without vm.guest is not pulled; any other guest sand cannot tell counts as macOS, as before.
@Suite(.removesTemporaryFolders)
struct OSLabelTests {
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
    private let detector: GuestOSDetector

    init() throws {
        tart = try TemporaryFolders.make("tart")
        detector = GuestOSDetector(tartHome: tart)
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

    // What a pull leaves on the Mac: Tart's config.json for the image.
    private func pull(_ image: String, _ contents: String) throws {
        let folder = GuestOSDetector.ociCachePath(image)!.reduce(tart.appendingPathComponent("cache/OCIs")) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try contents.writeUnsynced(to: folder.appendingPathComponent("config.json"), atomically: true)
    }

    private func context(_ config: Config, groups: [String: OrganizationGroups] = groups) -> DemandContext {
        let detector = detector
        return DemandContext(
            routes: DemandRoute.routes(config: config, entries: [0], guest: { detector.guest(for: $0) }, notPulled: { detector.notPulled($0) }),
            listedRepositories: [],
            repositories: ["my-org/app": repositoryInfo("my-org/app", id: 10)],
            groups: groups
        )
    }

    // What the demand client does at each read of the queue.
    private func refreshed(_ context: DemandContext) -> DemandContext {
        let detector = detector
        return DemandContext(
            routes: context.routes.map { $0.refreshed(guest: { detector.guest(for: $0) }, notPulled: { detector.notPulled($0) }) },
            listedRepositories: context.listedRepositories,
            repositories: context.repositories,
            groups: context.groups
        )
    }

    private func match(_ labels: [String], _ context: DemandContext) -> RouteMatch {
        JobRouting.match(queuedJob(labels, repository: "my-org/app"), context: context)
    }

    private func waiting(_ labels: [String], held: RunnerScope? = nil, _ routes: (index: Int, type: String, image: String)...) -> RouteMatch {
        .unmatched(.waitingForImage(
            labels: labels,
            routes: routes.map { ImageWaitRoute(index: $0.index, title: "\($0.type) on work (my-org)", typeName: $0.type, image: $0.image) },
            held: held
        ))
    }

    // MARK: Which cases wait

    @Test func onlyAnOCIImageThatIsNotPulledWaitsForItsPull() throws {
        let config = try load(
            "  - { name: oci, vm: { source: { type: oci, image: \(Self.image) } } }",
            "  - { name: local, vm: { source: { type: local, name: golden } } }",
            "  - { name: stated, vm: { source: { type: oci, image: ghcr.io/my-org/stated:latest }, guest: linux } }"
        )
        let vms = config.resolvedRunnerTypes.compactMap(\.vm)
        #expect(vms.map(detector.notPulled) == [true, false, true])
        #expect(config.routes(guest: detector.guest(for:), notPulled: detector.notPulled).map(\.waitsForPull) == [true, false, false])
        #expect(config.routes().map(\.waitsForPull) == [false, false, false])

        try pull(Self.image, #"{"os":"darwin"}"#)
        #expect(!detector.notPulled(vms[0]))
        let unresolved = try load("  - { name: odd, vm: { source: { type: oci, image: noslash } } }")
        #expect(unresolved.resolvedRunnerTypes.compactMap(\.vm).map(detector.notPulled) == [false])
    }

    // MARK: A queued job and the pull

    @Test func aMacOSJobWaitsForTheOnlyRoutesPullThenMatches() throws {
        let config = try load("  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image) } } }")
        let job = ["self-hosted", "macOS", "ARM64"]
        let before = context(config)
        #expect(before.routes[0].labels == ["self-hosted", "ARM64", "sand", "macos-xcode"])
        #expect(match(job, before) == waiting(job, (0, "macos-xcode", Self.image)))
        #expect(match(["self-hosted", "macos-xcode"], before) == .matched(routeIndex: 0, scope: Self.myOrg))

        try pull(Self.image, #"{"os":"darwin"}"#)
        let after = refreshed(before)
        #expect(after.routes[0].labels == ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode"])
        #expect(after.routes[0].oncePulled.isEmpty)
        #expect(after.routes[0].preference == before.routes[0].preference)
        #expect(match(job, after) == .matched(routeIndex: 0, scope: Self.myOrg))
    }

    @Test func aLinuxImageWithoutVMGuestIsNeverGivenAMacOSJob() throws {
        let config = try load("  - { name: box, vm: { source: { type: oci, image: \(Self.linuxImage) } } }")
        let before = context(config)
        #expect(match(["self-hosted", "macOS"], before) == waiting(["self-hosted", "macOS"], (0, "box", Self.linuxImage)))
        #expect(match(["self-hosted", "Linux"], before) == waiting(["self-hosted", "Linux"], (0, "box", Self.linuxImage)))

        try pull(Self.linuxImage, #"{"os":"linux"}"#)
        let after = refreshed(before)
        #expect(after.routes[0].labels == ["self-hosted", "Linux", "ARM64", "sand", "box"])
        #expect(match(["self-hosted", "macOS"], after) == .unmatched(.noRouteWithLabels(["self-hosted", "macOS"])))
        #expect(match(["self-hosted", "Linux"], after) == .matched(routeIndex: 0, scope: Self.myOrg))
    }

    @Test func aJobThatAsksForALabelTheRouteRemovesDoesNotWait() throws {
        let config = try load("  - { name: box, vm: { source: { type: oci, image: \(Self.linuxImage) } }, labels: { remove: [macOS, Linux] } }")
        #expect(match(["self-hosted", "macOS"], context(config)) == .unmatched(.noRouteWithLabels(["self-hosted", "macOS"])))
    }

    @Test func theDemandClientWorksTheLabelsOutAgainAtEachPoll() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7, labels: ["self-hosted", "macOS", "ARM64"])])
        let detector = detector
        let client = try GitHubDemandClient(
            config: fixture.config,
            entries: [0],
            session: fixture.session,
            auth: MockAuth(),
            guest: { detector.guest(for: $0) },
            notPulled: { detector.notPulled($0) },
            credentials: fixture.credentials,
            holds: fixture.holds,
            clock: fixture.manual.clock
        )
        let image = "ghcr.io/cirruslabs/macos-27-xcode:latest"

        let first = await client.poll()
        #expect(first.jobs.first?.match == .unmatched(.waitingForImage(
            labels: ["self-hosted", "macOS", "ARM64"],
            routes: [ImageWaitRoute(index: 0, title: "macos-27 on work (ios)", typeName: "macos-27", image: image)]
        )))

        try pull(image, #"{"os":"darwin"}"#)
        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(second.jobs.first?.match == .matched(routeIndex: 0, scope: .organization("ios")))
    }

    @Test func doctorJobsSaysWhichImageAJobWaitsForAndHowToAvoidTheWait() {
        let work = ImageWaitRoute(index: 0, title: "macos-xcode on work (my-org)", typeName: "macos-xcode", image: Self.image)
        let dotcom = ImageWaitRoute(index: 1, title: "macos-xcode on dotcom (my-org)", typeName: "macos-xcode", image: Self.image)
        let big = ImageWaitRoute(index: 2, title: "macos-big on work (my-org)", typeName: "macos-big", image: "ghcr.io/my-org/macos-big:latest")
        let labels = ["self-hosted", "macOS"]

        #expect(DoctorJobs.describe(.waitingForImage(labels: labels, routes: [work])) == "no route here has all of self-hosted, macOS yet: sand learns whether macos-xcode on work (my-org) runs macOS or Linux from its image, ghcr.io/my-org/macos-xcode:latest, which is not pulled yet. sand run pulls it before other images and logs why if a pull is refused; vm.guest on macos-xcode avoids the wait")
        #expect(DoctorJobs.describe(.waitingForImage(labels: labels, routes: [work, dotcom])) == "no route here has all of self-hosted, macOS yet: sand learns whether macos-xcode on work (my-org) and macos-xcode on dotcom (my-org) run macOS or Linux from their image, ghcr.io/my-org/macos-xcode:latest, which is not pulled yet. sand run pulls it before other images and logs why if a pull is refused; vm.guest on macos-xcode avoids the wait")
        #expect(DoctorJobs.describe(.waitingForImage(labels: labels, routes: [work, big])) == "no route here has all of self-hosted, macOS yet: sand learns whether macos-xcode on work (my-org) and macos-big on work (my-org) run macOS or Linux from their images, ghcr.io/my-org/macos-xcode:latest and ghcr.io/my-org/macos-big:latest, which are not pulled yet. sand run pulls them before other images and logs why if a pull is refused; vm.guest on macos-xcode and macos-big avoids the wait")
        #expect(DoctorJobs.describe(.waitingForImage(labels: labels, routes: [work], held: Self.myOrg)) == "macos-xcode on work (my-org) comes first for this job, and sand learns whether it runs macOS or Linux from its image, ghcr.io/my-org/macos-xcode:latest, which is not pulled yet. sand run pulls it before other images and logs why if a pull is refused; vm.guest on macos-xcode avoids the wait")
        #expect(DoctorJobs.describe(.waitingForImage(labels: labels, routes: [work, big], held: Self.myOrg)) == "macos-xcode on work (my-org) and macos-big on work (my-org) come first for this job, and sand learns whether they run macOS or Linux from their images, ghcr.io/my-org/macos-xcode:latest and ghcr.io/my-org/macos-big:latest, which are not pulled yet. sand run pulls them before other images and logs why if a pull is refused; vm.guest on macos-xcode and macos-big avoids the wait")
    }

    // MARK: Guests sand cannot read keep macOS

    @Test func aLocalVMOrAnImageWhoseConfigurationCannotBeReadKeepsMacOSAndValidateAsksForVMGuest() throws {
        try pull(Self.image, "not json")
        try pull(Self.linuxImage, #"{"os":"windows"}"#)
        let config = try load(
            "  - { name: golden, vm: { source: { type: local, name: golden } } }",
            "  - { name: unreadable, vm: { source: { type: oci, image: \(Self.image) } } }",
            "  - { name: other-os, vm: { source: { type: oci, image: \(Self.linuxImage) } } }",
            "  - { name: fresh, vm: { source: { type: oci, image: ghcr.io/my-org/fresh:latest } } }"
        )
        let routes = config.routes(guest: detector.guest(for:), notPulled: detector.notPulled)
        #expect(routes.allSatisfy { $0.guest == nil })
        #expect(routes.map(\.waitsForPull) == [false, false, false, true])
        #expect(routes.map { $0.resolvedLabels.contains("macOS") } == [true, true, true, false])
        #expect(match(["self-hosted", "macOS"], context(config)) == .matched(routeIndex: 0, scope: Self.myOrg))

        let warnings = [
            "runnerType golden: sand cannot read the guest of golden from Tart's configuration, so it counts as macOS; set vm.guest to be sure.",
            "runnerType unreadable: sand cannot read the guest of ghcr.io/my-org/macos-xcode:latest from Tart's configuration, so it counts as macOS; set vm.guest to be sure.",
            "runnerType other-os: sand cannot read the guest of ghcr.io/my-org/ubuntu-box:latest from Tart's configuration, so it counts as macOS; set vm.guest to be sure.",
        ]
        #expect(ConfigValidator.unreadGuestIssues(config, only: [], detector: detector) == warnings.map { .init(severity: .warning, message: $0) })
        #expect(ConfigValidator.unreadGuestIssues(config, only: ["fresh"], detector: detector).isEmpty)
        let file = try writeTempFile(contents: "host: { memory: unlimited }\n" + Self.config([
            "  - { name: golden, vm: { source: { type: local, name: golden } } }",
        ])).path
        let validate = try Validate.parse(["--host-memory-gb", "16", "--host-cores", "8"])
            .issues(try Config.load(path: file), path: file, detector: detector, diskReading: FakeDiskReading(freeBytes: 1 << 40))
        #expect(validate.contains(.init(severity: .warning, message: warnings[0])))
    }

    @Test func anImageWaitingForItsPullStillCountsAsMacOSForTheTwoMacOSVMs() throws {
        let config = try load("  - { name: macos-xcode, vm: { source: { type: oci, image: \(Self.image) } }, warm: 3 }")
        let route = try #require(config.routes(guest: detector.guest(for:), notPulled: detector.notPulled).first)
        #expect(route.waitsForPull && route.guest == nil)
        #expect(RunnerRoute.platform(route.guest) == "osx-arm64")
        #expect(ConfigValidator(detector: detector).validateMacOSGuests(config).first?.message.hasPrefix("warm VMs that may boot macOS (macos-xcode on work (my-org)) add up to 3") == true)
    }

    // MARK: Which route a job gets

    // Before the pull, the route that took a job when its unknown guest counted as macOS still comes first, and a job it
    // never took goes where it went.
    @Test func aRouteWaitingForItsPullKeepsTheJobsItTookBefore() throws {
        let macA = "  - { name: mac-a, vm: { source: { type: oci, image: \(Self.image) } } }"
        let macB = "  - { name: mac-b, vm: { source: { type: local, name: golden }, guest: macos } }"
        let box = "  - { name: box, vm: { source: { type: local, name: other }, guest: linux } }"

        let bFirst = try load(macB, macA, box)
        #expect(match(["self-hosted", "macOS"], context(bFirst)) == .matched(routeIndex: 0, scope: Self.myOrg))

        let config = try load(macA, macB, box)
        let before = context(config)
        #expect(match(["self-hosted", "macOS"], before) == waiting(["self-hosted", "macOS"], held: Self.myOrg, (0, "mac-a", Self.image)))
        #expect(match(["self-hosted", "mac-b"], before) == .matched(routeIndex: 1, scope: Self.myOrg))
        #expect(match(["self-hosted", "Linux"], before) == .matched(routeIndex: 2, scope: Self.myOrg))

        try pull(Self.image, #"{"os":"darwin"}"#)
        #expect(match(["self-hosted", "macOS"], refreshed(before)) == .matched(routeIndex: 0, scope: Self.myOrg))
    }

    // The route a job would take now is the first whose runner group takes it, and a waited route counts only when its
    // group takes the job too: the same route the job got when an unknown guest counted as macOS.
    @Test func aJobWaitsOnlyForARouteItsRunnerGroupTakesAheadOfTheRouteThatTakesItNow() throws {
        let closed = "  - { name: closed, vm: { source: { type: local, name: golden }, guest: macos }, runnerGroup: closed }"
        let macA = "  - { name: mac-a, vm: { source: { type: oci, image: \(Self.image) } } }"
        let closedA = "  - { name: mac-a, vm: { source: { type: oci, image: \(Self.image) } }, runnerGroup: closed }"
        let macC = "  - { name: mac-c, vm: { source: { type: local, name: other }, guest: macos } }"
        let groups = ["my-org": OrganizationGroups(
            groups: [runnerGroup(1, "Default", isDefault: true), runnerGroup(2, "closed", visibility: "selected")],
            selectedRepositories: [2: []], unreadable: [:], visibleGroups: [:]
        )]
        let job = ["self-hosted", "macOS"]

        let behindADeniedRoute = context(try load(closed, macA, macC), groups: groups)
        #expect(match(job, behindADeniedRoute) == waiting(job, held: Self.myOrg, (1, "mac-a", Self.image)))
        let denied = context(try load(closedA, macC), groups: groups)
        #expect(match(job, denied) == .matched(routeIndex: 1, scope: Self.myOrg))
        #expect(match(job, context(try load(closedA), groups: groups)) == .unmatched(.noRouteWithLabels(job)))
    }

    @Test func eachPollReadsAnImageOnceForEveryRouteThatSharesIt() throws {
        let config = try load(
            "  - { name: one, vm: { source: { type: oci, image: \(Self.image) } } }",
            "  - { name: two, vm: { source: { type: oci, image: \(Self.image) } } }",
            "  - { name: three, vm: { source: { type: oci, image: \(Self.image) }, guest: linux } }"
        )
        let routes = DemandRoute.routes(config: config, entries: [0], guest: { $0.guestOverride })
        var guests: [String] = []
        var pulls: [String] = []
        let refreshed = GitHubDemandClient.refreshed(
            routes,
            guest: { guests.append($0.source.resolvedSource); return nil },
            notPulled: { pulls.append($0.source.resolvedSource); return true }
        )
        #expect(guests == [Self.image])
        #expect(pulls == [Self.image])
        #expect(refreshed.map { $0.labels.contains("macOS") || $0.labels.contains("Linux") } == [false, false, true])
    }

    // Preference used to count every label; it now counts those the config decides, leaving out the OS label. For each
    // fixture, every job that fits several routes gets the route it got before, and before any pull it gets that route
    // or waits for that route's image first.
    @Test func everyFixtureGivesEachJobTheRouteItGotBefore() throws {
        let manager = FileManager.default
        let top = try manager.contentsOfDirectory(at: Self.fixtures, includingPropertiesForKeys: nil).filter { $0.pathExtension == "yml" }
        let moving = try manager.contentsOfDirectory(at: Self.fixtures.appendingPathComponent("moving-from-runners"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".new.yml") }
        var several = 0
        for file in (top + moving).sorted(by: { $0.path < $1.path }) {
            guard let config = try? Config.load(path: file.path) else {
                continue
            }
            for entry in config.github.indices {
                let today = DemandRoute.routes(config: config, entries: [entry], guest: { $0.guestOverride })
                let unpulled = DemandRoute.routes(config: config, entries: [entry], guest: { $0.guestOverride }, notPulled: { _ in true })
                let server = config.github[entry]
                let listed = Set(server.repositories.map { $0.lowercased() })
                let named = ConfigValidator.unique(today.compactMap(\.runnerGroup))
                let groups = [runnerGroup(1, "Default", isDefault: true)] + named.enumerated().map { runnerGroup($0.offset + 2, $0.element) }
                let organizations: [(RunnerScope, String)] = server.organizations.map { (.organization($0.lowercased()), "\($0.lowercased())/fixture-app") }
                let repositories: [(RunnerScope, String)] = server.repositories.map { (.repository($0.lowercased()), $0.lowercased()) }
                let scopes = organizations + repositories
                for (scope, repository) in scopes {
                    let covering = JobRouting.routes(covering: scope, in: today)
                    var jobs = [["self-hosted"], ["self-hosted", "macOS", "ARM64"], ["self-hosted", "Linux", "ARM64"]]
                    jobs += covering.map(\.labels) + covering.flatMap { $0.labels.map { [$0] } }
                    for labels in jobs {
                        let job = queuedJob(labels, repository: repository)
                        let candidates = covering.filter { JobRouting.hasEveryLabel(of: job, route: $0) }
                        guard let before = candidates.min(by: { ($0.labels.count, $0.typeIndex, $0.onDemand ? 0 : 1, $0.index) < ($1.labels.count, $1.typeIndex, $1.onDemand ? 0 : 1, $1.index) }) else {
                            continue
                        }
                        if candidates.count > 1 {
                            several += 1
                        }
                        func demand(_ routes: [DemandRoute]) -> DemandContext {
                            DemandContext(
                                routes: routes,
                                listedRepositories: listed,
                                repositories: [repository: repositoryInfo(repository, id: 10)],
                                groups: [JobRouting.owner(of: repository): OrganizationGroups(groups: groups, selectedRepositories: [:], unreadable: [:], visibleGroups: [:])]
                            )
                        }
                        let place = "\(file.lastPathComponent) github[\(entry)] \(scope) \(labels)"
                        #expect(JobRouting.match(job, context: demand(today)) == .matched(routeIndex: before.index, scope: scope), "\(place)")
                        switch JobRouting.match(job, context: demand(unpulled)) {
                        case .matched(let index, _):
                            #expect(index == before.index, "\(place)")
                        case .unmatched(.waitingForImage(_, let routes, _)):
                            #expect(routes.first?.index == before.index, "\(place)")
                        case .unmatched(let reason):
                            Issue.record("\(place): \(reason)")
                        }
                    }
                }
            }
        }
        #expect(several > 20)
    }
}
