import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RunnerGroupAccessTests {
    private static let macLabels = ["self-hosted", "macOS", "ARM64", "sand", "macos-27"]

    private let app = repositoryInfo("ios/app", id: 10)
    private let site = repositoryInfo("ios/site", id: 11, isPrivate: false)

    private func groups(_ groups: [RunnerGroupInfo], selected: [Int: Set<Int>] = [:], unreadable: [Int: String] = [:], visible: [Int: Set<Int>] = [:]) -> OrganizationGroups {
        OrganizationGroups(groups: groups, selectedRepositories: selected, unreadable: unreadable, visibleGroups: visible)
    }

    private func access(group name: String?, _ groups: OrganizationGroups, repository: RepositoryInfo?) -> GroupAccess {
        RunnerGroupAccess.access(route: demandRoute(index: 0, labels: Self.macLabels, runnerGroup: name), organization: "ios", repository: repository, groups: groups)
    }

    @Test func noNamePicksTheOrganizationsOwnDefault() {
        let list = [
            runnerGroup(1, "Enterprise Default", isDefault: true, inherited: true),
            runnerGroup(2, "Default", isDefault: true),
            runnerGroup(3, "macos"),
        ]
        #expect(RunnerGroupAccess.group(named: nil, in: list)?.id == 2)
        #expect(RunnerGroupAccess.group(named: "MacOS", in: list)?.id == 3)
        #expect(RunnerGroupAccess.group(named: "enterprise default", in: list)?.id == 1)
        #expect(RunnerGroupAccess.group(named: "linux", in: list) == nil)
        #expect(RunnerGroupAccess.group(named: nil, in: [runnerGroup(1, "Enterprise Default", isDefault: true, inherited: true)]) == nil)
    }

    @Test func onlyOwnSelectedGroupsThatRoutesUseAreRead() {
        let list = [
            runnerGroup(1, "Default", visibility: "selected", isDefault: true),
            runnerGroup(2, "enterprise-macs", visibility: "selected", inherited: true),
            runnerGroup(3, "enterprise-other", visibility: "selected", inherited: true),
            runnerGroup(4, "macos", visibility: "selected"),
            runnerGroup(5, "macos-27", visibility: "all"),
            runnerGroup(6, "unused", visibility: "selected"),
        ]
        let routes = [
            demandRoute(index: 0, labels: Self.macLabels, runnerGroup: "enterprise-macs"),
            demandRoute(index: 1, labels: Self.macLabels, runnerGroup: "macos"),
            demandRoute(index: 2, labels: Self.macLabels, runnerGroup: "macos-27"),
            demandRoute(index: 3, labels: Self.macLabels),
            demandRoute(index: 4, labels: Self.macLabels, runnerGroup: "MACOS"),
            demandRoute(index: 5, labels: Self.macLabels, organizations: ["android"], runnerGroup: "unused"),
        ]
        #expect(RunnerGroupAccess.groupsToRead(routes: routes, organization: "iOS", groups: list).map(\.id) == [4, 1])
    }

    @Test func aNamedInheritedGroupNeedsTheVisibilityAnswer() {
        let inherited = runnerGroup(2, "enterprise-macs", visibility: "all", inherited: true)
        let own = runnerGroup(1, "Default", isDefault: true)
        let organization = groups([own, inherited])
        func context(_ routes: [DemandRoute], listed: Set<String> = []) -> DemandContext {
            DemandContext(routes: routes, listedRepositories: listed, repositories: ["ios/app": app], groups: ["ios": organization])
        }
        let enterprise = demandRoute(index: 0, labels: Self.macLabels, runnerGroup: "enterprise-macs")
        let job = queuedJob(["self-hosted", "macos-27"])

        #expect(RunnerGroupAccess.group(named: "enterprise-macs", in: organization.groups) == inherited)
        #expect(RunnerGroupAccess.groupsToRead(routes: [enterprise], organization: "ios", groups: organization.groups).isEmpty)
        #expect(RunnerGroupAccess.needsVisibility(job, context: context([enterprise])))
        #expect(!RunnerGroupAccess.needsVisibility(queuedJob(["ubuntu-latest"]), context: context([enterprise])))
        #expect(!RunnerGroupAccess.needsVisibility(job, context: context([demandRoute(index: 0, labels: Self.macLabels)])))
        #expect(!RunnerGroupAccess.needsVisibility(job, context: context([enterprise], listed: ["ios/app"])))
    }

    @Test func anInheritedGroupFollowsGitHubsVisibilityAnswer() {
        let inherited = runnerGroup(2, "enterprise-macs", visibility: "selected", inherited: true, allowsPublicRepositories: false)
        #expect(access(group: "enterprise-macs", groups([inherited], visible: [10: [2, 7]]), repository: app) == .allowed)
        #expect(access(group: "enterprise-macs", groups([inherited], visible: [11: [2]]), repository: site) == .allowed)
        guard case .denied = access(group: "enterprise-macs", groups([inherited], visible: [10: [7]]), repository: app) else {
            Issue.record("a visibility answer without the group should deny")
            return
        }
        guard case .unknown = access(group: "enterprise-macs", groups([inherited]), repository: app) else {
            Issue.record("no visibility answer should be unknown")
            return
        }
    }

    @Test func aSelectedGroupFollowsItsRepositoryList() {
        let selected = runnerGroup(4, "macos", visibility: "selected")
        #expect(access(group: "macos", groups([selected], selected: [4: [10]]), repository: app) == .allowed)
        guard case .denied = access(group: "macos", groups([selected], selected: [4: [99]]), repository: app) else {
            Issue.record("a repository outside the list should be denied")
            return
        }
        #expect(access(group: "macos", groups([selected], unreadable: [4: "403 Resource not accessible by integration"]), repository: app) == .unknown("403 Resource not accessible by integration"))
        guard case .unknown = access(group: "macos", groups([selected]), repository: app) else {
            Issue.record("a list never read should be unknown")
            return
        }
    }

    @Test func publicRepositoriesNeedAGroupThatAllowsThem() {
        guard case .denied = access(group: "macos", groups([runnerGroup(4, "macos", allowsPublicRepositories: false)]), repository: site) else {
            Issue.record("a group that refuses public repositories should deny one")
            return
        }
        #expect(access(group: "macos", groups([runnerGroup(4, "macos", allowsPublicRepositories: false)]), repository: app) == .allowed)
        guard case .denied = access(group: "macos", groups([runnerGroup(4, "macos", visibility: "private")]), repository: site) else {
            Issue.record("private visibility should deny a public repository")
            return
        }
        #expect(access(group: "macos", groups([runnerGroup(4, "macos", visibility: "private")]), repository: app) == .allowed)
        #expect(access(group: nil, groups([runnerGroup(1, "Default", visibility: "all", isDefault: true)]), repository: site) == .allowed)
    }

    @Test func aGroupRestrictedToWorkflowsLeavesTheJobUnmatched() {
        let restricted = runnerGroup(4, "macos", restrictedToWorkflows: true)
        guard case .unknown = access(group: "macos", groups([restricted]), repository: app) else {
            Issue.record("a group restricted to workflows should be unknown")
            return
        }
        let context = DemandContext(
            routes: [demandRoute(index: 0, labels: Self.macLabels, runnerGroup: "macos")],
            listedRepositories: [],
            repositories: ["ios/app": app],
            groups: ["ios": groups([restricted])]
        )
        guard case .unmatched(.groupUnknown(group: "macos", _)) = JobRouting.match(queuedJob(["self-hosted", "macos-27"]), context: context) else {
            Issue.record("the job should be unmatched with groupUnknown")
            return
        }
    }

    @Test func anUnknownVisibilityOrAMissingGroupIsUnknown() {
        guard case .unknown = access(group: "macos", groups([runnerGroup(4, "macos", visibility: "something-new")]), repository: app) else {
            Issue.record("an unknown visibility should be unknown")
            return
        }
        #expect(access(group: "macos", groups([]), repository: app) == .unknown("no runner group named macos in ios"))
    }

    @Test func aDenyingGroupFallsBackToTheNextRouteAndReportsTheBestOnesReason() {
        let groupsRead = groups([
            runnerGroup(1, "Default", isDefault: true),
            runnerGroup(4, "macos", visibility: "selected"),
        ], selected: [4: [99]])
        let narrow = demandRoute(index: 0, labels: Self.macLabels, runnerGroup: "macos")
        let wide = demandRoute(index: 1, typeIndex: 1, labels: Self.macLabels + ["xcode"])
        let job = queuedJob(["self-hosted", "macos-27"])

        let both = DemandContext(routes: [narrow, wide], listedRepositories: [], repositories: ["ios/app": app], groups: ["ios": groupsRead])
        #expect(JobRouting.match(job, context: both) == .matched(routeIndex: 1, scope: .organization("ios")))

        let onlyNarrow = DemandContext(routes: [narrow], listedRepositories: [], repositories: ["ios/app": app], groups: ["ios": groupsRead])
        guard case .unmatched(.groupDenies(group: "macos", _)) = JobRouting.match(job, context: onlyNarrow) else {
            Issue.record("the job should be unmatched with groupDenies")
            return
        }
    }
}
