import Foundation
import Synchronization

enum TartError: LocalizedError {
    case emptyIP
    case invalidListOutput

    var errorDescription: String? {
        switch self {
        case .emptyIP:
            return "tart ip returned no IP address"
        case .invalidListOutput:
            return "tart list returned output that is not a JSON list of VMs"
        }
    }
}

struct PullRefused: Error, CustomStringConvertible {
    let line: String

    var description: String {
        line
    }
}

struct Tart: Sendable {
    enum VMStatus {
        case missing
        case stopped
        case running
        case suspended
    }
    struct ListedVM: Sendable, Equatable {
        let name: String
        let running: Bool
        var suspended = false
    }

    // Tart groups shares by tag. One unnamed share on a tag is the root of that tag's mount; several on one tag must
    // all be named, and a later share silently replaces an earlier one of the same name.
    struct DirectoryMount: Equatable, Sendable {
        let hostPath: String
        let name: String?
        let readOnly: Bool
        var tag: String? = nil

        var runArgument: String {
            var options: [String] = []
            if readOnly {
                options.append("ro")
            }
            if let tag {
                options.append("tag=\(tag)")
            }
            let share = name.map { "\($0):\(hostPath)" } ?? hostPath
            return options.isEmpty ? share : "\(share):" + options.joined(separator: ",")
        }
    }

    // sync=none suits a clone that dies with its VM. A disk whose writes must reach the host's disk goes without it.
    struct Disk: Equatable, Sendable {
        let path: String
        let syncNone: Bool
        var cached = false

        var runArgument: String {
            let options = (syncNone ? ["sync=none"] : []) + (cached ? ["caching=cached"] : [])
            return options.isEmpty ? path : "\(path):\(options.joined(separator: ","))"
        }
    }

    struct RunOptions {
        let directoryMounts: [DirectoryMount]
        let noAudio: Bool
        let noGraphics: Bool
        let noClipboard: Bool
        let nested: Bool
        var rootDiskOpts: String? = nil
        var softnet: Bool = false
        var softnetAllow: [String] = []
        var softnetBlock: [String] = []
        var disks: [Disk] = []
        // tart run --suspendable, which tart suspend needs and which a resume repeats.
        var suspendable = false

        static let `default` = RunOptions(directoryMounts: [], noAudio: false, noGraphics: true, noClipboard: false, nested: false)
    }

    struct Display {
        let width: Int
        let height: Int
        let unit: String?

        var argument: String {
            let suffix = unit.map { $0 } ?? ""
            return "\(width)x\(height)\(suffix)"
        }
    }

    static let pullStatusEvery: Duration = .seconds(30)

    let processRunner: ProcessRunning
    let logger: Logger
    // Refuses a pull that would leave less free than host.disk.reserve.
    var pullGate: HostDisk?
    var clock: DemandClock = .system
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    init(processRunner: ProcessRunning, logger: Logger, pullGate: HostDisk? = nil) {
        self.pullGate = pullGate
        self.processRunner = processRunner
        self.logger = logger
    }

    func prepare(source: String) async throws {
        if try await hasOCI(source: source) {
            return
        }
        try await pull(source: source)
    }

    func pull(source: String) async throws {
        if let pullGate, let refusal = await pullGate.beginPull(source) {
            throw PullRefused(line: refusal)
        }
        let began = clock.instant()
        logger.info("pull \(source) started")
        do {
            try await pullSayingItIsStillGoing(source: source, began: began)
        } catch {
            await pullGate?.endPull(source)
            logger.info("pull \(source) stopped after \(DoctorJobs.describe(clock.instant() - began))")
            throw error
        }
        await pullGate?.endPull(source)
        logger.info("pull \(source) done in \(DoctorJobs.describe(clock.instant() - began))")
    }

    private func pullSayingItIsStillGoing(source: String, began: ContinuousClock.Instant) async throws {
        let output = LastOutputLine()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try await run(arguments: ["pull", source], lines: output.lines, wait: true)
            }
            group.addTask {
                while true {
                    try await self.sleep(Self.pullStatusEvery)
                    try Task.checkCancellation()
                    let tart = output.text.map { "; tart: \($0)" } ?? ""
                    logger.info("pull \(source): \(DoctorJobs.describe(clock.instant() - began)) so far\(tart)")
                }
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    func clone(source: String, name: String) async throws {
        _ = try await run(arguments: ["clone", source, name], wait: true)
    }

    func set(
        name: String,
        cpuCores: Int?,
        memoryMb: Int?,
        display: Display?,
        displayRefit: Bool?,
        diskSizeGb: Int?
    ) async throws {
        var arguments = ["set", name]
        if let cpuCores {
            arguments.append(contentsOf: ["--cpu", String(cpuCores)])
        }
        if let memoryMb {
            arguments.append(contentsOf: ["--memory", String(memoryMb)])
        }
        if let display {
            arguments.append(contentsOf: ["--display", display.argument])
        }
        if let displayRefit {
            arguments.append(displayRefit ? "--display-refit" : "--no-display-refit")
        }
        if let diskSizeGb {
            arguments.append(contentsOf: ["--disk-size", String(diskSizeGb)])
        }
        guard arguments.count > 2 else {
            return
        }
        _ = try await run(arguments: arguments, wait: true)
    }

    @discardableResult
    func run(name: String, options: RunOptions = .default) throws -> ProcessHandle {
        var arguments = ["run", name]
        if options.noGraphics {
            arguments.append("--no-graphics")
        }
        if options.noAudio {
            arguments.append("--no-audio")
        }
        if options.noClipboard {
            arguments.append("--no-clipboard")
        }
        if options.nested {
            arguments.append("--nested")
        }
        if options.suspendable {
            arguments.append("--suspendable")
        }
        if let rootDiskOpts = options.rootDiskOpts {
            arguments.append("--root-disk-opts=\(rootDiskOpts)")
        }
        if options.softnet {
            arguments.append("--net-softnet")
        }
        if !options.softnetAllow.isEmpty {
            arguments.append("--net-softnet-allow=" + options.softnetAllow.joined(separator: ","))
        }
        if !options.softnetBlock.isEmpty {
            arguments.append("--net-softnet-block=" + options.softnetBlock.joined(separator: ","))
        }
        for mount in options.directoryMounts {
            arguments.append("--dir")
            arguments.append(mount.runArgument)
        }
        for disk in options.disks {
            arguments.append("--disk")
            arguments.append(disk.runArgument)
        }
        logger.debug("tart \(arguments.joined(separator: " "))")
        return try processRunner.start(executable: "tart", arguments: arguments)
    }

    /// tart looks an address up in the host's DHCP leases by default. Softnet hands out addresses itself, so a
    /// Softnet VM is never in those leases, and tart answers with an old lease of the same MAC address or with
    /// nothing. Only the guest agent knows the address then.
    func ip(name: String, wait: Int, viaGuestAgent: Bool = false) async throws -> String {
        let resolver = viaGuestAgent ? ["--resolver", "agent"] : []
        let result = try await run(arguments: ["ip", name] + resolver + ["--wait", String(wait)], wait: true)
        let value = result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty {
            throw TartError.emptyIP
        }
        return value
    }

    /// Runs a command in the guest through the Tart guest agent instead of the network. With standard input it passes
    /// `-i`, which streams that input to the command until it ends. The agent logs the command line in the guest, so
    /// anything secret goes on standard input.
    func exec(name: String, command: [String], standardInput: StandardInput? = nil) async throws -> ProcessResult {
        let arguments = ["exec"] + (standardInput == nil ? [] : ["-i"]) + [name] + command
        logger.debug("tart exec \(name) \(command.first ?? "")")
        let result = try await processRunner.run(
            executable: "tart",
            arguments: arguments,
            environment: [:],
            outputLimit: Self.execOutputLimit,
            standardInput: standardInput,
            wait: true
        )
        return result ?? ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    static let execOutputLimit = 64 * 1024

    func stop(name: String, timeout: Int? = nil) async throws {
        var arguments = ["stop", name]
        if let timeout {
            arguments.append(contentsOf: ["--timeout", String(timeout)])
        }
        _ = try await run(arguments: arguments, wait: true)
    }

    // Tart saves the VM's state to disk and its tart run ends; the next tart run of it restores that state.
    func suspend(name: String) async throws {
        _ = try await run(arguments: ["suspend", name], wait: true)
    }

    func delete(name: String) async throws {
        _ = try await run(arguments: ["delete", name], wait: true)
    }

    func isRunning(name: String) async throws -> Bool {
        return try await status(name: name) == .running
    }

    func status(name: String) async throws -> VMStatus {
        guard let vm = try await list().first(where: { $0.name == name }) else {
            return .missing
        }
        return vm.running ? .running : vm.suspended ? .suspended : .stopped
    }

    func list() async throws -> [ListedVM] {
        let result = try await run(arguments: ["list", "--format", "json"], wait: true)
        guard let entries = try? JSONDecoder().decode([TartListEntry].self, from: Data((result?.stdout ?? "").utf8)) else {
            throw TartError.invalidListOutput
        }
        return entries.map { ListedVM(name: $0.name, running: $0.running == true, suspended: $0.state == "suspended") }
    }

    func hasOCI(source: String) async throws -> Bool {
        let result = try await run(arguments: ["list", "--source", "oci", "--quiet"], wait: true)
        let output = result?.stdout ?? ""
        let expected = Self.normalizeOCI(source)
        return output
            .split(separator: "\n")
            .map { Self.normalizeOCI(String($0)) }
            .contains(expected)
    }

    static func normalizeOCI(_ source: String) -> String {
        let prefix = "oci://"
        if source.hasPrefix(prefix) {
            return String(source.dropFirst(prefix.count))
        }
        return source
    }

    private struct TartListEntry: Decodable {
        let name: String
        let running: Bool?
        let state: String?

        private enum CodingKeys: String, CodingKey {
            case name = "Name"
            case running = "Running"
            case state = "State"
        }
    }

    private func run(arguments: [String], lines: OutputLines? = nil, wait: Bool) async throws -> ProcessResult? {
        logger.debug("tart \(arguments.joined(separator: " "))")
        guard let lines else {
            return try await processRunner.run(executable: "tart", arguments: arguments, wait: wait)
        }
        return try await processRunner.run(executable: "tart", arguments: arguments, lines: lines, wait: wait)
    }
}

private final class LastOutputLine: Sendable {
    private let kept = Mutex<String?>(nil)

    var text: String? {
        kept.withLock { $0 }
    }

    // Progress that redraws itself with carriage returns arrives as one line, whose last part is the latest.
    var lines: OutputLines {
        OutputLines { [self] line in
            let parts = line.components(separatedBy: "\r").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let latest = parts.last(where: { !$0.isEmpty }) else {
                return
            }
            kept.withLock { $0 = latest }
        }
    }
}
