import Foundation
import Testing
@testable import sand

func queuedJob(_ labels: [String], repository: String = "ios/app", id: Int = 456) -> QueuedJob {
    QueuedJob(
        id: id,
        runId: 7,
        runAttempt: 1,
        repository: repository,
        name: "build",
        workflowName: "CI",
        labels: labels,
        runnerGroupId: nil,
        runnerGroupName: nil,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        htmlUrl: nil
    )
}

func demandRoute(
    index: Int,
    typeIndex: Int = 0,
    entry: Int = 0,
    onDemand: Bool = true,
    labels: [String],
    organizations: Set<String> = ["ios"],
    repositories: Set<String> = [],
    runnerGroup: String? = nil
) -> DemandRoute {
    DemandRoute(
        index: index,
        typeIndex: typeIndex,
        onDemand: onDemand,
        entry: entry,
        title: "route \(index)",
        labels: labels,
        organizations: organizations,
        repositories: repositories,
        runnerGroup: runnerGroup,
        preference: labels.count
    )
}

func runnerGroup(
    _ id: Int,
    _ name: String,
    visibility: String = "all",
    isDefault: Bool = false,
    inherited: Bool = false,
    allowsPublicRepositories: Bool = true,
    restrictedToWorkflows: Bool = false
) -> RunnerGroupInfo {
    RunnerGroupInfo(
        id: id,
        name: name,
        visibility: visibility,
        isDefault: isDefault,
        inherited: inherited,
        allowsPublicRepositories: allowsPublicRepositories,
        restrictedToWorkflows: restrictedToWorkflows,
        selectedWorkflows: []
    )
}

func repositoryInfo(_ fullName: String, id: Int, isPrivate: Bool = true) -> RepositoryInfo {
    let parts = fullName.split(separator: "/").map(String.init)
    return RepositoryInfo(id: id, name: parts[1], fullName: fullName, owner: parts[0], isPrivate: isPrivate, archived: false)
}

@Suite(.removesTemporaryFolders)
struct JobRoutingTests {
    private static let openDefaultGroup = OrganizationGroups(
        groups: [runnerGroup(1, "Default", isDefault: true)],
        selectedRepositories: [:],
        unreadable: [:],
        visibleGroups: [:]
    )

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml).path)
    }

    private func makeContext(config: Config, entries: [Int], guest: (Config.VM) -> GuestOS? = { $0.guestOverride }, repositories: [RepositoryInfo]) -> DemandContext {
        let routes = DemandRoute.routes(config: config, entries: entries, guest: guest)
        let organizations = Set(routes.flatMap(\.organizations))
        return DemandContext(
            routes: routes,
            listedRepositories: Set(entries.flatMap { config.github[$0].repositories.map { $0.lowercased() } }),
            repositories: Dictionary(uniqueKeysWithValues: repositories.map { ($0.fullName.lowercased(), $0) }),
            groups: Dictionary(uniqueKeysWithValues: organizations.map { ($0, Self.openDefaultGroup) })
        )
    }

    private func makeContext(routes: [DemandRoute], listed: Set<String> = []) -> DemandContext {
        DemandContext(
            routes: routes,
            listedRepositories: listed,
            repositories: ["ios/app": repositoryInfo("ios/app", id: 10)],
            groups: ["ios": Self.openDefaultGroup]
        )
    }

    private let twoTypes = """
    runnerTypes:
      - name: macos-27
        vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
      - name: ubuntu
        vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest } }
    github:
      - name: work
        serverUrl: https://example.ghe.com
        appId: 42
        privateKeyPath: /tmp/work.pem
        organizations: [iOS]
        repositories: [iOS/Tool]
    """

    @Test func labelsMatchIgnoringCase() throws {
        let config = try load(twoTypes)
        let context = makeContext(config: config, entries: [0], repositories: [repositoryInfo("ios/app", id: 10)])
        let macRoute = try #require(context.routes.first)
        #expect(macRoute.labels == ["self-hosted", "macOS", "ARM64", "sand", "macos-27"])
        #expect(macRoute.organizations == ["ios"])
        #expect(macRoute.repositories == ["ios/tool"])
        #expect(JobRouting.match(queuedJob(["Self-Hosted", "MACOS-27"]), context: context) == .matched(routeIndex: macRoute.index, scope: .organization("ios")))
    }

    @Test func theDetectedGuestGivesTheOSLabel() throws {
        let config = try load(twoTypes)
        let detected: (Config.VM) -> GuestOS? = { $0.source.image?.contains("ubuntu") == true ? .linux : $0.guestOverride }
        let linuxJob = queuedJob(["self-hosted", "linux"])

        let undetected = makeContext(config: config, entries: [0], repositories: [repositoryInfo("ios/app", id: 10)])
        #expect(JobRouting.match(linuxJob, context: undetected) == .unmatched(.noRouteWithLabels(["self-hosted", "linux"])))

        let withDetection = makeContext(config: config, entries: [0], guest: detected, repositories: [repositoryInfo("ios/app", id: 10)])
        let ubuntu = try #require(withDetection.routes.first { $0.typeIndex == 1 })
        #expect(JobRouting.match(linuxJob, context: withDetection) == .matched(routeIndex: ubuntu.index, scope: .organization("ios")))
    }

    @Test func fewestLabelsThenTypeOrderThenRouteOrderWins() {
        let job = queuedJob(["self-hosted", "macos"])
        let large = demandRoute(index: 0, typeIndex: 0, labels: ["self-hosted", "macOS", "ARM64", "sand", "big", "xcode"])
        let small = demandRoute(index: 1, typeIndex: 1, labels: ["self-hosted", "macOS", "ARM64", "sand", "small"])
        #expect(JobRouting.match(job, context: makeContext(routes: [large, small])) == .matched(routeIndex: 1, scope: .organization("ios")))

        let laterType = demandRoute(index: 0, typeIndex: 2, labels: ["self-hosted", "macOS", "ARM64", "sand", "a"])
        let earlierType = demandRoute(index: 1, typeIndex: 1, labels: ["self-hosted", "macOS", "ARM64", "sand", "b"])
        #expect(JobRouting.match(job, context: makeContext(routes: [laterType, earlierType])) == .matched(routeIndex: 1, scope: .organization("ios")))

        let second = demandRoute(index: 3, typeIndex: 1, entry: 1, labels: ["self-hosted", "macOS", "ARM64", "sand", "b"])
        let first = demandRoute(index: 2, typeIndex: 1, entry: 0, labels: ["self-hosted", "macOS", "ARM64", "sand", "b"])
        #expect(JobRouting.match(job, context: makeContext(routes: [second, first])) == .matched(routeIndex: 2, scope: .organization("ios")))
    }

    @Test(arguments: [false, true])
    func aJobGoesToTheRouteThatBootsOnDemandWhenAnotherEntryKeepsTheSameTypeWarm(warmFirst: Bool) throws {
        let warm = """
          - name: warm-token
            appId: 42
            privateKeyPath: /tmp/work.pem
            organizations: [ios]
            registration: token
            overrides: [{ runnerType: mac, warm: 1 }]

        """
        let onDemand = """
          - { name: on-demand, appId: 42, privateKeyPath: /tmp/work.pem, organizations: [ios] }

        """
        let config = try load("""
        runnerTypes:
          - { name: mac, maxRunners: 2, vm: { source: { type: local, name: golden }, guest: macos } }
        github:

        """ + (warmFirst ? warm + onDemand : onDemand + warm))
        let context = makeContext(config: config, entries: [0, 1], repositories: [repositoryInfo("ios/app", id: 10)])
        let booting = try #require(context.routes.first { $0.onDemand })
        let kept = try #require(context.routes.first { !$0.onDemand })
        #expect(booting.labels == kept.labels)

        let job = queuedJob(["self-hosted", "macOS"])
        #expect(JobRouting.match(job, context: context) == .matched(routeIndex: booting.index, scope: .organization("ios")))
        #expect(JobRouting.servingRoutes(job, context: context) == [booting.index, kept.index])
    }

    @Test func aJobWithoutLabelsOrWithOtherLabelsIsNotMatched() {
        let context = makeContext(routes: [demandRoute(index: 0, labels: ["self-hosted", "macOS", "ARM64", "sand"])])
        #expect(JobRouting.match(queuedJob([]), context: context) == .unmatched(.noLabels))
        #expect(JobRouting.match(queuedJob(["ubuntu-latest"]), context: context) == .unmatched(.noRouteWithLabels(["ubuntu-latest"])))
    }

    @Test func aListedRepositoryGetsRepositoryScopeAndSkipsTheGroupCheck() throws {
        let config = try load(twoTypes)
        let read = makeContext(config: config, entries: [0], repositories: [repositoryInfo("ios/app", id: 10), repositoryInfo("iOS/Tool", id: 11)])
        let context = DemandContext(routes: read.routes, listedRepositories: read.listedRepositories, repositories: read.repositories, groups: [:])
        let mac = try #require(context.routes.first)

        #expect(JobRouting.scope(repository: "iOS/Tool", context: context) == .repository("ios/tool"))
        #expect(JobRouting.match(queuedJob(["self-hosted", "macos-27"], repository: "iOS/Tool"), context: context) == .matched(routeIndex: mac.index, scope: .repository("ios/tool")))

        #expect(JobRouting.scope(repository: "iOS/app", context: context) == .organization("ios"))
        guard case .unmatched(.groupUnknown) = JobRouting.match(queuedJob(["self-hosted", "macos-27"], repository: "iOS/app"), context: context) else {
            Issue.record("an organization job without groups read should be unmatched")
            return
        }
    }

    @Test func aRepositoryListedByOneEntryGetsRepositoryScopeAcrossEntries() throws {
        let config = try load("""
        runnerTypes:
          - name: macos-27
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
        github:
          - name: work
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: /tmp/work.pem
            organizations: [ios]
          - name: work-tools
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: /tmp/work.pem
            repositories: [ios/tool]
            extraLabels: [tools]
        """)
        let context = makeContext(config: config, entries: [0, 1], repositories: [repositoryInfo("ios/tool", id: 11)])
        let match = JobRouting.match(queuedJob(["self-hosted", "macos-27"], repository: "ios/tool"), context: context)
        guard case let .matched(routeIndex, scope) = match else {
            Issue.record("expected a match, got \(match)")
            return
        }
        #expect(scope == .repository("ios/tool"))
        #expect(context.routes.first { $0.index == routeIndex }?.entry == 1)
    }

    @Test func anInheritedGroupWhoseVisibilityReadFailedSaysWhy() {
        let route = demandRoute(index: 0, labels: ["self-hosted", "macOS", "ARM64", "sand"], runnerGroup: "enterprise-macs")
        var context = DemandContext(
            routes: [route],
            listedRepositories: [],
            repositories: ["ios/app": repositoryInfo("ios/app", id: 10)],
            groups: ["ios": OrganizationGroups(groups: [runnerGroup(5, "enterprise-macs", inherited: true)], selectedRepositories: [:], unreadable: [:], visibleGroups: [:])]
        )
        let job = queuedJob(["self-hosted"])
        #expect(JobRouting.match(job, context: context) == .unmatched(.groupUnknown(group: "enterprise-macs", reason: "runner group enterprise-macs has not been checked for ios/app")))

        context.visibilityFailures = ["ios/app": "no answer: timed out"]
        #expect(JobRouting.match(job, context: context) == .unmatched(.groupUnknown(group: "enterprise-macs", reason: "runner group enterprise-macs could not be checked for ios/app: no answer: timed out")))
    }

    @Test func servingRoutesLeaveOutARouteWhoseGroupDeniesTheRepository() {
        let mac = ["self-hosted", "macOS", "ARM64", "sand", "macos-27"]
        let routes = [
            demandRoute(index: 0, labels: mac),
            demandRoute(index: 1, typeIndex: 1, labels: mac, runnerGroup: "macos"),
            demandRoute(index: 2, labels: mac + ["xcode"]),
            demandRoute(index: 3, typeIndex: 2, labels: mac, organizations: [], repositories: ["ios/tool"]),
        ]
        let context = DemandContext(
            routes: routes,
            listedRepositories: ["ios/tool"],
            repositories: ["ios/app": repositoryInfo("ios/app", id: 10), "ios/tool": repositoryInfo("ios/tool", id: 11)],
            groups: ["ios": OrganizationGroups(
                groups: [runnerGroup(1, "Default", isDefault: true), runnerGroup(2, "macos", visibility: "selected")],
                selectedRepositories: [2: [99]],
                unreadable: [:],
                visibleGroups: [:]
            )]
        )

        #expect(JobRouting.servingRoutes(queuedJob(["self-hosted", "MACOS-27"]), context: context) == [0, 2])
        #expect(JobRouting.servingRoutes(queuedJob(["self-hosted", "xcode"]), context: context) == [2])
        #expect(JobRouting.servingRoutes(queuedJob(["self-hosted"], repository: "ios/tool"), context: context) == [3])
        #expect(JobRouting.servingRoutes(queuedJob([]), context: context) == [])
    }

    @Test func aRepositoryWhoseOwnerIsNotATargetIsNotMatched() {
        let context = makeContext(routes: [demandRoute(index: 0, labels: ["self-hosted", "macOS", "ARM64", "sand"])], listed: ["ios/tool"])
        #expect(JobRouting.match(queuedJob(["self-hosted"], repository: "android/app"), context: context) == .unmatched(.notATarget))
    }

    @Test func routesComeOnlyFromRunnerTypesOfTheGivenEntries() throws {
        let config = try ConfigYAML.load("""
            runnerTypes:
              - { name: macos-26, vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-xcode:latest } } }
              - { name: ubuntu, vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }, maxRunners: 4 }
            github:
              - { name: dotcom, appId: 1, privateKeyPath: /dev/null, organizations: [my-org], runnerGroup: macos, offers: [macos-26, ubuntu] }
              - { name: work, serverUrl: https://example.ghe.com, appId: 42, privateKeyPath: /dev/null, organizations: [ios, platform], offers: [macos-26, ubuntu] }
            """)
        let all = config.routes()

        let both = DemandRoute.routes(config: config, entries: [0, 1], guest: { $0.guestOverride })
        #expect(both.map(\.index) == Array(all.indices))

        let dotcom = DemandRoute.routes(config: config, entries: [0], guest: { $0.guestOverride })
        #expect(!dotcom.isEmpty)
        #expect(dotcom.allSatisfy { $0.entry == 0 && $0.organizations == ["my-org"] && $0.runnerGroup == "macos" })

        let work = DemandRoute.routes(config: config, entries: [1], guest: { $0.guestOverride })
        #expect(!work.isEmpty)
        #expect(work.allSatisfy { $0.entry == 1 && $0.organizations == ["ios", "platform"] && $0.runnerGroup == nil })
        let first = try #require(work.first)
        #expect(first.title == all[first.index].title)
        #expect(first.typeIndex == 0)
    }

    @Test func onlyAQueuedJobIsDemand() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        func job(status: String, conclusion: String? = nil, completedAt: String? = nil) throws -> GitHubJob {
            let json = """
            {"id": 456, "run_id": 7, "run_attempt": 2, "status": "\(status)",
             "conclusion": \(conclusion.map { "\"\($0)\"" } ?? "null"),
             "completed_at": \(completedAt.map { "\"\($0)\"" } ?? "null"),
             "name": "build", "workflow_name": "CI", "labels": ["self-hosted", "macos-27"],
             "runner_group_id": 0, "runner_group_name": "", "runner_name": null,
             "created_at": "2027-01-15T08:00:00Z", "html_url": "https://github.com/ios/app/actions/runs/7/job/456"}
            """
            return try decoder.decode(GitHubJob.self, from: Data(json.utf8))
        }

        let queued = try #require(QueuedJob.demand(from: job(status: "queued"), repository: "ios/app"))
        #expect(queued.id == 456)
        #expect(queued.runId == 7)
        #expect(queued.runAttempt == 2)
        #expect(queued.workflowName == "CI")
        #expect(queued.labels == ["self-hosted", "macos-27"])
        #expect(queued.runnerGroupId == 0)
        #expect(queued.runnerGroupName == "")
        #expect(queued.createdAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(queued.repository == "ios/app")

        for status in ["waiting", "pending", "requested", "in_progress", "completed", "something_new"] {
            #expect(QueuedJob.demand(from: try job(status: status), repository: "ios/app") == nil)
        }
        #expect(QueuedJob.demand(from: try job(status: "queued", conclusion: "cancelled"), repository: "ios/app") == nil)
        #expect(QueuedJob.demand(from: try job(status: "queued", completedAt: "2027-01-15T08:01:00Z"), repository: "ios/app") == nil)
    }
}
