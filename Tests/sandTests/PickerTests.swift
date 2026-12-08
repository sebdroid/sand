import Foundation
import Testing
@testable import sand

private let origin = ContinuousClock.now
private let now = origin + .seconds(3_600)
private let date = Date(timeIntervalSince1970: 1_796_000_000)
private let apiURL = "https://api.example.ghe.com"
private let ios = RunnerScope.organization("ios")

private func route(
    _ index: Int,
    title: String? = nil,
    type: Int = 0,
    macOS: Bool = true,
    server: Int = 0,
    served: Bool = true,
    onDemand: Bool = true,
    imageReady: Bool = true,
    warm: Int = 0,
    maxRunners: Int? = nil,
    typeMaxRunners: Int? = nil,
    serverMaxRunners: Int? = nil,
    idleTimeout: Duration = .seconds(300),
    memoryMb: Int? = nil,
    memoryUnreadable: String? = nil
) -> PickerRoute {
    PickerRoute(
        index: index,
        title: title ?? "type\(type) on work (route \(index))",
        typeName: "type\(type)",
        serverName: "server\(server)",
        image: "ghcr.io/acme/type\(type):latest",
        apiURL: apiURL,
        type: .runnerType(type),
        server: server,
        countsAsMacOS: macOS,
        served: served,
        onDemand: onDemand,
        imageReady: imageReady,
        warm: warm,
        maxRunners: maxRunners,
        typeMaxRunners: typeMaxRunners,
        serverMaxRunners: serverMaxRunners,
        idleTimeout: idleTimeout,
        memoryMb: memoryMb,
        memoryUnreadable: memoryUnreadable
    )
}

private func job(
    _ id: Int,
    route: Int,
    age: Int,
    scope: RunnerScope = ios,
    labels: [String] = ["self-hosted", "macos-27"],
    serving: Set<Int>? = nil,
    apiURL: String = apiURL
) -> PickerJob {
    let repository: String
    switch scope {
    case .organization(let organization):
        repository = "\(organization)/app"
    case .repository(let name):
        repository = name
    }
    return PickerJob(
        job: QueuedJob(
            id: id,
            runId: id * 10,
            runAttempt: 1,
            repository: repository,
            name: "build",
            workflowName: "ci",
            labels: labels,
            runnerGroupId: nil,
            runnerGroupName: nil,
            createdAt: date.addingTimeInterval(TimeInterval(-age)),
            htmlUrl: nil
        ),
        apiURL: apiURL,
        match: .matched(routeIndex: route, scope: scope),
        servingRoutes: serving ?? [route]
    )
}

private func runner(
    _ id: String,
    route: Int,
    _ phase: RunnerPhase,
    warm: Bool = false,
    name: String? = nil,
    scope: RunnerScope = ios,
    started: Int = 0,
    memoryMb: Int = 0
) -> PickerRunner {
    var runner = PickerRunner(
        id: id,
        routeIndex: route,
        runnerName: name,
        scope: scope,
        phase: phase,
        warm: warm,
        bootedFor: nil,
        startedAt: origin + .seconds(started)
    )
    runner.memoryMb = memoryMb
    return runner
}

private func taker(
    _ id: String,
    route: Int,
    tookAgo seconds: Int,
    bootedFor job: Int? = nil,
    warm: Bool = false,
    name: String? = nil,
    scope: RunnerScope = ios,
    pollInterval: Int = 30
) -> PickerRunner {
    var runner = runner(id, route: route, .busy, warm: warm, name: name, scope: scope)
    runner.take = JobTake(at: now - .seconds(seconds), until: now - .seconds(seconds) + .seconds(pollInterval), bootedForJob: job)
    return runner
}

// A job that asks for macOS while the route's image, which has no vm.guest, is not pulled yet. A held job has another
// route that takes it now.
private func waitingForPull(_ id: Int, route index: Int, age: Int, held: Set<Int> = []) -> PickerJob {
    let labels = ["self-hosted", "macOS", "ARM64"]
    let waited = ImageWaitRoute(index: index, title: "type\(index) on work (route \(index))", typeName: "type\(index)", image: "ghcr.io/acme/type\(index):latest")
    let match = RouteMatch.unmatched(.waitingForImage(labels: labels, routes: [waited], held: held.isEmpty ? nil : ios))
    return PickerJob(job: job(id, route: index, age: age, labels: labels).job, apiURL: apiURL, match: match, servingRoutes: held)
}

// A job that asks for a version label of a route whose system sand has not read yet, or reads again after a pull.
private func waitingForVersion(_ id: Int, route index: Int, age: Int, kind: ImageWaitRoute.Kind = .version) -> PickerJob {
    let labels = ["self-hosted", "macos-27"]
    let waited = ImageWaitRoute(index: index, title: "type\(index) on work (route \(index))", typeName: "type\(index)", image: "ghcr.io/acme/type\(index):latest", kind: kind)
    return PickerJob(job: job(id, route: index, age: age, labels: labels).job, apiURL: apiURL, match: .unmatched(.waitingForImage(labels: labels, routes: [waited])), servingRoutes: [])
}

private func polled(_ job: PickerJob, secondsAgo seconds: Int) -> PickerJob {
    var job = job
    job.polledAt = now - .seconds(seconds)
    return job
}

private func idle(for seconds: Int) -> RunnerPhase {
    .listening(since: now - .seconds(seconds), fromMarker: true)
}

private func pick(
    routes: [PickerRoute],
    jobs: [PickerJob] = [],
    runners: [PickerRunner] = [],
    holders: [MacOSSlots.Holder] = [],
    free: Int = 2,
    bootDelays: [BootDelayKey: BootDelay] = [:],
    typeBackoffs: [TypeKey: Backoff] = [:],
    registrationBackoffs: [RegistrationKey: Backoff] = [:],
    blockedScopes: [ScopeKey: String] = [:],
    notBefore: [Int: (until: ContinuousClock.Instant, reason: String)] = [:],
    busy: Set<String> = [],
    canRecord: Bool = true,
    memory: PickerMemory? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) -> PickerDecision {
    func decide(_ routes: [PickerRoute], _ memory: PickerMemory?, cores: PickerCores? = nil, disk: DiskView? = nil) -> PickerDecision {
        Picker.pick(PickerInput(
            now: now,
            date: date,
            routes: routes,
            jobs: jobs,
            runners: runners,
            macOSHolders: holders,
            freeMacOSSlots: free,
            bootDelays: bootDelays,
            typeBackoffs: typeBackoffs,
            registrationBackoffs: registrationBackoffs,
            blockedScopes: blockedScopes,
            notBefore: notBefore,
            busyRunnerNames: busy,
            canRecord: canRecord,
            memory: memory,
            disk: disk,
            cores: cores
        ))
    }
    let decision = decide(routes, memory)
    // host.memory: unlimited is what every table without memory runs, and a check whose VMs all fit decides the same.
    if memory == nil {
        let sized = routes.map { route in
            var route = route
            route.memoryMb = route.memoryMb ?? 4096
            route.cores = route.cores ?? 4
            return route
        }
        let fits = decide(sized, PickerMemory(budgetMb: 1 << 30, freeMb: 1 << 30))
        #expect(withoutMemoryLeft(fits) == decision, "the same table with memory that fits", sourceLocation: sourceLocation)
        let roomy = DiskView(volume: "/System/Volumes/Data", freeBytes: 1 << 50, reserveBytes: DiskLimit.defaultReserveBytes, shortCacheVolumes: [:], useBytes: 1 << 50, takenBytes: 0, holdings: DiskHoldings())
        let everyLimit = decide(sized, PickerMemory(budgetMb: 1 << 30, freeMb: 1 << 30, ceilingMb: (1 << 30) - 1, outsideMb: 1), cores: PickerCores(budget: 1 << 20, free: 1 << 20), disk: roomy)
        #expect(withoutMemoryLeft(everyLimit) == decision, "the same table with memory, cores and disk that fit", sourceLocation: sourceLocation)
    }
    return decision
}

private func withoutMemoryLeft(_ decision: PickerDecision) -> PickerDecision {
    let boots = decision.boots.map { boot in
        PickerDecision.Boot(
            routeIndex: boot.routeIndex,
            job: boot.job,
            scope: boot.scope,
            usesMacOSSlot: boot.usesMacOSSlot,
            reason: boot.reason.replacing(#/; [\d.]+ GB of (the )?[\d.]+ GB for guests (now )?left$/#, with: "")
        )
    }
    var same = PickerDecision(boots: boots, stops: decision.stops, waiting: decision.waiting, imageWaits: decision.imageWaits)
    same.wantMacOSSlot = decision.wantMacOSSlot
    same.waitingForMacOSSlot = decision.waitingForMacOSSlot
    same.wantLinuxPlace = decision.wantLinuxPlace
    same.waitingForBudget = decision.waitingForBudget
    same.versionWaits = decision.versionWaits
    return same
}

private func memory(
    budget: Int = 24576,
    free: Int,
    warm: Int = 0,
    foreign: Int = 0,
    holders: [MemoryView.Holding] = [],
    unknown: [String] = [],
    holdsForOldest: Bool = Picker.holdsForOldest,
    waitsForWarmSize: Bool = Picker.waitsForUnknownWarmSize
) -> PickerMemory {
    var memory = PickerMemory(budgetMb: budget, freeMb: free, warmMb: warm, foreignMb: foreign, holders: holders, warmSizeUnknown: unknown)
    memory.holdsForOldest = holdsForOldest
    memory.waitsForWarmSize = waitsForWarmSize
    return memory
}

private func reason(_ decision: PickerDecision, job id: Int) -> String? {
    decision.waiting.first { $0.jobID == id }?.reason
}

private func clock(_ seconds: Int) -> String {
    DoctorJobs.clockTime(date.addingTimeInterval(TimeInterval(seconds)))
}

@Suite(.removesTemporaryFolders)
struct PickerTests {
    @Test func oneUnmetJobAndAFreeSlotBootsWithTheOldestJobReason() {
        let decision = pick(routes: [route(0, title: "macos-27 on work (ios)")], jobs: [job(1, route: 0, age: 120)])

        #expect(decision.boots == [PickerDecision.Boot(
            routeIndex: 0,
            job: job(1, route: 0, age: 120).job,
            scope: ios,
            usesMacOSSlot: true,
            reason: "boot macos-27 on work (ios) for job 1 (ios/app, queued 2m): oldest unmet job; 2 of 2 macOS slots free"
        )])
        #expect(decision.stops.isEmpty)
        #expect(decision.waiting.isEmpty)
    }

    @Test func anIdleRunnerServesAJobAndOneWhoseGroupDeniesTheRepositoryDoesNot() {
        let served = pick(routes: [route(0)], jobs: [job(1, route: 0, age: 30)], runners: [runner("type0-od1", route: 0, idle(for: 10))])

        #expect(served.boots.isEmpty)
        #expect(reason(served, job: 1) == "served by type0-od1 (listening)")

        let denied = pick(
            routes: [route(0), route(1)],
            jobs: [job(1, route: 1, age: 30, serving: [1])],
            runners: [runner("type0-od1", route: 0, idle(for: 10))]
        )

        #expect(denied.boots.map(\.routeIndex) == [1])
    }

    @Test func aBootingRunnerOfAnotherRouteServesTheJobAndIsNotStopped() {
        let decision = pick(
            routes: [route(0), route(1)],
            jobs: [job(1, route: 1, age: 30, serving: [0, 1])],
            runners: [runner("type0-od1", route: 0, .booting)]
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)
        #expect(reason(decision, job: 1) == "served by type0-od1 (booting)")
    }

    @Test func theJobsOwnRouteServesFirstThenTheFurthestState() {
        let decision = pick(
            routes: [route(0), route(1)],
            jobs: [job(1, route: 1, age: 60, serving: [0, 1]), job(2, route: 1, age: 30, serving: [0, 1])],
            runners: [
                runner("type0-od1", route: 0, idle(for: 5)),
                runner("type1-od1", route: 1, .cloning),
            ]
        )

        #expect(reason(decision, job: 1) == "served by type1-od1 (cloning)")
        #expect(reason(decision, job: 2) == "served by type0-od1 (listening)")
        #expect(decision.boots.isEmpty)
    }

    @Test func oneSlotGoesToTheOlderOldestJobAndEqualAgesToTheLowerRoute() {
        let older = pick(routes: [route(0), route(1)], jobs: [job(1, route: 0, age: 30), job(2, route: 1, age: 90)], free: 1)

        #expect(older.boots.map(\.job.id) == [2])
        #expect(reason(older, job: 1) == "no free macOS slot")

        let tied = pick(routes: [route(0), route(1)], jobs: [job(2, route: 1, age: 60), job(1, route: 0, age: 60)], free: 1)

        #expect(tied.boots.map(\.routeIndex) == [0])
    }

    @Test func routeTypeAndServerCapsCountWarmAndKeptVMs() {
        let routeCap = pick(
            routes: [route(0, warm: 1, maxRunners: 2)],
            jobs: [job(1, route: 0, age: 30)],
            runners: [runner("type0-od1", route: 0, .kept)]
        )
        #expect(routeCap.boots.isEmpty)
        #expect(reason(routeCap, job: 1) == "type0 on work (route 0) cap 2 reached")

        let typeCap = pick(
            routes: [route(0, typeMaxRunners: 1), route(1, server: 1, typeMaxRunners: 1)],
            jobs: [job(1, route: 0, age: 30)],
            runners: [runner("type0-od1", route: 1, .kept)]
        )
        #expect(typeCap.boots.isEmpty)
        #expect(reason(typeCap, job: 1) == "type type0 cap 1 reached")

        let serverCap = pick(
            routes: [route(0, serverMaxRunners: 1), route(1, type: 1, warm: 1, maxRunners: 1, serverMaxRunners: 1)],
            jobs: [job(1, route: 0, age: 30)]
        )
        #expect(serverCap.boots.isEmpty)
        #expect(reason(serverCap, job: 1) == "server server0 cap 1 reached")

        let goneDoesNotCount = pick(
            routes: [route(0, maxRunners: 1)],
            jobs: [job(1, route: 0, age: 30)],
            runners: [runner("type0-od1", route: 0, .vmGone), runner("type0-od2", route: 0, .gone)]
        )
        #expect(goneDoesNotCount.boots.count == 1)
    }

    @Test func aLinuxRouteBootsUpToItsCapAndNotAtAllWithoutOne() {
        let jobs = (1...5).map { job($0, route: 0, age: 100 - $0) }
        let capped = pick(routes: [route(0, macOS: false, maxRunners: 2)], jobs: jobs, free: 0)

        #expect(capped.boots.map(\.job.id) == [1, 2])
        #expect(capped.boots.allSatisfy { !$0.usesMacOSSlot })
        #expect(capped.boots.map(\.reason).allSatisfy { $0.hasSuffix("Linux, 1 of 2") || $0.hasSuffix("Linux, 2 of 2") })
        #expect(reason(capped, job: 3) == "type0 on work (route 0) cap 2 reached")

        let uncapped = pick(routes: [route(0, macOS: false)], jobs: jobs)

        #expect(uncapped.boots.isEmpty)
        #expect(reason(uncapped, job: 1) == "route type0 on work (route 0) runs Linux and has no cap")
    }

    @Test func aBootDelayHoldsOnlyTheLabelSetItWasSetFor() {
        let delayed = BootDelayKey(routeIndex: 0, labels: ["macos-27", "Self-Hosted", "matrix"])
        let decision = pick(
            routes: [route(0)],
            jobs: [
                job(1, route: 0, age: 90, labels: ["self-hosted", "macos-27", "matrix"]),
                job(2, route: 0, age: 30),
            ],
            bootDelays: [delayed: BootDelay(wasted: 2, until: now + .seconds(120))]
        )

        #expect(decision.boots.map(\.job.id) == [2])
        #expect(reason(decision, job: 1) == "boot delay for [macos-27, matrix, self-hosted] until \(clock(120)) (2 wasted boots)")

        let expired = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 90, labels: ["self-hosted", "macos-27", "matrix"])],
            bootDelays: [delayed: BootDelay(wasted: 2, until: now - .seconds(1))]
        )
        #expect(expired.boots.count == 1)
    }

    @Test func aTypeBackoffGivesTheSlotToTheNextRoute() {
        let decision = pick(
            routes: [route(0), route(1, type: 1)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 1, age: 30)],
            typeBackoffs: [.runnerType(0): Backoff(failures: 3, until: now + .seconds(40), lastError: "tart run failed")]
        )

        #expect(decision.boots.map(\.routeIndex) == [1])
        #expect(reason(decision, job: 1) == "type type0 backs off until \(clock(40)) after 3 failures: tart run failed")
    }

    // A job holds a tool cache build back only when sand could boot a macOS VM for it if the build did not take the
    // slot: not one of a parked type, of a refused route, of a route this run does not serve, of a warm-only route,
    // of a Linux route, or one a runner already serves.
    @Test func onlyAJobSandCouldBootAMacOSVMForWantsTheSlotABuildWouldTake() {
        var parked = route(1, type: 1)
        parked.parked = PickerPark(subject: "type type1", failures: 3, lastError: "boot: the VM got no IP address", until: nil)
        var refused = route(2, type: 2)
        refused.refused = "tart refuses vm.hardware.ramGb"
        let decision = pick(
            routes: [
                route(0), parked, refused, route(3, type: 3, served: false), route(4, type: 4, onDemand: false, warm: 1),
                route(5, type: 5, macOS: false, maxRunners: 2), route(6, type: 6),
            ],
            jobs: [
                job(1, route: 0, age: 90), job(2, route: 1, age: 85), job(3, route: 2, age: 80), job(4, route: 3, age: 75), job(5, route: 4, age: 70),
                job(6, route: 5, age: 65), job(7, route: 6, age: 60), job(8, route: 0, age: 55),
            ],
            runners: [runner("od6", route: 6, idle(for: 5))],
            free: 1
        )

        #expect(decision.wantMacOSSlot.map(\.id) == [1, 8])
        #expect(decision.boots.map(\.job.id).sorted() == [1, 6])
        #expect(decision.waitingForMacOSSlot.map(\.id) == [8])
    }

    // A Linux job wants the room in the host budget a Linux build would take, not the macOS slot, and one left waiting
    // for memory or cores waits for the budget.
    @Test func aLinuxJobWantsTheRoomALinuxBuildWouldTakeAndNotTheMacOSSlot() {
        let decision = pick(
            routes: [route(0, memoryMb: 1_000), route(1, type: 1, macOS: false, maxRunners: 2, memoryMb: 6_000)],
            jobs: [job(1, route: 1, age: 90), job(2, route: 1, age: 80), job(3, route: 0, age: 70)],
            free: 0, memory: PickerMemory(budgetMb: 16_000, freeMb: 8_000)
        )

        #expect(decision.boots.map(\.job.id) == [1])
        #expect(decision.wantLinuxPlace.map(\.id) == [1, 2])
        #expect(decision.waitingForBudget.map(\.id) == [2])
        #expect(decision.wantMacOSSlot.map(\.id) == [3])
        #expect(decision.waitingForMacOSSlot.map(\.id) == [3])
    }

    // A builder of either platform holds memory and cores, so a macOS job left waiting for them waits for the budget as
    // a Linux job does, whatever the macOS slot.
    @Test func aMacOSJobShortOfMemoryWaitsForTheBudget() {
        let decision = pick(
            routes: [route(0, memoryMb: 8_000), route(1, type: 1, macOS: false, maxRunners: 2, memoryMb: 6_000)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 1, age: 80)],
            free: 1, memory: PickerMemory(budgetMb: 16_000, freeMb: 4_000)
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.waitingForBudget.map(\.id) == [1, 2])
        #expect(decision.waitingForMacOSSlot.isEmpty)
        #expect(decision.wantMacOSSlot.map(\.id) == [1])
    }

    // A job at its route's cap, or one no budget could ever fit, cannot boot whatever a build does, so it holds no
    // build back; one that waits only for a slot, memory or cores a builder would hold does.
    @Test func aJobThatCannotBootEvenWithAFreePlaceDoesNotWantTheSlot() {
        let capped = pick(
            routes: [route(0, maxRunners: 1)], jobs: [job(1, route: 0, age: 90), job(2, route: 0, age: 80)],
            runners: [runner("od1", route: 0, .busy)], free: 1
        )
        #expect(capped.wantMacOSSlot.isEmpty)

        let tooLarge = pick(routes: [route(0, memoryMb: 32_000)], jobs: [job(1, route: 0, age: 90)], memory: PickerMemory(budgetMb: 16_000, freeMb: 16_000))
        #expect(tooLarge.wantMacOSSlot.isEmpty)

        let unreadable = pick(routes: [route(0, memoryUnreadable: "config.json")], jobs: [job(1, route: 0, age: 90)], memory: PickerMemory(budgetMb: 16_000, freeMb: 16_000))
        #expect(unreadable.wantMacOSSlot.isEmpty)

        let full = pick(routes: [route(0)], jobs: [job(1, route: 0, age: 90)], free: 0)
        #expect(full.wantMacOSSlot.map(\.id) == [1])

        let shortOfMemory = pick(routes: [route(0, memoryMb: 8_000)], jobs: [job(1, route: 0, age: 90)], memory: PickerMemory(budgetMb: 16_000, freeMb: 4_000))
        #expect(shortOfMemory.wantMacOSSlot.map(\.id) == [1])

        let pulling = pick(routes: [route(0, imageReady: false)], jobs: [job(1, route: 0, age: 90)])
        #expect(pulling.wantMacOSSlot.map(\.id) == [1])
    }

    @Test func aParkedRouteWaitsWithItsReason() {
        var parked = route(0)
        parked.parked = PickerPark(subject: "type type0", failures: 3, lastError: "boot: the VM got no IP address", until: nil)
        let decision = pick(routes: [parked, route(1, type: 1)], jobs: [job(1, route: 0, age: 90), job(2, route: 1, age: 30)])

        #expect(decision.boots.map(\.routeIndex) == [1])
        #expect(reason(decision, job: 1) == "type type0 is parked until the config is reloaded or sand restarts, after 3 failed VMs in a row: boot: the VM got no IP address")

        parked.parked = PickerPark(subject: "type type0 on server0", failures: 4, lastError: "run.sh ended (exit 1) without a job", until: now + .seconds(1_800))
        let timed = pick(routes: [parked], jobs: [job(1, route: 0, age: 90)])
        #expect(timed.boots.isEmpty)
        #expect(reason(timed, job: 1) == "type type0 on server0 is parked until \(clock(1_800)), after 4 failed VMs in a row: run.sh ended (exit 1) without a job")
        #expect(timed.wantMacOSSlot.isEmpty)

        parked.parked = PickerPark(subject: "type type0", failures: 3, lastError: "boot: the VM got no IP address", until: now + .seconds(86_400))
        let daylong = pick(routes: [parked], jobs: [job(1, route: 0, age: 90)])
        #expect(reason(daylong, job: 1) == "type type0 is parked until 2026-12-01 00:53Z, after 3 failed VMs in a row: boot: the VM got no IP address")

        let served = pick(routes: [parked], jobs: [job(1, route: 0, age: 90)], runners: [runner("type0-od1", route: 0, idle(for: 10))])
        #expect(served.boots.isEmpty)
        #expect(served.stops.isEmpty)
        #expect(reason(served, job: 1) == "served by type0-od1 (listening)")
        #expect(served.wantMacOSSlot.isEmpty)
    }

    @Test func aParkedWarmOnlyRouteSaysSo() {
        var parked = route(0, onDemand: false, warm: 1)
        parked.parked = PickerPark(subject: "type type0", failures: 3, lastError: "boot: the VM got no IP address", until: nil)
        let decision = pick(routes: [parked], jobs: [job(1, route: 0, age: 90)])

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 1) == "route type0 on work (route 0) has no on-demand VMs, and type type0 is parked until the config is reloaded or sand restarts: boot: the VM got no IP address")
        #expect(decision.wantMacOSSlot.isEmpty)
    }

    @Test func aRegistrationBackoffOnOneScopeLeavesAnotherScopeOfTheTypeBootable() {
        let platform = RunnerScope.organization("platform")
        let key = RegistrationKey(type: .runnerType(0), scope: ScopeKey(apiURL: apiURL, scope: ios))
        let decision = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 0, age: 30, scope: platform)],
            registrationBackoffs: [key: Backoff(failures: 1, until: now + .seconds(10), lastError: "runner group macos not found")]
        )

        #expect(decision.boots.map(\.job.id) == [2])
        #expect(decision.boots.first?.scope == platform)
        #expect(reason(decision, job: 1) == "registration at organization ios backs off until \(clock(10)): runner group macos not found")
    }

    @Test func aWarmRunnerOfOneTargetIsNoSupplyForAnotherTargetOfItsRoute() {
        let myOrg = RunnerScope.organization("my-org")
        let otherOrg = RunnerScope.organization("other-org")
        let decision = pick(
            routes: [route(0, macOS: false, warm: 2, maxRunners: 3)],
            jobs: [job(1, route: 0, age: 90, scope: otherOrg), job(2, route: 0, age: 30, scope: myOrg)],
            runners: [runner("type0-warm1", route: 0, idle(for: 10), warm: true, scope: myOrg)]
        )

        #expect(reason(decision, job: 2) == "served by type0-warm1 (listening)")
        #expect(decision.boots.map(\.job.id) == [1])
        #expect(decision.boots.first?.scope == otherOrg)
    }

    @Test func anImageNotPulledAndARecheckMarkHoldBoots() {
        let image = pick(routes: [route(0, imageReady: false)], jobs: [job(1, route: 0, age: 30)])

        #expect(image.boots.isEmpty)
        #expect(reason(image, job: 1) == "image ghcr.io/acme/type0:latest is not pulled yet")

        let marked = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 30), job(2, route: 0, age: 20)],
            notBefore: [1: (until: now + .seconds(30), reason: "gone"), 2: (until: now - .seconds(1), reason: "failed")]
        )

        #expect(marked.boots.map(\.job.id) == [2])
        #expect(reason(marked, job: 1) == "recheck answered gone; waits for the next poll")
    }

    @Test func imagesThatJobsWaitForAreListedOnceEachOldestJobFirst() {
        let decision = pick(
            routes: [route(0, imageReady: false), route(1, type: 1, imageReady: false), route(2, type: 2, imageReady: false)],
            jobs: [job(1, route: 0, age: 30), job(2, route: 1, age: 90), job(3, route: 0, age: 60), job(4, route: 2, age: 10)]
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.imageWaits == [
            .init(image: "ghcr.io/acme/type1:latest", jobID: 2),
            .init(image: "ghcr.io/acme/type0:latest", jobID: 3),
            .init(image: "ghcr.io/acme/type2:latest", jobID: 4),
        ])
    }

    // A job that asks for an OS label a route learns from its image's pull boots nothing, and its image goes before the
    // images of younger jobs.
    @Test func aJobWaitingForAnOSLabelPutsItsImageFirst() {
        let decision = pick(
            routes: [route(0, imageReady: false), route(1, type: 1, imageReady: false)],
            jobs: [job(2, route: 0, age: 30), waitingForPull(1, route: 1, age: 90)]
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.imageWaits == [
            .init(image: "ghcr.io/acme/type1:latest", jobID: 1),
            .init(image: "ghcr.io/acme/type0:latest", jobID: 2),
        ])
        #expect(reason(decision, job: 1) == "no route here has all of self-hosted, macOS, ARM64 yet: sand learns whether type1 on work (route 1) runs macOS or Linux from its image, ghcr.io/acme/type1:latest, which is not pulled yet. sand run pulls it before other images and logs why if a pull is refused; vm.guest on type1 avoids the wait")
    }

    // A warm-only route's image is pulled by its warm VM, not by the preparer, so the job waits for that runner.
    @Test func aJobWaitingForTheOSLabelOfAWarmOnlyRouteWaitsForItsWarmRunner() {
        let decision = pick(routes: [route(1, type: 1, onDemand: false, imageReady: false, warm: 1, maxRunners: 1)], jobs: [waitingForPull(1, route: 1, age: 90)])
        #expect(decision.imageWaits.isEmpty)
        #expect(reason(decision, job: 1) == "route type1 on work (route 1) has no on-demand VMs; it waits for its warm runner, which pulls ghcr.io/acme/type1:latest as it boots")
    }

    // A job held for a waited route is still one that runners of the route that takes it now serve, so none of them is
    // stopped as surplus and no VM boots for it.
    @Test func aJobHeldForAWaitedRouteIsServedByARunnerOfTheRouteThatTakesItNow() {
        let decision = pick(
            routes: [route(0), route(1, type: 1, imageReady: false)],
            jobs: [waitingForPull(1, route: 1, age: 90, held: [0])],
            runners: [runner("type0-od1", route: 0, idle(for: 10))]
        )
        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)
        #expect(decision.imageWaits.isEmpty)
        #expect(reason(decision, job: 1) == "served by type0-od1 (listening)")

        let unserved = pick(routes: [route(0), route(1, type: 1, imageReady: false)], jobs: [waitingForPull(1, route: 1, age: 90, held: [0])])
        #expect(unserved.boots.isEmpty)
        #expect(unserved.imageWaits == [.init(image: "ghcr.io/acme/type1:latest", jobID: 1)])
        #expect(reason(unserved, job: 1)?.hasPrefix("type1 on work (route 1) comes first for this job") == true)
    }

    // A job that waits for a version label boots nothing and is no job a free place could boot for, so it never holds
    // back the system check boot it waits for; that boot is asked for its image, once for each image.
    @Test func aJobWaitingForAVersionBootsNothingAndAsksForASystemCheckBootOfItsImage() {
        let decision = pick(
            routes: [route(0), route(1, type: 1)],
            jobs: [waitingForVersion(1, route: 1, age: 90), waitingForVersion(2, route: 1, age: 60, kind: .pulledAgain("macos-26"))]
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.imageWaits.isEmpty)
        #expect(decision.versionWaits == ["ghcr.io/acme/type1:latest"])
        #expect(decision.wantMacOSSlot.isEmpty && decision.waitingForMacOSSlot.isEmpty)
        #expect(reason(decision, job: 1) == "no route here has all of self-hosted, macos-27 yet: sand learns which system type1 on work (route 1) runs when a VM of its image, ghcr.io/acme/type1:latest, boots, or with a short system check boot once this Mac is not busy")
        #expect(reason(decision, job: 2) == "no route here has all of self-hosted, macos-27 yet: type1 on work (route 1) carries macos-26 from before its image, ghcr.io/acme/type1:latest, was pulled again, and sand learns which system the new copy runs when a VM of it boots, or with a short system check boot once this Mac is not busy")
    }

    // An image that is not on this Mac yet is pulled first; a warm-only route's warm VM reads its system as it boots.
    @Test func aJobWaitingForAVersionOfAnImageNotPulledOrOfAWarmOnlyRoute() {
        let unpulled = pick(routes: [route(1, type: 1, imageReady: false)], jobs: [waitingForVersion(1, route: 1, age: 90)])
        #expect(unpulled.imageWaits == [.init(image: "ghcr.io/acme/type1:latest", jobID: 1)])
        #expect(unpulled.versionWaits.isEmpty)

        let warm = pick(routes: [route(1, type: 1, onDemand: false, warm: 1, maxRunners: 1)], jobs: [waitingForVersion(1, route: 1, age: 90)])
        #expect(warm.versionWaits.isEmpty)
        #expect(reason(warm, job: 1) == "route type1 on work (route 1) has no on-demand VMs; it waits for its warm runner, which reads the system ghcr.io/acme/type1:latest runs as it boots")
    }

    // A warm VM cloned before a pull brought a macOS 27 copy registered with macos-26, so GitHub never gives it a job for
    // macos-27: that job gets a VM of its own, which registers with the new copy's version.
    @Test func aRunnerServesOnlyAJobWhoseLabelsItRegisteredWith() {
        func decide(registered version: String?) -> PickerDecision {
            var warm = runner("type0-warm1", route: 0, idle(for: 60), warm: true, name: "type0-aaaaa", started: 3_000)
            warm.labels = version.map { ["self-hosted", "macOS", "ARM64", "sand", "type0", $0] }
            return pick(routes: [route(0, warm: 1, maxRunners: 2)], jobs: [job(1, route: 0, age: 90)], runners: [warm], holders: [.warm("type0-warm1")], free: 1)
        }

        let old = decide(registered: "macos-26")
        #expect(old.boots.map(\.job.id) == [1])
        #expect(reason(old, job: 1) != "served by type0-warm1 (listening)")

        for version in ["macos-27", "MACOS-27", nil] {
            let served = decide(registered: version)
            #expect(served.boots.isEmpty, "\(version ?? "not registered")")
            #expect(reason(served, job: 1) == "served by type0-warm1 (listening)", "\(version ?? "not registered")")
        }
    }

    @Test func aJobWaitingForTheOSLabelOfARouteNotServedHereOrAlreadyPulledAddsNoImageWait() {
        let notServed = pick(routes: [route(1, type: 1, served: false, imageReady: false)], jobs: [waitingForPull(1, route: 1, age: 90)])
        #expect(notServed.imageWaits.isEmpty)
        #expect(reason(notServed, job: 1) == "route type1 on work (route 1) is not served on this Mac (--only)")

        let pulled = pick(routes: [route(1, type: 1)], jobs: [waitingForPull(1, route: 1, age: 90)])
        #expect(pulled.imageWaits.isEmpty)
        #expect(pulled.boots.isEmpty)
    }

    @Test func aJobHeldByItsImageAndAFullSlotOrCapStillAddsAnImageWait() {
        let decision = pick(
            routes: [route(0, imageReady: false), route(1, type: 1, macOS: false, imageReady: false, maxRunners: 1)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 1, age: 60)],
            runners: [runner("type1-od1", route: 1, .busy)],
            free: 0
        )

        #expect(reason(decision, job: 1) == "no free macOS slot")
        #expect(decision.imageWaits == [
            .init(image: "ghcr.io/acme/type0:latest", jobID: 1),
            .init(image: "ghcr.io/acme/type1:latest", jobID: 2),
        ])
    }

    @Test func aJobHeldByMoreThanItsImageOrServedByARunnerAddsNoImageWait() {
        let decision = pick(
            routes: [route(0, imageReady: false), route(1, type: 1, imageReady: false), route(2, type: 2)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 1, age: 60), job(3, route: 2, age: 30)],
            runners: [runner("type0-od1", route: 0, .booting)],
            typeBackoffs: [.runnerType(1): Backoff(failures: 1, until: now + .seconds(10), lastError: "clone failed")]
        )

        #expect(reason(decision, job: 1) == "served by type0-od1 (booting)")
        #expect(reason(decision, job: 2) == "image ghcr.io/acme/type1:latest is not pulled yet")
        #expect(decision.boots.map(\.job.id) == [3])
        #expect(decision.imageWaits.isEmpty)
    }

    @Test func aBlockedScopeBootsNothingAndKeepsItsIdleRunner() {
        let decision = pick(
            routes: [route(0), route(1, type: 1)],
            jobs: [job(1, route: 0, age: 30), job(2, route: 1, age: 90)],
            runners: [runner("type1-od1", route: 1, idle(for: 900), name: "type1-aaaaa")],
            free: 0,
            blockedScopes: [ScopeKey(apiURL: apiURL, scope: .organization("IOS")): "rate limited until 01:10Z"]
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)
        #expect(reason(decision, job: 1) == "no free macOS slot")
        #expect(reason(decision, job: 2) == "served by type1-od1 (listening)")

        let free = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 30)],
            blockedScopes: [ScopeKey(apiURL: apiURL, scope: ios): "rate limited until 01:10Z"]
        )
        #expect(free.boots.isEmpty)
        #expect(reason(free, job: 1) == "organization ios blocked: rate limited until 01:10Z")
    }

    @Test func aForeignVMIsNamedInTheSlotReason() {
        let decision = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 30)],
            holders: [.warm("ci-macos"), .foreign("tahoe-dev")],
            free: 0
        )

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 1) == "no free macOS slot (held by ci-macos, tahoe-dev, which sand did not start)")
    }

    @Test func anIdleRunnerPastItsTimeoutStopsAndAWarmOneDoesNot() {
        let decision = pick(
            routes: [route(0, idleTimeout: .seconds(300)), route(1, type: 1, warm: 1, maxRunners: 1, idleTimeout: .seconds(300))],
            runners: [
                runner("type0-od1", route: 0, idle(for: 301)),
                runner("type0-od2", route: 0, idle(for: 299)),
                runner("type1-warm1", route: 1, idle(for: 3_000), warm: true),
            ]
        )

        #expect(decision.stops == [PickerDecision.Stop(runnerID: "type0-od1", kind: .idleTimeout, reason: "stop type0-od1: idle 5m 1s (idleTimeout 5m)")])
    }

    @Test func anIdleRunnerStopsAfterSixtySecondsWhileAnotherRouteWaitsForItsSlot() {
        func decide(idleFor seconds: Int, free: Int = 0, removing: Bool = false) -> PickerDecision {
            var runners = [runner("type0-od1", route: 0, idle(for: seconds))]
            if removing {
                runners.append(runner("type0-od2", route: 0, .removing))
            }
            return pick(routes: [route(0), route(1, type: 1)], jobs: [job(7, route: 1, age: 150)], runners: runners, free: free)
        }

        #expect(decide(idleFor: 61).stops == [PickerDecision.Stop(
            runnerID: "type0-od1",
            kind: .idleWhileRouteWaits,
            reason: "stop type0-od1: idle 1m 1s while type1 on work (route 1) waits (oldest job 7, 2m 30s)"
        )])
        #expect(decide(idleFor: 59).stops.isEmpty)
        #expect(decide(idleFor: 61, free: 1).stops.isEmpty)
        #expect(decide(idleFor: 61, free: 1).boots.map(\.job.id) == [7])
        #expect(decide(idleFor: 61, removing: true).stops.isEmpty)
    }

    @Test func idleWhileRouteWaitsStopsOnlyTheLongestIdleRunnerThatFreesTheLimit() {
        let decision = pick(
            routes: [route(0, macOS: false, typeMaxRunners: 2), route(1, macOS: false, typeMaxRunners: 2), route(2, type: 1, macOS: false, maxRunners: 4)],
            jobs: [job(7, route: 1, age: 150)],
            runners: [
                runner("type0-od1", route: 0, idle(for: 90)),
                runner("type0-od2", route: 0, idle(for: 200)),
                runner("type1-od1", route: 2, idle(for: 250)),
            ],
            free: 0
        )

        #expect(decision.stops.map(\.runnerID) == ["type0-od2"])
        #expect(decision.stops.map(\.kind) == [.idleWhileRouteWaits])
        #expect(reason(decision, job: 7) == "type type0 cap 2 reached")
    }

    @Test func theYoungerOfTwoBootingRunnersForOneJobIsNotNeededAndARegisteringOneIsMarked() {
        let decision = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 60)],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 10),
                runner("type0-od2", route: 0, .booting, started: 20),
                runner("type0-od3", route: 0, .registering, name: "type0-bbbbb", started: 5),
            ]
        )

        #expect(reason(decision, job: 1) == "served by type0-od3 (registering)")
        #expect(decision.stops == [
            PickerDecision.Stop(
                runnerID: "type0-od2",
                kind: .notNeeded,
                reason: "stop type0-od2: no queued job left for it on type0 on work (route 0) (1 queued, 3 booting or idle runners); job 1 goes to type0-od3 (registering, started 59m 55s ago), not to this one (booting, started 59m 40s ago)"
            ),
            PickerDecision.Stop(
                runnerID: "type0-od1",
                kind: .notNeeded,
                reason: "stop type0-od1: no queued job left for it on type0 on work (route 0) (1 queued, 3 booting or idle runners); job 1 goes to type0-od3 (registering, started 59m 55s ago), not to this one (booting, started 59m 50s ago)"
            ),
        ])

        let registeringLeftOver = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 60)],
            runners: [
                runner("type0-od1", route: 0, .starting, name: "type0-aaaaa", started: 10),
                runner("type0-od2", route: 0, .registering, name: "type0-bbbbb", started: 20),
            ]
        )
        #expect(registeringLeftOver.stops.map(\.runnerID) == ["type0-od2"])
        #expect(registeringLeftOver.stops.map(\.kind) == [.notNeeded])
    }

    // In testing, od2 had booted for 28 s when od1 started for the same job, and both read booting.
    @Test func ofTwoRunnersInOnePhaseTheOneBootedLastIsStoppedWhateverTheirNames() {
        let decision = pick(
            routes: [route(0)],
            jobs: [job(700000006, route: 0, age: 57)],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_600),
                runner("type0-od2", route: 0, .booting, started: 3_572),
            ]
        )

        #expect(reason(decision, job: 700000006) == "served by type0-od2 (booting)")
        #expect(decision.stops == [PickerDecision.Stop(
            runnerID: "type0-od1",
            kind: .notNeeded,
            reason: "stop type0-od1: no queued job left for it on type0 on work (route 0) (1 queued, 2 booting or idle runners); job 700000006 goes to type0-od2 (booting, started 28s ago), not to this one (booting, started 0s ago)"
        )])

        let phaseFirst = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 57)],
            runners: [
                runner("type0-od1", route: 0, .registering, name: "type0-aaaaa", started: 3_590),
                runner("type0-od2", route: 0, .booting, started: 3_500),
            ]
        )
        #expect(reason(phaseFirst, job: 1) == "served by type0-od1 (registering)")
        #expect(phaseFirst.stops.map(\.runnerID) == ["type0-od2"])
    }

    @Test func aRunnerWhoseJobWasCancelledServesTheJobLeftWhenItIsFurtherAlong() {
        let decision = pick(
            routes: [route(0, macOS: false, maxRunners: 2)],
            jobs: [job(2, route: 0, age: 30)],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_570),
                runner("type0-od2", route: 0, .booting, started: 3_550),
            ]
        )

        #expect(reason(decision, job: 2) == "served by type0-od2 (booting)")
        #expect(decision.stops.map(\.runnerID) == ["type0-od1"])
    }

    @Test func aListeningRunnerIsNotStoppedForAWaiterWhileARunnerThatFreesTheSameSlotStops() {
        let decision = pick(
            routes: [route(0), route(1, type: 1)],
            jobs: [job(7, route: 1, age: 150)],
            runners: [
                runner("type0-od1", route: 0, idle(for: 90), name: "type0-aaaaa"),
                runner("type0-od2", route: 0, .booting, started: 3_590),
            ],
            free: 0
        )

        #expect(decision.stops.map(\.runnerID) == ["type0-od2"])
        #expect(decision.stops.map(\.kind) == [.notNeeded])
        #expect(reason(decision, job: 7) == "no free macOS slot")
    }

    @Test func aBusyRunnerIsNeitherSupplyNorStoppedAndAFinishedWarmRunnerIsNotSupply() {
        let decision = pick(
            routes: [route(0, idleTimeout: .seconds(60)), route(1, type: 1, warm: 1, maxRunners: 2)],
            jobs: [job(1, route: 0, age: 60), job(2, route: 1, age: 30)],
            runners: [
                runner("type0-od1", route: 0, idle(for: 600), name: "Type0-AAAAA"),
                runner("type1-warm1", route: 1, .gone, warm: true, name: "type1-ccccc"),
            ],
            busy: ["type0-aaaaa"]
        )

        #expect(decision.stops.isEmpty)
        #expect(decision.boots.map(\.job.id) == [1, 2])
    }

    @Test func aRunnerThatHasJustTakenItsJobHoldsItFromABootOnAMacOSRouteWithASlotFree() {
        let decision = pick(
            routes: [route(0)],
            jobs: [polled(job(1, route: 0, age: 43), secondsAgo: 15)],
            runners: [taker("type0-od1", route: 0, tookAgo: 1, bootedFor: 1, name: "type0-aaaaa")],
            free: 1
        )

        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)
        #expect(reason(decision, job: 1) == "type0-od1 has just taken a job, likely this one; no boot until a poll shows which, at the latest \(clock(29))")
    }

    @Test func aTakeEndsWithASnapshotNamingTheRunnerBusyASettledPollOrOnePollInterval() {
        func decide(tookAgo: Int, polledAgo: Int, busy: Set<String> = []) -> PickerDecision {
            pick(
                routes: [route(0, macOS: false, maxRunners: 2)],
                jobs: [polled(job(1, route: 0, age: 60), secondsAgo: polledAgo)],
                runners: [taker("type0-od1", route: 0, tookAgo: tookAgo, bootedFor: 1, name: "type0-aaaaa")],
                busy: busy
            )
        }

        #expect(decide(tookAgo: 1, polledAgo: 15).boots.isEmpty)
        #expect(decide(tookAgo: 8, polledAgo: 2).boots.isEmpty)
        #expect(decide(tookAgo: 30, polledAgo: 25).boots.isEmpty)
        #expect(decide(tookAgo: 1, polledAgo: 15, busy: ["type0-aaaaa"]).boots.map(\.job.id) == [1])
        #expect(decide(tookAgo: 12, polledAgo: 1).boots.map(\.job.id) == [1])
        #expect(decide(tookAgo: 31, polledAgo: 25).boots.map(\.job.id) == [1])
    }

    @Test func aTakeHoldsOneJobBackAndPrefersTheOneTheRunnerWasBootedFor() {
        let twoQueued = pick(
            routes: [route(0, macOS: false, maxRunners: 3)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 0, age: 60), job(3, route: 0, age: 30)],
            runners: [taker("type0-od1", route: 0, tookAgo: 2, bootedFor: 2)]
        )

        #expect(twoQueued.boots.map(\.job.id) == [1, 3])
        #expect(reason(twoQueued, job: 2)?.hasPrefix("type0-od1 has just taken a job") == true)

        let bootedForGone = pick(
            routes: [route(0, macOS: false, maxRunners: 3)],
            jobs: [job(2, route: 0, age: 60), job(3, route: 0, age: 30)],
            runners: [taker("type0-od1", route: 0, tookAgo: 2, bootedFor: 1)]
        )

        #expect(bootedForGone.boots.map(\.job.id) == [3])
    }

    @Test func aTakeHoldsItsOwnJobFromTheRunnerServingItWhenThatRunnerCanServeAnotherAndStopsNothing() {
        let decision = pick(
            routes: [route(0)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 0, age: 60)],
            runners: [
                taker("type0-od1", route: 0, tookAgo: 1, bootedFor: 1),
                runner("type0-od2", route: 0, .booting, started: 50),
            ]
        )

        #expect(reason(decision, job: 1)?.hasPrefix("type0-od1 has just taken a job") == true)
        #expect(reason(decision, job: 2) == "served by type0-od2 (booting)")
        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)

        let serverCannotServeIt = pick(
            routes: [route(0), route(1, type: 1)],
            jobs: [job(1, route: 0, age: 90, serving: [0, 1]), job(3, route: 0, age: 30)],
            runners: [
                taker("type0-od1", route: 0, tookAgo: 1, bootedFor: 1),
                runner("type1-od1", route: 1, .booting, started: 50),
            ]
        )

        #expect(reason(serverCannotServeIt, job: 1) == "served by type1-od1 (booting)")
        #expect(reason(serverCannotServeIt, job: 3)?.hasPrefix("type0-od1 has just taken a job") == true)
        #expect(serverCannotServeIt.boots.isEmpty)
        #expect(serverCannotServeIt.stops.isEmpty)
    }

    @Test func aRunnerThatEndedHoldsAJobForItsTakeAndNothingElse() {
        func ended(tookAgo: Int) -> PickerRunner {
            var runner = runner("type0-od1", route: 0, .gone, name: "type0-aaaaa")
            runner.take = taker("type0-od1", route: 0, tookAgo: tookAgo, bootedFor: 1).take
            return runner
        }
        let decision = pick(
            routes: [route(0, maxRunners: 2)],
            jobs: [polled(job(1, route: 0, age: 60), secondsAgo: 2), polled(job(2, route: 0, age: 30), secondsAgo: 2)],
            runners: [ended(tookAgo: 9), runner("type0-od2", route: 0, .booting, started: 40)],
            free: 1
        )

        #expect(reason(decision, job: 1) == "type0-od1 took a job and ended, likely this one; no boot until a poll shows which, at the latest \(clock(21))")
        #expect(reason(decision, job: 2) == "served by type0-od2 (booting)")
        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)

        func decide(tookAgo: Int, polledAgo: Int) -> PickerDecision {
            pick(routes: [route(0, maxRunners: 1)], jobs: [polled(job(2, route: 0, age: 30), secondsAgo: polledAgo)], runners: [ended(tookAgo: tookAgo)], free: 1)
        }
        #expect(decide(tookAgo: 9, polledAgo: 2).boots.isEmpty)
        #expect(decide(tookAgo: 12, polledAgo: 1).boots.map(\.job.id) == [2])
        #expect(decide(tookAgo: 31, polledAgo: 25).boots.map(\.job.id) == [2])
    }

    @Test func aWarmRunnerBootingItsNextVMSaysItsTakeEnded() {
        var warm = runner("type0-warm1", route: 0, .booting, warm: true, started: 3_598)
        warm.take = taker("type0-warm1", route: 0, tookAgo: 5, warm: true).take
        let jobs = [polled(job(1, route: 0, age: 60), secondsAgo: 2), polled(job(2, route: 0, age: 30), secondsAgo: 2)]
        let decision = pick(routes: [route(0, warm: 1, maxRunners: 2)], jobs: jobs, runners: [warm])

        #expect(reason(decision, job: 1) == "served by type0-warm1 (booting)")
        #expect(reason(decision, job: 2)?.hasPrefix("type0-warm1 took a job and ended, likely this one") == true)
        #expect(decision.boots.isEmpty)
    }

    @Test func aWarmRunnersTakeHoldsOnlyAJobItCouldHaveServed() {
        let platform = RunnerScope.organization("platform")
        let decision = pick(
            routes: [route(0, warm: 1, maxRunners: 3), route(1, type: 1)],
            jobs: [job(1, route: 1, age: 120), job(2, route: 0, age: 90, scope: platform), job(3, route: 0, age: 60), job(4, route: 0, age: 30)],
            runners: [taker("type0-warm1", route: 0, tookAgo: 3, warm: true, name: "type0-wwwww")]
        )

        #expect(reason(decision, job: 3)?.hasPrefix("type0-warm1 has just taken a job") == true)
        #expect(decision.boots.map(\.job.id) == [1, 2])
        #expect(reason(decision, job: 4) == "no free macOS slot")
    }

    // In testing, warm1 read starting 23 s into its boot, od1 read booting 41 s into its own and was unpacking.
    @Test func aWarmRunnerThatIsStartingIsAsFarAlongAsItsBootAndOnlyAheadMakesAnOnDemandRunnerSurplus() {
        let routes = [route(0, warm: 1, maxRunners: 2)]
        let jobs = [job(700000007, route: 0, age: 57)]
        let behind = pick(
            routes: routes,
            jobs: jobs,
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_559),
                runner("type0-warm1", route: 0, .starting, warm: true, name: "type0-27bf4", started: 3_577),
            ],
            free: 1
        )

        #expect(reason(behind, job: 700000007) == "served by type0-od1 (booting)")
        #expect(behind.stops.isEmpty)
        #expect(behind.boots.isEmpty)

        let ahead = pick(
            routes: routes,
            jobs: jobs,
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_577),
                runner("type0-warm1", route: 0, .starting, warm: true, name: "type0-27bf4", started: 3_559),
            ],
            free: 1
        )

        #expect(reason(ahead, job: 700000007) == "served by type0-warm1 (starting)")
        #expect(ahead.stops == [PickerDecision.Stop(
            runnerID: "type0-od1",
            kind: .notNeeded,
            reason: "stop type0-od1: no queued job left for it on type0 on work (route 0) (1 queued, 2 booting or idle runners); job 700000007 goes to type0-warm1 (starting, started 41s ago), not to this one (booting, started 23s ago)"
        )])

        let tied = pick(
            routes: routes,
            jobs: jobs,
            runners: [
                runner("type0-warm1", route: 0, .booting, warm: true, started: 3_570),
                runner("type0-od1", route: 0, .booting, started: 3_570),
            ],
            free: 1
        )

        #expect(reason(tied, job: 700000007) == "served by type0-od1 (booting)")
        #expect(tied.stops.isEmpty)
    }

    @Test func anOnDemandRunnerThatHasUnpackedTheRunnerIsAheadOfAWarmOneThatIsStartingUntilThatOneListens() {
        let routes = [route(0, warm: 1, maxRunners: 2)]
        let jobs = [job(1, route: 0, age: 90)]
        func decide(warm phase: RunnerPhase) -> PickerDecision {
            pick(
                routes: routes,
                jobs: jobs,
                runners: [
                    runner("type0-od1", route: 0, .registering, name: "type0-aaaaa", started: 3_540),
                    runner("type0-warm1", route: 0, phase, warm: true, name: "type0-wwwww", started: 3_500),
                ],
                free: 1
            )
        }

        #expect(reason(decide(warm: .starting), job: 1) == "served by type0-od1 (registering)")
        #expect(decide(warm: .starting).stops.isEmpty)
        #expect(reason(decide(warm: idle(for: 1)), job: 1) == "served by type0-warm1 (listening)")
        #expect(decide(warm: idle(for: 1)).stops.map(\.runnerID) == ["type0-od1"])
    }

    @Test func aWarmRunnerListeningOnlyByTheFallbackCountsAsStartingTheRunner() {
        let fallback = RunnerPhase.listening(since: now - .seconds(5), fromMarker: false)
        func decide(onDemand phase: RunnerPhase, started: Int) -> PickerDecision {
            pick(
                routes: [route(0, warm: 1, maxRunners: 2)],
                jobs: [job(1, route: 0, age: 200)],
                runners: [
                    runner("type0-od1", route: 0, phase, name: "type0-aaaaa", started: started),
                    runner("type0-warm1", route: 0, fallback, warm: true, name: "type0-wwwww", started: 3_450),
                ],
                free: 0
            )
        }

        #expect(reason(decide(onDemand: idle(for: 1), started: 3_500), job: 1) == "served by type0-od1 (listening)")
        #expect(reason(decide(onDemand: .starting, started: 3_440), job: 1) == "served by type0-od1 (starting)")
        #expect(reason(decide(onDemand: .starting, started: 3_500), job: 1) == "served by type0-warm1 (listening)")
        #expect(reason(decide(onDemand: .registering, started: 3_440), job: 1) == "served by type0-warm1 (listening)")
        #expect(decide(onDemand: .starting, started: 3_500).stops.isEmpty)
    }

    @Test func anOnDemandRunnerOfAnotherRouteAheadOfTheOneServingTheJobIsKept() {
        let routes = [route(0), route(1, type: 1)]
        let decision = pick(
            routes: routes,
            jobs: [job(1, route: 1, age: 60, serving: [0, 1])],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_550),
                runner("type1-od1", route: 1, .cloning, started: 3_590),
            ]
        )

        #expect(reason(decision, job: 1) == "served by type1-od1 (cloning)")
        #expect(decision.stops.isEmpty)

        let behind = pick(
            routes: routes,
            jobs: [job(1, route: 1, age: 60, serving: [0, 1])],
            runners: [
                runner("type0-od1", route: 0, .cloning, started: 3_590),
                runner("type1-od1", route: 1, .booting, started: 3_550),
            ]
        )

        #expect(behind.stops.map(\.runnerID) == ["type0-od1"])
    }

    @Test func anOnDemandRunnerKeptForItsHeadStartStillGoesWhenAnotherJobWaitsForItsSlot() {
        let routes = [route(0), route(1, type: 1), route(2, type: 2)]
        let jobs = [job(1, route: 0, age: 60, serving: [0, 1]), job(3, route: 2, age: 30)]
        let runners = [
            runner("type0-od1", route: 0, .cloning, started: 3_590),
            runner("type1-od1", route: 1, .booting, started: 3_550),
        ]
        let decision = pick(routes: routes, jobs: jobs, runners: runners, holders: [.onDemand("type0-od1"), .onDemand("type1-od1")], free: 0)

        #expect(reason(decision, job: 1) == "served by type0-od1 (cloning)")
        #expect(reason(decision, job: 3) == "no free macOS slot (held by type0-od1, type1-od1)")
        #expect(decision.stops == [PickerDecision.Stop(
            runnerID: "type1-od1",
            kind: .notNeeded,
            reason: "stop type1-od1: no queued job left for it on type1 on work (route 1) (1 queued, 1 booting or idle runners); job 1 goes to type0-od1 (cloning, started 10s ago), not to this one (booting, started 50s ago), while type2 on work (route 2) waits (oldest job 3, 30s)"
        )])

        let alreadyFreeing = pick(
            routes: routes,
            jobs: jobs,
            runners: runners + [runner("type2-od1", route: 2, .removing, started: 3_000)],
            free: 0
        )

        #expect(alreadyFreeing.stops.isEmpty)
    }

    @Test func aWarmRunnerRestartingAfterACleanRunIsSupplyAndAnOnDemandRunnerFurtherAlongKeepsItsJob() {
        let restarting = pick(
            routes: [route(0, warm: 1, maxRunners: 2)],
            jobs: [job(1, route: 0, age: 1)],
            runners: [runner("type0-warm1", route: 0, .chosen, warm: true, started: 3_599)],
            free: 1
        )

        #expect(reason(restarting, job: 1) == "served by type0-warm1 (chosen)")
        #expect(restarting.boots.isEmpty)

        let behind = pick(
            routes: [route(0, warm: 1, maxRunners: 2)],
            jobs: [job(1, route: 0, age: 30)],
            runners: [
                runner("type0-warm1", route: 0, .chosen, warm: true, started: 3_599),
                runner("type0-od1", route: 0, .cloning, started: 3_598),
            ],
            free: 0
        )

        #expect(reason(behind, job: 1) == "served by type0-od1 (cloning)")
        #expect(behind.stops.isEmpty)
    }

    @Test func twoJobsForAWarmRestartAndAnOnDemandBootKeepBothWhicheverIsAhead() {
        for (warmStarted, odStarted, first) in [(3_590, 3_570, "type0-od1"), (3_560, 3_570, "type0-warm1")] {
            let decision = pick(
                routes: [route(0, warm: 1, maxRunners: 2)],
                jobs: [job(1, route: 0, age: 60), job(2, route: 0, age: 30)],
                runners: [
                    runner("type0-warm1", route: 0, .booting, warm: true, started: warmStarted),
                    runner("type0-od1", route: 0, .booting, started: odStarted),
                ],
                free: 0
            )

            #expect(reason(decision, job: 1) == "served by \(first) (booting)")
            #expect(decision.boots.isEmpty)
            #expect(decision.stops.isEmpty)
        }
    }

    @Test func aLinuxRouteWithAWarmRunnerBootsForTheJobsItsRunnersCannotTakeUpToItsCap() {
        let linux = route(0, macOS: false, warm: 1, maxRunners: 3)
        let jobs = [job(1, route: 0, age: 90), job(2, route: 0, age: 60), job(3, route: 0, age: 30)]
        let decision = pick(
            routes: [linux],
            jobs: jobs,
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_550),
                runner("type0-warm1", route: 0, .booting, warm: true, started: 3_580),
            ],
            free: 0
        )

        #expect(reason(decision, job: 1) == "served by type0-od1 (booting)")
        #expect(reason(decision, job: 2) == "served by type0-warm1 (booting)")
        #expect(decision.boots.map(\.job.id) == [3])
        #expect(decision.boots.first?.reason.hasSuffix("oldest unmet job; Linux, 3 of 3") == true)
        #expect(decision.stops.isEmpty)

        let atCap = pick(
            routes: [linux],
            jobs: jobs,
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_550),
                runner("type0-od2", route: 0, .cloning, started: 3_590),
                runner("type0-warm1", route: 0, .listening(since: now, fromMarker: true), warm: true, started: 3_500),
            ],
            free: 0
        )

        #expect(reason(atCap, job: 1) == "served by type0-warm1 (listening)")
        #expect(reason(atCap, job: 2) == "served by type0-od1 (booting)")
        #expect(reason(atCap, job: 3) == "served by type0-od2 (cloning)")
        #expect(atCap.boots.isEmpty)
        #expect(atCap.stops.isEmpty)
    }

    @Test func aRouteAtItsCapAndTheMacOSLimitWithTheWarmRunnerHoldingASlotKeepBothRunners() {
        let decision = pick(
            routes: [route(0, warm: 1, maxRunners: 2), route(1, type: 1)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 0, age: 60), job(3, route: 1, age: 30)],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_550),
                runner("type0-warm1", route: 0, .starting, warm: true, name: "type0-wwwww", started: 3_580),
            ],
            holders: [.warm("type0-warm1"), .onDemand("type0-od1")],
            free: 0
        )

        #expect(reason(decision, job: 1) == "served by type0-od1 (booting)")
        #expect(reason(decision, job: 2) == "served by type0-warm1 (starting)")
        #expect(reason(decision, job: 3) == "no free macOS slot (held by type0-warm1, type0-od1)")
        #expect(decision.boots.isEmpty)
        #expect(decision.stops.isEmpty)

        let thirdJob = pick(
            routes: [route(0, warm: 1, maxRunners: 2)],
            jobs: [job(1, route: 0, age: 90), job(2, route: 0, age: 60), job(4, route: 0, age: 10)],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_550),
                runner("type0-warm1", route: 0, .starting, warm: true, name: "type0-wwwww", started: 3_580),
            ],
            free: 1
        )

        #expect(reason(thirdJob, job: 4) == "type0 on work (route 0) cap 2 reached")
        #expect(thirdJob.boots.isEmpty)
    }

    @Test func aJobCancelledWhileAWarmAndAnOnDemandRunnerBootStopsTheOnDemandOne() {
        let decision = pick(
            routes: [route(0, warm: 1, maxRunners: 2)],
            runners: [
                runner("type0-od1", route: 0, .booting, started: 3_550),
                runner("type0-warm1", route: 0, .starting, warm: true, name: "type0-wwwww", started: 3_580),
            ],
            free: 0
        )

        #expect(decision.stops == [PickerDecision.Stop(
            runnerID: "type0-od1",
            kind: .notNeeded,
            reason: "stop type0-od1: no queued job left for it on type0 on work (route 0) (0 queued, 2 booting or idle runners)"
        )])
    }

    @Test func aWarmRunnerThatIsBootingOrListeningIsSupply() {
        let decision = pick(
            routes: [route(0, warm: 1, maxRunners: 2)],
            jobs: [job(1, route: 0, age: 60), job(2, route: 0, age: 30)],
            runners: [runner("type0-warm1", route: 0, .booting, warm: true)]
        )

        #expect(reason(decision, job: 1) == "served by type0-warm1 (booting)")
        #expect(decision.boots.map(\.job.id) == [2])
    }

    @Test func jobsOfTwoServersInterleaveOldestFirst() {
        let other = "https://api.github.com"
        let decision = pick(
            routes: [route(0), route(1, server: 1)],
            jobs: [
                job(1, route: 0, age: 100),
                job(2, route: 1, age: 300, apiURL: other),
                job(3, route: 0, age: 200),
                job(4, route: 1, age: 50, apiURL: other),
            ]
        )

        #expect(decision.boots.map(\.job.id) == [2, 3])
        #expect(decision.waiting.map(\.jobID) == [1, 4])
    }

    @Test func nothingBootsWhileTheStateFileCannotBeWritten() {
        let decision = pick(routes: [route(0), route(1, macOS: false, maxRunners: 2)], jobs: [job(1, route: 0, age: 30), job(2, route: 1, age: 20)], canRecord: false)

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 1) == "the state file cannot be written")
        #expect(reason(decision, job: 2) == "the state file cannot be written")
    }

    @Test func jobsThatCannotBootAtAllSayWhy() {
        var unmatched = job(3, route: 0, age: 10)
        unmatched = PickerJob(job: unmatched.job, apiURL: apiURL, match: .unmatched(.noLabels), servingRoutes: [])
        let decision = pick(
            routes: [route(0, served: false), route(1, onDemand: false, warm: 1, maxRunners: 1)],
            jobs: [job(1, route: 0, age: 30), job(2, route: 1, age: 20), unmatched]
        )

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 1) == "route type0 on work (route 0) is not served on this Mac (--only)")
        #expect(reason(decision, job: 2) == "route type0 on work (route 1) has no on-demand VMs; it waits for its warm runner")
        #expect(reason(decision, job: 3) == "the job has no labels")
    }

    @Test func bootDelaysDoubleFromOneMinuteToTen() {
        #expect((1...6).map { BootPacing.delay(afterWasted: $0) } == [60, 120, 240, 480, 600, 600].map { Duration.seconds($0) })
        #expect(BootPacing.delay(afterWasted: 0) == .zero)
    }

    @Test func backoffsDoubleFromTenSecondsToFiveMinutesWithJitterOnlyAbove() {
        #expect((1...7).map { BootPacing.backoff(afterFailures: $0, jitter: 0) } == [10, 20, 40, 80, 160, 300, 300].map { Duration.seconds($0) })
        func close(_ lhs: Duration, _ rhs: Duration) -> Bool {
            abs((lhs - rhs) / .seconds(1)) < 0.000_001
        }
        #expect(close(BootPacing.backoff(afterFailures: 1, jitter: 0.05), .milliseconds(10_500)))
        #expect(close(BootPacing.backoff(afterFailures: 6, jitter: 0.5), .seconds(330)))
        #expect(BootPacing.backoff(afterFailures: 2, jitter: -1) == .seconds(20))
    }
}

private let warm1 = MemoryView.Holding(name: "macos-warm1", mb: 8192, kind: .warm)

private func linux(_ index: Int, type: Int = 1, maxRunners: Int = 5, memoryMb: Int = 4096) -> PickerRoute {
    route(index, title: "ubuntu on work (route \(index))", type: type, macOS: false, maxRunners: maxRunners, memoryMb: memoryMb)
}

private func macOS(_ index: Int, type: Int = 0, warm: Int = 0, memoryMb: Int = 8192) -> PickerRoute {
    route(index, title: "macos-26 on work (route \(index))", type: type, warm: warm, memoryMb: memoryMb)
}

private func linuxJob(_ id: Int, route: Int, age: Int) -> PickerJob {
    job(id, route: route, age: age, labels: ["self-hosted", "linux"])
}

struct PickerMemoryTests {
    @Test func theOwnersExampleHoldsASecondMacOSGuestWhileOneAndFourLinuxGuestsFillTheMac() {
        let ubuntu = (1...4).map { MemoryView.Holding(name: "ubuntu-od\($0)", mb: 4096, kind: .onDemand) }
        let decision = pick(
            routes: [macOS(0, warm: 1), linux(1)],
            jobs: [job(9, route: 0, age: 60)],
            runners: (1...4).map { runner("ubuntu-od\($0)", route: 1, .busy, memoryMb: 4096) },
            holders: [.warm("macos-warm1")],
            free: 1,
            memory: memory(free: 0, warm: 8192, holders: [warm1] + ubuntu)
        )

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 9) == "needs 8 GB for macos-26 on work (route 0), but 0 GB of the 24 GB for guests is free (macos-warm1 8 GB, ubuntu-od1 4 GB, ubuntu-od2 4 GB, ubuntu-od3 4 GB, ubuntu-od4 4 GB)")
    }

    @Test func twoLinuxJobsWithSixGBFreeBootOneAndTheOtherWaitsForMemory() {
        let decision = pick(routes: [linux(0)], jobs: [linuxJob(1, route: 0, age: 60), linuxJob(2, route: 0, age: 30)], memory: memory(free: 6144))

        #expect(decision.boots.map(\.job.id) == [1])
        #expect(decision.boots.map(\.memoryMb) == [4096])
        #expect(decision.boots.first?.reason == "boot ubuntu on work (route 0) for job 1 (ios/app, queued 1m): oldest unmet job; Linux, 1 of 5; 2 GB of 24 GB for guests left")
        #expect(reason(decision, job: 2) == "needs 4 GB for ubuntu on work (route 0), but 2 GB of the 24 GB for guests is free")
    }

    @Test func aMacOSBootInTheFirstLoopLeavesLessForTheLinuxLoop() {
        let decision = pick(
            routes: [macOS(0), linux(1)],
            jobs: [linuxJob(1, route: 1, age: 90), linuxJob(2, route: 1, age: 60), job(3, route: 0, age: 30)],
            memory: memory(free: 12288)
        )

        #expect(decision.boots.map(\.job.id) == [3, 1])
        #expect(decision.boots.first?.reason == "boot macos-26 on work (route 0) for job 3 (ios/app, queued 30s): oldest unmet job; 2 of 2 macOS slots free; 4 GB of 24 GB for guests left")
        #expect(reason(decision, job: 2) == "needs 4 GB for ubuntu on work (route 1), but 0 GB of the 24 GB for guests is free")
    }

    @Test func theOldestJobHeldBackOnlyByMemoryKeepsAYoungerJobThatWouldFitFromBooting() {
        let routes = [macOS(0), linux(1)]
        let jobs = [job(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)]
        let held = pick(routes: routes, jobs: jobs, memory: memory(free: 6144))

        #expect(held.boots.isEmpty)
        #expect(reason(held, job: 1) == "needs 8 GB for macos-26 on work (route 0), but 6 GB of the 24 GB for guests is free")
        #expect(reason(held, job: 2) == "waits behind job 1, the oldest job waiting for memory or cores (8 GB for macos-26 on work (route 0))")

        let unheld = pick(routes: routes, jobs: jobs, memory: memory(free: 6144, holdsForOldest: false))

        #expect(unheld.boots.map(\.job.id) == [2])
        #expect(Picker.holdsForOldest)
    }

    @Test func noJobIsHeldForWhenTheOldestWaitsOnMoreThanMemoryOrCanNeverFit() {
        let younger = linuxJob(2, route: 1, age: 30)
        func decide(_ oldest: PickerRoute, free slots: Int = 2, backoff: Bool = false, budget: Int = 24576, warm: Int = 0, foreign: Int = 0) -> PickerDecision {
            let backoffs: [TypeKey: Backoff] = backoff ? [.runnerType(0): Backoff(failures: 1, until: now + .seconds(60), lastError: "boom")] : [:]
            return pick(
                routes: [oldest, linux(1)],
                jobs: [job(1, route: 0, age: 240), younger],
                free: slots,
                typeBackoffs: backoffs,
                memory: memory(budget: budget, free: 6144, warm: warm, foreign: foreign)
            )
        }

        #expect(decide(macOS(0)).boots.isEmpty)
        #expect(decide(macOS(0), free: 0).boots.map(\.job.id) == [2])
        #expect(decide(route(0, title: "macos-26 on work (route 0)", maxRunners: 0, memoryMb: 8192)).boots.map(\.job.id) == [2])
        #expect(decide(macOS(0), backoff: true).boots.map(\.job.id) == [2])
        #expect(decide(route(0, title: "macos-26 on work (route 0)", imageReady: false)).boots.map(\.job.id) == [2])
        #expect(decide(macOS(0, memoryMb: 32768)).boots.map(\.job.id) == [2])
        #expect(decide(macOS(0), foreign: 18432).boots.map(\.job.id) == [2])
    }

    @Test func aSizeAboveTheBudgetOrAboveWhatWarmVMsLeaveBootsNothingAndHoldsNothing() {
        let tooBig = pick(routes: [macOS(0, memoryMb: 32768)], jobs: [job(1, route: 0, age: 60)], memory: memory(free: 24576))

        #expect(tooBig.boots.isEmpty)
        #expect(reason(tooBig, job: 1) == "macos-26 on work (route 0) needs 32 GB, more than the 24 GB for guests on this Mac; it boots nothing until the config changes")

        let besideWarm = pick(
            routes: [macOS(0, memoryMb: 12288)],
            jobs: [job(1, route: 0, age: 60)],
            runners: [runner("ubuntu-od1", route: 1, idle(for: 600), memoryMb: 4096)],
            memory: memory(free: 4096, warm: 16384)
        )

        #expect(besideWarm.boots.isEmpty)
        #expect(besideWarm.stops.isEmpty)
        #expect(reason(besideWarm, job: 1) == "macos-26 on work (route 0) needs 12 GB, but warm VMs hold 16 of the 24 GB for guests; it boots nothing beside them until the config changes")

        let overBudget = pick(routes: [linux(0)], jobs: [linuxJob(1, route: 0, age: 60)], memory: memory(budget: 12288, free: 0, warm: 16384))
        #expect(reason(overBudget, job: 1) == "ubuntu on work (route 0) needs 4 GB, but warm VMs are given 16 GB, more than the 12 GB for guests; it boots nothing beside them until the config changes")
    }

    @Test func anUnknownWarmSizeHoldsEveryOnDemandRouteAndAnUnreadableSizeNamesItsFile() {
        let routes = [macOS(0), linux(1)]
        let jobs = [job(1, route: 0, age: 60), linuxJob(2, route: 1, age: 30)]
        let unknown = pick(routes: routes, jobs: jobs, memory: memory(free: 24576, unknown: ["macos-warm1"]))

        #expect(unknown.boots.isEmpty)
        let one = "waits until the memory size of warm VM macos-warm1 is known, once its image is pulled; set vm.hardware.ramGb on it to count it from the start"
        #expect(reason(unknown, job: 1) == one)
        #expect(reason(unknown, job: 2) == one)
        #expect(reason(pick(routes: routes, jobs: jobs, memory: memory(free: 24576, unknown: ["a", "b"])), job: 1) == "waits until the memory sizes of warm VMs a, b are known, once their images are pulled; set vm.hardware.ramGb on them to count them from the start")

        let countedAsZero = pick(routes: routes, jobs: jobs, memory: memory(free: 24576, unknown: ["macos-warm1"], waitsForWarmSize: false))
        #expect(countedAsZero.boots.map(\.job.id) == [1, 2])
        #expect(Picker.waitsForUnknownWarmSize)

        let path = "/Users/sand/.tart/vms/golden/config.json"
        let unreadable = pick(routes: [route(0, title: "ubuntu on work (route 0)", macOS: false, maxRunners: 2, memoryUnreadable: path)], jobs: [linuxJob(1, route: 0, age: 60)], memory: memory(free: 24576))

        #expect(unreadable.boots.isEmpty)
        #expect(reason(unreadable, job: 1) == "cannot read the memory size of ghcr.io/acme/type0:latest from Tart's config.json (\(path)); set vm.hardware.ramGb on type type0, or host.memory: unlimited")
    }

    @Test func idleRunnersOfAnotherRouteStopOneAPassUntilTheirMemoryCoversTheOldestWaiter() {
        let routes = [macOS(0), linux(1)]
        let jobs = [job(7, route: 0, age: 300)]
        func decide(_ runners: [PickerRunner], free: Int = 0) -> PickerDecision {
            pick(routes: routes, jobs: jobs, runners: runners, memory: memory(free: free, warm: 8192))
        }
        let first = decide([runner("ubuntu-od1", route: 1, idle(for: 90), memoryMb: 4096), runner("ubuntu-od2", route: 1, idle(for: 120), memoryMb: 4096)])

        #expect(first.stops == [PickerDecision.Stop(
            runnerID: "ubuntu-od2",
            kind: .idleWhileRouteWaits,
            reason: "stop ubuntu-od2: idle 2m while macos-26 on work (route 0) waits (oldest job 7, 5m)"
        )])

        let second = decide([runner("ubuntu-od1", route: 1, idle(for: 95), memoryMb: 4096), runner("ubuntu-od2", route: 1, .removing, memoryMb: 4096)])

        #expect(second.stops.map(\.runnerID) == ["ubuntu-od1"])

        #expect(decide([runner("ubuntu-od1", route: 1, idle(for: 90), memoryMb: 4096)]).stops.isEmpty)
        #expect(decide([
            runner("ubuntu-od1", route: 1, idle(for: 90), memoryMb: 4096),
            runner("ubuntu-od2", route: 1, .removing, memoryMb: 4096),
            runner("ubuntu-od3", route: 1, .destroying, memoryMb: 4096),
        ]).stops.isEmpty)
        #expect(decide([runner("ubuntu-od1", route: 1, idle(for: 50), memoryMb: 4096), runner("ubuntu-od2", route: 1, idle(for: 50), memoryMb: 4096)]).stops.isEmpty)
        #expect(decide([runner("ubuntu-od1", route: 1, idle(for: 90), memoryMb: 4096), runner("ubuntu-od2", route: 1, idle(for: 30), memoryMb: 4096)]).stops.isEmpty)
        #expect(decide([runner("ubuntu-od1", route: 1, idle(for: 90), memoryMb: 4096), runner("ubuntu-od2", route: 1, .removing, memoryMb: 4096)], free: 4096).stops.isEmpty)
        #expect(decide([runner("ubuntu-od1", route: 1, idle(for: 200), memoryMb: 0), runner("ubuntu-od2", route: 1, idle(for: 90), memoryMb: 8192)]).stops.map(\.runnerID) == ["ubuntu-od2"])
    }

    @Test func aBootingRunnerKeptForItsHeadStartGoesForAMemoryWaiter() {
        let routes = [linux(0, type: 0), linux(1, type: 1), macOS(2, type: 2)]
        let jobs = [linuxJob(1, route: 0, age: 60), job(3, route: 2, age: 30)]
        var served = jobs[0]
        served = PickerJob(job: served.job, apiURL: apiURL, match: served.match, servingRoutes: [0, 1])
        func decide(free: Int) -> PickerDecision {
            pick(
                routes: routes,
                jobs: [served, jobs[1]],
                runners: [
                    runner("ubuntu-od1", route: 0, .cloning, started: 3_590, memoryMb: 4096),
                    runner("ubuntu2-od1", route: 1, .booting, started: 3_550, memoryMb: 4096),
                ],
                memory: memory(free: free)
            )
        }

        #expect(decide(free: 4096).stops == [PickerDecision.Stop(
            runnerID: "ubuntu2-od1",
            kind: .notNeeded,
            reason: "stop ubuntu2-od1: no queued job left for it on ubuntu on work (route 1) (1 queued, 1 booting or idle runners); job 1 goes to ubuntu-od1 (cloning, started 10s ago), not to this one (booting, started 50s ago), while macos-26 on work (route 2) waits (oldest job 3, 30s)"
        )])
        #expect(decide(free: 2048).stops.isEmpty)
    }

    @Test func theSameStateOverTwoPassesGivesTheSameReason() {
        let decide = {
            pick(routes: [macOS(0), linux(1)], jobs: [job(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)], memory: memory(free: 6144, holders: [warm1]))
        }

        #expect(decide().waiting == decide().waiting)
        #expect(decide().waiting.count == 2)
    }

    @Test func withMemoryNilTheExistingTablesAreUnchanged() {
        let routes = [route(0), route(1, type: 1, macOS: false, maxRunners: 1)]
        let jobs = [job(1, route: 0, age: 60), linuxJob(2, route: 1, age: 30), linuxJob(3, route: 1, age: 10)]
        let decision = pick(routes: routes, jobs: jobs)

        #expect(decision.boots.map(\.memoryMb) == [nil, nil])
        #expect(decision.boots.allSatisfy { !$0.reason.contains("for guests") })
        #expect(reason(decision, job: 3) == "type1 on work (route 1) cap 1 reached")
    }
}

private func live(budget: Int = 22528, free: Int, warm: Int = 0, holders: [MemoryView.Holding] = [], outside: Int?, physical: Int = 24576, reserve: Int = 2048) -> PickerMemory {
    let limit = MemoryLimit(physicalMb: physical, reserveMb: reserve)
    var memory = PickerMemory(budgetMb: budget, freeMb: free, warmMb: warm, holders: holders, ceilingMb: limit.ceilingMb(outsideMb: outside), outsideMb: outside)
    memory.reserveMb = reserve
    return memory
}

struct PickerLiveMemoryTests {
    @Test func useOutsideSandsGuestsAndTheReserveTogetherLowerWhatOnDemandBootsMayTake() {
        let od1 = MemoryView.Holding(name: "ubuntu-od1", mb: 8192, kind: .onDemand)
        let decision = pick(routes: [linux(0, memoryMb: 4301)], jobs: [linuxJob(1, route: 0, age: 60)], memory: live(free: 22528 - 8192, holders: [od1], outside: 10240))

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 1) == "needs 4.2 GB for ubuntu on work (route 0), but 4 GB of the 12 GB for guests now is free (10 GB in use outside sand's guests; ubuntu-od1 8 GB)")

        let quiet = pick(routes: [linux(0, memoryMb: 4301)], jobs: [linuxJob(1, route: 0, age: 60)], memory: live(free: 22528 - 8192, holders: [od1], outside: 9000))
        #expect(quiet.boots.map(\.job.id) == [1])
    }

    @Test func aJobThatOnlyLessOutsideUseCanFitHoldsNobodyBackAndAYoungerJobThatFitsBoots() {
        let decision = pick(
            routes: [macOS(0, memoryMb: 8602), linux(1, memoryMb: 4301)],
            jobs: [job(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)],
            memory: live(free: 22528, outside: 17408)
        )

        #expect(decision.boots.map(\.job.id) == [2])
        #expect(reason(decision, job: 1) == "needs 8.4 GB for macos-26 on work (route 0), but 17 GB is in use outside sand's guests on this Mac, which leaves 5 GB for guests now with host.memory.reserve 2 GB on top; it waits until that drops")
        #expect(decision.stops.isEmpty)
    }

    @Test func warmVMsAreNamedInTheBusyReason() {
        let decision = pick(routes: [macOS(0, warm: 1, memoryMb: 8602)], jobs: [job(1, route: 0, age: 60)], free: 1, memory: live(free: 22528 - 8602, warm: 8602, holders: [.init(name: "macos-warm1", mb: 8602, kind: .warm)], outside: 8192))

        #expect(reason(decision, job: 1) == "needs 8.4 GB for macos-26 on work (route 0), but 8 GB is in use outside sand's guests on this Mac, which leaves 14 GB for guests now with host.memory.reserve 2 GB on top, and 8.4 GB of it is held by VMs that stay; it waits until that drops")
    }

    @Test func littleOutsideUseDecidesAsTheBudgetAloneWhenEverythingFits() {
        let routes = [macOS(0, memoryMb: 8602), linux(1, memoryMb: 4301)]
        let jobs = [job(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30), linuxJob(3, route: 1, age: 20)]
        let without = pick(routes: routes, jobs: jobs, memory: memory(budget: 22528, free: 22528))
        let with = pick(routes: routes, jobs: jobs, memory: live(free: 22528, outside: 0))

        #expect(with.boots.map(\.job.id) == without.boots.map(\.job.id))
        #expect(with.boots.map(\.job.id) == [1, 2, 3])
    }

    @Test func twoBootsInOnePassNeverShareTheMemoryForGuestsNow() {
        let decision = pick(routes: [linux(0, memoryMb: 4301)], jobs: [linuxJob(1, route: 0, age: 60), linuxJob(2, route: 0, age: 30)], memory: live(free: 22528, outside: 14336))

        #expect(decision.boots.map(\.job.id) == [1])
        #expect(decision.boots.first?.reason.hasSuffix("; 3.8 GB of the 8 GB for guests now left") == true)
        #expect(reason(decision, job: 2) == "needs 4.2 GB for ubuntu on work (route 0), but 3.8 GB of the 8 GB for guests now is free (14 GB in use outside sand's guests)")
    }

    @Test func aDriftingFigureKeepsTheSameReasonIdentity() {
        let routes = [macOS(0, memoryMb: 8602)]
        let jobs = [job(1, route: 0, age: 60)]
        let first = pick(routes: routes, jobs: jobs, memory: live(free: 22528, outside: 17408))
        let second = pick(routes: routes, jobs: jobs, memory: live(free: 22528, outside: 17500))
        let firstWait = first.waiting.first { $0.jobID == 1 }
        let secondWait = second.waiting.first { $0.jobID == 1 }

        #expect(firstWait?.reason != secondWait?.reason)
        #expect(firstWait?.key == secondWait?.key)
        #expect(firstWait?.key != nil)
        #expect(pick(routes: routes, jobs: jobs, memory: memory(free: 0)).waiting.first?.key == nil)
    }
}

private func diskView(free: Int, reserve: Int = DiskLimit.defaultReserveBytes, use: Int? = nil, taken: Int = 0, shortCaches: [String: DiskView.CacheVolume] = [:]) -> DiskView {
    DiskView(volume: "/System/Volumes/Data", freeBytes: free, reserveBytes: reserve, shortCacheVolumes: shortCaches, useBytes: use, takenBytes: taken, holdings: DiskHoldings(imagesBytes: taken))
}

private func pickWithDisk(routes: [PickerRoute], jobs: [PickerJob], runners: [PickerRunner] = [], disk: DiskView?) -> PickerDecision {
    Picker.pick(PickerInput(
        now: now,
        date: date,
        routes: routes,
        jobs: jobs,
        runners: runners,
        macOSHolders: [],
        freeMacOSSlots: 2,
        bootDelays: [:],
        typeBackoffs: [:],
        registrationBackoffs: [:],
        blockedScopes: [:],
        notBefore: [:],
        busyRunnerNames: [],
        canRecord: true,
        disk: disk
    ))
}

struct PickerDiskTests {
    private let gib = DiskLimit.bootAllowanceBytes

    @Test func theFloorLetsOneBootThroughAndHoldsTheSecondInTheSamePassWithNoHeadAndNoStops() {
        let jobs = [linuxJob(1, route: 0, age: 90), linuxJob(2, route: 0, age: 60), linuxJob(3, route: 1, age: 30)]
        let runners = [runner("ubuntu-od9", route: 1, idle(for: 300))]
        let decision = pickWithDisk(routes: [linux(0), linux(1, type: 2)], jobs: jobs, runners: runners, disk: diskView(free: DiskLimit.defaultReserveBytes + gib + gib / 2))

        #expect(decision.boots.map(\.job.id) == [1])
        #expect(reason(decision, job: 2) == "needs 1.1 GB of disk to boot ubuntu on work (route 0), but /System/Volumes/Data has 5.5 GB free and host.disk.reserve 5 GB stays free; sand deletes nothing, see sand doctor")
        #expect(decision.waiting.first { $0.jobID == 2 }?.key == "diskFloor /System/Volumes/Data false")
        #expect(decision.stops.allSatisfy { $0.kind == .idleTimeout })
    }

    @Test func aRunnerCacheVolumeThatIsShortHoldsOnlyItsRoutes() {
        let other = linux(1, type: 2)
        var cached = linux(0)
        cached.runnerCache = "/Volumes/Cache/runner"
        let disk = diskView(free: 100 * gib, shortCaches: ["/Volumes/Cache/runner": .init(volume: "/Volumes/Cache", freeBytes: 4_200_000_000)])
        let decision = pickWithDisk(routes: [cached, other], jobs: [linuxJob(1, route: 0, age: 90), linuxJob(2, route: 1, age: 60)], disk: disk)

        #expect(decision.boots.map(\.job.id) == [2])
        #expect(reason(decision, job: 1) == "needs 1.1 GB of disk to boot ubuntu on work (route 0), but /Volumes/Cache has 4.2 GB free for the runner cache and host.disk.reserve 5 GB stays free; sand deletes nothing, see sand doctor")
    }

    @Test func aBudgetShortfallIsAWaitThatNamesWhatSandTakes() {
        let decision = pickWithDisk(routes: [linux(0)], jobs: [linuxJob(1, route: 0, age: 90), linuxJob(2, route: 0, age: 60)], disk: diskView(free: 100 * gib, use: 40 * gib, taken: 38 * gib + gib / 2))

        #expect(decision.boots.map(\.job.id) == [1])
        #expect(reason(decision, job: 2) == "needs 1.1 GB of disk for ubuntu on work (route 0), but sand takes 42.4 GB of the 42.9 GB host.disk.use allows (cached images 41.3 GB, VMs 0 GB, caches 0 GB)")
        #expect(decision.waiting.first { $0.jobID == 2 }?.key == "diskBudget")
    }

    @Test func withoutADiskLimitNothingChanges() {
        let jobs = [linuxJob(1, route: 0, age: 90), linuxJob(2, route: 0, age: 60)]

        #expect(pickWithDisk(routes: [linux(0)], jobs: jobs, disk: nil).boots.map(\.job.id) == [1, 2])
        #expect(pickWithDisk(routes: [linux(0)], jobs: jobs, disk: diskView(free: 100 * gib)).boots.map(\.job.id) == [1, 2])
    }
}

private func cores(budget: Int, free: Int, warm: Int = 0, holders: [MemoryView.Holding] = []) -> PickerCores {
    PickerCores(budget: budget, free: free, warm: warm, holders: holders, source: "(host.cores.use \(budget))")
}

private func pickWithCores(routes: [PickerRoute], jobs: [PickerJob], runners: [PickerRunner] = [], memory: PickerMemory? = nil, cores: PickerCores?) -> PickerDecision {
    Picker.pick(PickerInput(
        now: now,
        date: date,
        routes: routes,
        jobs: jobs,
        runners: runners,
        macOSHolders: [],
        freeMacOSSlots: 2,
        bootDelays: [:],
        typeBackoffs: [:],
        registrationBackoffs: [:],
        blockedScopes: [:],
        notBefore: [:],
        busyRunnerNames: [],
        canRecord: true,
        memory: memory,
        cores: cores
    ))
}

private func linuxCores(_ index: Int, type: Int = 1, cores: Int = 4, memoryMb: Int = 4301) -> PickerRoute {
    var route = linux(index, type: type, memoryMb: memoryMb)
    route.cores = cores
    return route
}

private func coreRunner(_ id: String, route: Int, _ phase: RunnerPhase, cores: Int = 4) -> PickerRunner {
    var runner = runner(id, route: route, phase)
    runner.cores = cores
    return runner
}

struct PickerCoresTests {
    @Test func aCoreBudgetThatIsFullKeepsALinuxJobWaitingAndWithoutOneItBoots() {
        let held = [MemoryView.Holding(name: "macos-warm1", mb: 8602, kind: .warm, cores: 4), MemoryView.Holding(name: "macos-warm2", mb: 8602, kind: .warm, cores: 4)]
        let decision = pickWithCores(routes: [linuxCores(0)], jobs: [linuxJob(1, route: 0, age: 60)], cores: cores(budget: 12, free: 0, warm: 8, holders: held))

        #expect(decision.boots.isEmpty)
        #expect(reason(decision, job: 1) == "needs 4 cores for ubuntu on work (route 0), but 0 of the 12 cores for guests are free (macos-warm1 4, macos-warm2 4)")
        #expect(pickWithCores(routes: [linuxCores(0)], jobs: [linuxJob(1, route: 0, age: 60)], cores: nil).boots.map(\.job.id) == [1])
    }

    @Test func twoBootsInOnePassNeverShareCoresAndTheBootCarriesItsCores() {
        let decision = pickWithCores(routes: [linuxCores(0)], jobs: [linuxJob(1, route: 0, age: 60), linuxJob(2, route: 0, age: 30)], cores: cores(budget: 6, free: 6))

        #expect(decision.boots.map(\.job.id) == [1])
        #expect(decision.boots.map(\.cores) == [4])
        #expect(reason(decision, job: 2) == "needs 4 cores for ubuntu on work (route 0), but 2 of the 6 cores for guests are free")
    }

    @Test func aTypeWithMoreCoresThanTheBudgetBootsNothingMakesNoHeadAndStopsNothing() {
        let decision = pickWithCores(
            routes: [linuxCores(0, cores: 8), linuxCores(1, type: 2, cores: 2)],
            jobs: [linuxJob(1, route: 0, age: 120), linuxJob(2, route: 1, age: 30)],
            runners: [coreRunner("ubuntu-od1", route: 1, idle(for: 120), cores: 2)],
            cores: cores(budget: 6, free: 4)
        )

        #expect(reason(decision, job: 1) == "ubuntu on work (route 0) needs 8 cores, more than the 6 cores for guests on this Mac (host.cores.use 6); it boots nothing until the config changes")
        #expect(decision.waiting.first { $0.jobID == 2 }?.reason.hasPrefix("served by ubuntu-od1") == true)
        #expect(decision.stops.isEmpty)
    }

    @Test func idleRunnersStopForACoresShortfallOnlyWhenTogetherTheyCoverIt() {
        let route = [linuxCores(0, cores: 4), linuxCores(1, type: 2, cores: 2)]
        let job = [linuxJob(1, route: 0, age: 120)]
        let one = pickWithCores(routes: route, jobs: job, runners: [coreRunner("ubuntu-od1", route: 1, idle(for: 120), cores: 2)], cores: cores(budget: 4, free: 1))
        #expect(one.stops.isEmpty)

        let two = pickWithCores(routes: route, jobs: job, runners: [coreRunner("ubuntu-od1", route: 1, idle(for: 120), cores: 2), coreRunner("ubuntu-od2", route: 1, idle(for: 90), cores: 2)], cores: cores(budget: 5, free: 1))
        #expect(two.stops.map(\.runnerID) == ["ubuntu-od1"])
        #expect(two.stops.first?.kind == .idleWhileRouteWaits)
    }

    @Test func oneLineNamesBothAMemoryAndACoresShortfall() {
        let decision = pickWithCores(routes: [linuxCores(0)], jobs: [linuxJob(1, route: 0, age: 60)], memory: memory(budget: 22528, free: 2048), cores: cores(budget: 6, free: 2))

        #expect(reason(decision, job: 1) == "needs 4.2 GB for ubuntu on work (route 0), but 2 GB of the 22 GB for guests is free; it also needs 4 cores, and 2 of the 6 cores for guests are free")
    }
}

struct PickerHostHeadTests {
    @Test func theOldestJobWaitingOnlyForCoresHoldsAYoungerJobThatWouldFit() {
        let routes = [linuxCores(0, cores: 4), linuxCores(1, type: 2, cores: 2)]
        let jobs = [linuxJob(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)]
        let held = pickWithCores(routes: routes, jobs: jobs, runners: [coreRunner("ubuntu-od1", route: 0, .busy, cores: 4)], cores: cores(budget: 6, free: 2))

        #expect(held.boots.isEmpty)
        #expect(reason(held, job: 2) == "waits behind job 1, the oldest job waiting for memory or cores (4 cores for ubuntu on work (route 0))")
    }

    @Test func oneHeadCoversAJobShortOfBothMemoryAndCores() {
        let routes = [linuxCores(0, cores: 4, memoryMb: 8602), linuxCores(1, type: 2, cores: 1, memoryMb: 1075)]
        let jobs = [linuxJob(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)]
        let held = pickWithCores(routes: routes, jobs: jobs, memory: memory(budget: 22528, free: 4096), cores: cores(budget: 6, free: 2))

        #expect(held.boots.isEmpty)
        #expect(reason(held, job: 2) == "waits behind job 1, the oldest job waiting for memory or cores (8.4 GB and 4 cores for ubuntu on work (route 0))")
    }

    @Test func aJobThatWarmVMsLeaveNoCoresForMakesNoHeadAndAYoungerJobBoots() {
        let routes = [linuxCores(0, cores: 4), linuxCores(1, type: 2, cores: 2)]
        let jobs = [linuxJob(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)]
        let decision = pickWithCores(routes: routes, jobs: jobs, cores: cores(budget: 6, free: 2, warm: 4))

        #expect(decision.boots.map(\.job.id) == [2])
        #expect(reason(decision, job: 1)?.contains("but warm VMs hold 4 of the 6 cores for guests") == true)
    }

    @Test func aJobThatFitsOnlyOnceForeignVMsEndMakesNoHead() {
        let routes = [linuxCores(0, cores: 4), linuxCores(1, type: 2, cores: 2)]
        let jobs = [linuxJob(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)]
        var foreign = cores(budget: 6, free: 2)
        foreign.foreign = 4
        let decision = pickWithCores(routes: routes, jobs: jobs, cores: foreign)

        #expect(decision.boots.map(\.job.id) == [2])
    }

    @Test func withoutTheHoldTheYoungerJobBoots() {
        let routes = [linuxCores(0, cores: 4), linuxCores(1, type: 2, cores: 2)]
        let jobs = [linuxJob(1, route: 0, age: 240), linuxJob(2, route: 1, age: 30)]
        var unheld = memory(budget: 1 << 30, free: 1 << 30)
        unheld.holdsForOldest = false
        let decision = pickWithCores(routes: routes, jobs: jobs, memory: unheld, cores: cores(budget: 6, free: 2))

        #expect(decision.boots.map(\.job.id) == [2])
    }
}
