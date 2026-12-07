import Foundation
import Synchronization

// How many failed VMs in a row park a unit, and for how long. after nil never parks; duration nil parks until the
// config is reloaded or sand restarts.
struct ParkRule: Sendable, Equatable {
    static let standard = ParkRule(after: 3, duration: nil)

    let after: Int?
    let duration: Duration?

    init(after: Int?, duration: Duration?) {
        self.after = after
        self.duration = duration
    }

    // nil when either value is not one the keys accept.
    init?(after: String?, for duration: String?) {
        let count: Int?
        switch after?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil:
            count = Self.standard.after
        case "never":
            count = nil
        case let text?:
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isWholeNumber }), let number = Int(text), number > 0 else {
                return nil
            }
            count = number
        }
        let length: Duration?
        switch duration?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil, "reload":
            length = nil
        case let text?:
            guard let interval = ConfigDuration(text) else {
                return nil
            }
            length = .seconds(interval.seconds)
        }
        self.init(after: count, duration: length)
    }
}

// What one count of failed VMs belongs to. A runner type counts once on this Mac, across its warm and on-demand VMs
// and every server that offers it; a script entry counts apart from its type. A runner type's VMs whose run.sh never
// listened count toward the type on that one server instead, since the server can be the cause.
enum ParkUnit: Hashable, Sendable {
    case runnerType(String)
    case route(type: String, server: String)
    case runner(String)
    case script(String)

    // Types are named ignoring case, as offers and labels name them.
    static func runnerType(named name: String) -> ParkUnit {
        .runnerType(name.lowercased())
    }

    static func route(typeNamed name: String, server: String) -> ParkUnit {
        .route(type: name.lowercased(), server: server)
    }

    var label: String {
        switch self {
        case .runnerType(let name):
            return "runner type \(name)"
        case let .route(type, server):
            return "runner type \(type) on \(server)"
        case .runner(let name):
            return "runners entry \(name)"
        case .script(let name):
            return "script entry \(name)"
        }
    }

    var kind: String {
        switch self {
        case .runnerType:
            return "runnerType"
        case .route:
            return "route"
        case .runner:
            return "runner"
        case .script:
            return "script"
        }
    }

    var name: String {
        switch self {
        case .runnerType(let name), .runner(let name), .script(let name):
            return name
        case let .route(type, server):
            return "\(type) on \(server)"
        }
    }

    init?(kind: String, name: String) {
        switch kind {
        case "runnerType":
            self = .runnerType(name)
        case "route":
            guard let on = name.range(of: " on ") else {
                return nil
            }
            self = .route(type: String(name[..<on.lowerBound]), server: String(name[on.upperBound...]))
        case "runner":
            self = .runner(name)
        case "script":
            self = .script(name)
        default:
            return nil
        }
    }
}

// Which count a failed VM feeds: none before its VM exists or after it served, its unit's for a failure of the VM
// itself, and its route's when run.sh never listened.
enum ParkCount: Sendable, Equatable {
    case uncounted
    case vm
    case listen
}

struct Park: Sendable, Equatable {
    let failures: Int
    let lastVM: String
    let lastError: String
    let since: Date
    let until: ContinuousClock.Instant?
    let untilDate: Date?
}

extension Config {
    // Only the units sand serves get a rule, so one that --only leaves out is never counted.
    func parkRules(only: [String]) -> [ParkUnit: ParkRule] {
        var rules: [ParkUnit: ParkRule] = [:]
        let types = resolvedRunnerTypes
        for route in routes() where Config.serves(route.name, only: only) {
            if case let .runnerType(type, _, _) = route.source {
                let rule = types[type].park ?? .standard
                rules[.runnerType(named: types[type].name)] = rule
                rules[.route(typeNamed: types[type].name, server: route.server)] = rule
            }
        }
        for runner in runners where Config.serves(runner.name, only: only) {
            rules[.runner(runner.name)] = runner.park ?? .standard
        }
        for runner in scriptRunners() where Config.serves(script[runner.entryIndex].name, only: only) {
            rules[.script(script[runner.entryIndex].name)] = runner.config.park ?? .standard
        }
        return rules
    }
}

enum ParkText {
    static let reload = "the config is reloaded (pkill -HUP -x sand) or sand restarts"
    static let untilReload = "until the config is reloaded or sand restarts"

    // The first line that is not empty, at most 200 characters.
    static func short(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.count > 200 ? String(line.prefix(200)) + "..." : line
    }

    static func failedVMs(_ count: Int) -> String {
        count == 1 ? "1 failed VM in a row" : "\(count) failed VMs in a row"
    }

    static func cause(_ park: Park) -> String {
        "after \(failedVMs(park.failures)) (last \(park.lastVM), \(park.lastError))"
    }

    static func parked(_ unit: ParkUnit, park: Park, duration: Duration?, again: Bool) -> String {
        let cause = Self.cause(park)
        guard let duration, let untilDate = park.untilDate else {
            return "\(unit.label) is parked \(cause); it boots nothing until \(reload)"
        }
        let parked = again ? "parked again" : "parked"
        return "\(unit.label) is \(parked) for \(DoctorJobs.describe(duration)), until \(moment(untilDate, now: park.since)), \(cause); it boots nothing until then, or until \(reload)"
    }

    // A park can last days, so a time on another day than now (in UTC) carries its date.
    static func moment(_ date: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: date)
        let time = DoctorJobs.clockTime(date)
        return day == formatter.string(from: now) ? time : "\(day) \(time)"
    }

    static func ended(_ unit: ParkUnit, duration: Duration, failures: Int) -> String {
        "\(unit.label): its park of \(DoctorJobs.describe(duration)) ended; it boots again, and its next failure parks it again (\(failedVMs(failures)) so far)"
    }

    // how is "printed Listening for Jobs", "took a job", "passed its health check" or "'s command exited 0".
    static func lifted(_ unit: ParkUnit, vm: String, how: String) -> String {
        "\(unit.label) is no longer parked: \(vm)\(how.hasPrefix("'") ? "" : " ")\(how)"
    }

    static func lifted(_ unit: ParkUnit, reason: String) -> String {
        "\(unit.label) is no longer parked: \(reason)"
    }

    static func secretsLoaded(_ names: [String]) -> String {
        let settings = ConfigValidator.prose(names.map { "secrets.\($0)" })
        return names.count == 1 ? "a new value of \(settings) was loaded without a reload" : "new values of \(settings) were loaded without a reload"
    }
}

// The count of failed VMs per unit and the units it parked, in memory only: a reload or a restart starts a new book.
actor TypeParks {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private struct Count {
        var failures = 0
        var park: Park?
        // Told apart so that a timer whose park was lifted in the meantime leaves the next park alone.
        var parkID = 0
        var timer: Task<Void, Never>?
        // A timed park of this run of failures ended, so the next one parks it again.
        var timedParkEnded = false
    }

    private let rules: [ParkUnit: ParkRule]
    private let clock: DemandClock
    private let sleep: Sleep
    private let file: ParkFile?
    private let logger: Logger
    private var counts: [ParkUnit: Count] = [:]
    private var waiters: [ParkUnit: [UUID: CheckedContinuation<Void, Error>]] = [:]
    private var fileWarned = false

    init(
        rules: [ParkUnit: ParkRule],
        clock: DemandClock = .system,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        file: ParkFile?,
        logger: Logger
    ) {
        self.rules = rules
        self.clock = clock
        self.sleep = sleep
        self.file = file
        self.logger = logger
    }

    // Returns the park when the unit is parked after this failure, whether it was parked by it or before it.
    func failed(_ unit: ParkUnit, vm: String, error: String) -> Park? {
        guard let rule = rules[unit] else {
            return nil
        }
        var count = counts[unit, default: Count()]
        count.failures += 1
        counts[unit] = count
        if let park = count.park {
            return park
        }
        guard let after = rule.after, count.failures >= after else {
            return nil
        }
        let date = clock.date()
        let park = Park(
            failures: count.failures,
            lastVM: vm,
            lastError: ParkText.short(error),
            since: date,
            until: rule.duration.map { clock.instant() + $0 },
            untilDate: rule.duration.map { date.addingTimeInterval(Self.seconds($0)) }
        )
        count.park = park
        count.parkID += 1
        logger.warning(ParkText.parked(unit, park: park, duration: rule.duration, again: count.timedParkEnded))
        if let duration = rule.duration {
            let id = count.parkID
            let sleep = sleep
            count.timer = Task { [weak self] in
                guard (try? await sleep(duration)) != nil else {
                    return
                }
                await self?.endTimedPark(unit, id: id)
            }
        }
        counts[unit] = count
        writeFile()
        return park
    }

    // The caller passes only a VM's first success, which ParkTicket sees to.
    func succeeded(_ unit: ParkUnit, vm: String, how: String) {
        clear(unit, line: ParkText.lifted(unit, vm: vm, how: how))
    }

    // Resets the count and lifts the park for a reason that is not a VM, such as a secret loaded in place.
    func lift(_ unit: ParkUnit, reason: String) {
        clear(unit, line: ParkText.lifted(unit, reason: reason))
    }

    func park(of unit: ParkUnit) -> Park? {
        counts[unit]?.park
    }

    func all() -> [ParkUnit: Park] {
        counts.compactMapValues(\.park)
    }

    func waiting(for unit: ParkUnit) -> Int {
        waiters[unit]?.count ?? 0
    }

    // Returns once the unit is no longer parked; throws CancellationError on a stop.
    func waitUntilClear(_ unit: ParkUnit) async throws {
        guard counts[unit]?.park != nil else {
            return
        }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[unit, default: [:]][id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(unit, id: id) }
        }
    }

    private func cancelWaiter(_ unit: ParkUnit, id: UUID) {
        waiters[unit]?.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func clear(_ unit: ParkUnit, line: String) {
        guard rules[unit] != nil else {
            return
        }
        var count = counts[unit, default: Count()]
        let wasParked = count.park != nil
        count.failures = 0
        count.timedParkEnded = false
        count.park = nil
        count.parkID += 1
        count.timer?.cancel()
        count.timer = nil
        counts[unit] = count
        guard wasParked else {
            return
        }
        logger.info(line)
        resumeWaiters(unit)
        writeFile()
    }

    // The count stays, so the unit's next failure parks it again.
    private func endTimedPark(_ unit: ParkUnit, id: Int) {
        guard var count = counts[unit], count.parkID == id, count.park != nil, let duration = rules[unit]?.duration else {
            return
        }
        count.park = nil
        count.timer = nil
        count.timedParkEnded = true
        counts[unit] = count
        logger.info(ParkText.ended(unit, duration: duration, failures: count.failures))
        resumeWaiters(unit)
        writeFile()
    }

    private func resumeWaiters(_ unit: ParkUnit) {
        for continuation in (waiters.removeValue(forKey: unit) ?? [:]).values {
            continuation.resume()
        }
    }

    private func writeFile() {
        guard let file else {
            return
        }
        do {
            try file.write(all())
        } catch {
            guard !fileWarned else {
                return
            }
            fileWarned = true
            logger.warning("cannot write the parked runner types for sand doctor to \(file.url.path): \(error.localizedDescription)")
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

// One VM's reports to the book: only its first success counts, and nothing it does after that success counts as a
// failure, since it has shown that its unit works. The success clears its route's count too.
final class ParkTicket: Sendable {
    let unit: ParkUnit
    let listenUnit: ParkUnit
    let vm: String
    private let parks: TypeParks
    private let served = Mutex(false)

    init(parks: TypeParks, unit: ParkUnit, listenUnit: ParkUnit? = nil, vm: String) {
        self.parks = parks
        self.unit = unit
        self.listenUnit = listenUnit ?? unit
        self.vm = vm
    }

    var hasSucceeded: Bool {
        served.withLock { $0 }
    }

    // nil without a report once the VM succeeded.
    func failed(_ error: String, counts: ParkCount = .vm) async -> Park? {
        guard !hasSucceeded else {
            return nil
        }
        switch counts {
        case .uncounted:
            return nil
        case .vm:
            return await parks.failed(unit, vm: vm, error: error)
        case .listen:
            return await parks.failed(listenUnit, vm: vm, error: error)
        }
    }

    func succeeded(_ how: String) async {
        let first = served.withLock { served -> Bool in
            defer { served = true }
            return !served
        }
        guard first else {
            return
        }
        await parks.succeeded(unit, vm: vm, how: how)
        if listenUnit != unit {
            await parks.succeeded(listenUnit, vm: vm, how: how)
        }
    }
}
