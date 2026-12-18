import Darwin
import Foundation
import Synchronization

// The page counts of host_statistics64(HOST_VM_INFO64) that make up memory macOS cannot take back on demand.
struct HostPages: Sendable, Equatable {
    let internalPages: UInt64
    let purgeablePages: UInt64
    let wiredPages: UInt64
    let compressorPages: UInt64
    let pageSize: UInt64

    // Anonymous memory that is not purgeable, wired memory and the pages the compressor occupies. File cache and
    // purgeable pages are left out, because macOS frees them when it needs to.
    var usedBytes: UInt64 {
        let anonymous = internalPages > purgeablePages ? internalPages - purgeablePages : 0
        return (anonymous + wiredPages + compressorPages) * pageSize
    }
}

// A process of this user that runs a virtual machine for the Virtualization framework.
struct VMProcess: Sendable, Equatable {
    enum Home: Sendable, Equatable {
        // It holds files under Tart's home.
        case tart
        // Its files can be read and none is under Tart's home: a VM of another tool or another Tart home.
        case elsewhere
        // Its files cannot be read, or it holds none, such as a VM being deleted.
        case unknown
    }

    let pid: Int32
    let footprintBytes: UInt64
    let home: Home
}

protocol HostReading: Sendable {
    func pages() -> HostPages?
    func vmProcesses(tartHome: URL) -> [VMProcess]
}

// Memory in use outside sand's guests: what macOS cannot take back, less the footprint of every VM process that may be
// one of Tart's. A guest's footprint holds its compressed and swapped pages at full size, so compressing a guest can
// only lower the figure. It includes macOS itself, other apps, and any host memory a VM takes beyond its footprint.
enum OutsideUse {
    static func mb(pages: HostPages, processes: [VMProcess]) -> Int {
        let guests = processes.filter { $0.home != .elsewhere }.map(\.footprintBytes).reduce(0, +)
        let used = pages.usedBytes
        return used > guests ? Int((used - guests) / 1_048_576) : 0
    }
}

// The live part of the memory limit: how much of the memory for guests is free now, given what is in use outside them.
actor HostLive {
    static let recheckInterval: Duration = .seconds(15)
    static let readingLifetime: Duration = .seconds(1)

    nonisolated let limit: MemoryLimit
    private let reading: HostReading
    private let tartHome: URL
    private let recheck: Duration
    private let lifetime: Duration
    private var last: (at: ContinuousClock.Instant, mb: Int?)?
    private var unreadableWarned = false
    private let logger: Logger

    init(limit: MemoryLimit, reading: HostReading, tartHome: URL, logger: Logger, recheck: Duration = HostLive.recheckInterval, lifetime: Duration = HostLive.readingLifetime) {
        self.limit = limit
        self.reading = reading
        self.tartHome = tartHome
        self.logger = logger
        self.recheck = recheck
        self.lifetime = lifetime
    }

    // Read at most once a second, so a pass and the warm runners that boot in the same second share one reading.
    func outsideMb() -> Int? {
        let now = ContinuousClock.now
        if let last, last.at.duration(to: now) < lifetime {
            return last.mb
        }
        var mb: Int?
        if let pages = reading.pages() {
            mb = OutsideUse.mb(pages: pages, processes: reading.vmProcesses(tartHome: tartHome))
            unreadableWarned = false
        } else if !unreadableWarned {
            unreadableWarned = true
            logger.warning("cannot read this Mac's memory statistics; sand counts only what its guests are given until it can")
        }
        last = (now, mb)
        return mb
    }

    // The memory for guests now, and what is in use outside them when the live check applies to this boot.
    func ceiling(warm: Bool) -> (mb: Int, outsideMb: Int?) {
        guard limit.liveCheck == .all || (limit.liveCheck == .onDemand && !warm), let outside = outsideMb() else {
            return (limit.budgetMb, nil)
        }
        return (limit.ceilingMb(outsideMb: outside), outside)
    }

    // A warm entry that holds its memory waits before its clone while what is in use outside sand's guests leaves too
    // little, and reads again every 15 seconds, since nothing in the ledger changes when that use drops.
    func waitForRoom(_ name: String, mb: Int, cores: Int = 0, budget: MemoryBudget, logger: Logger) async throws {
        var waitedSince: ContinuousClock.Instant?
        while true {
            // An earlier entry that reserved after this one was granted, such as one whose kept VM went, would wait for
            // this entry's memory while this one waits for its reservation, so this one queues again in config order.
            if await !budget.fitsNow(name, mb: mb, ceilingMb: budget.budgetMb) {
                await budget.release(.warm(name))
                try await budget.acquireWarm(name, mb: mb, cores: cores, logger: logger)
                continue
            }
            let now = ceiling(warm: true)
            if await budget.fitsNow(name, mb: mb, ceilingMb: now.mb) {
                if let waitedSince {
                    logger.info("memory in use outside sand's guests dropped; \(name) boots after \(DoctorJobs.describe(waitedSince.duration(to: .now)))")
                }
                return
            }
            if waitedSince == nil, let outside = now.outsideMb {
                waitedSince = .now
                let held = await budget.heldBy(othersThan: name)
                logger.info("waiting before boot: \(MemoryText.describe(outside)) is in use outside sand's guests, which leaves \(MemoryText.describe(now.mb)) for guests with \(limit.reserveText), and \(name) (\(MemoryText.describe(mb))) does not fit beside the \(MemoryText.describe(held)) already held")
            }
            try await Task.sleep(for: recheck)
        }
    }
}

// The VM processes of this user, read from the process table.
protocol VMProcessTable: Sendable {
    // Processes that run the Virtualization framework's VM executable.
    func vmPids() -> [Int32]
    func startTime(_ pid: Int32) -> ProcessStart?
    func footprint(_ pid: Int32) -> UInt64?
    // The paths of its open files, or nil when they cannot be read.
    func openPaths(_ pid: Int32) -> [String]?
}

struct ProcessStart: Sendable, Equatable {
    let seconds: UInt64
    let microseconds: UInt64
}

// The figures behind HostLive, read with Mach and libproc calls that need no privilege and start no process.
final class SystemHostReading: HostReading, Sendable {
    // Each call to mach_host_self() returns a send right, so it is taken once.
    private static let host = mach_host_self()
    private let table: VMProcessTable
    // Only a match under Tart's home is kept: a VM process that does not hold its disk yet reads as another tool's,
    // and is read again until it does.
    private let tartMatches = Mutex<[Int32: ProcessStart]>([:])

    init(table: VMProcessTable = LibprocTable()) {
        self.table = table
    }

    func pages() -> HostPages? {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(Self.host, HOST_VM_INFO64, $0, &count) }
        }
        var pageSize = vm_size_t()
        guard result == KERN_SUCCESS, host_page_size(Self.host, &pageSize) == KERN_SUCCESS else {
            return nil
        }
        return HostPages(
            internalPages: UInt64(info.internal_page_count),
            purgeablePages: UInt64(info.purgeable_count),
            wiredPages: UInt64(info.wire_count),
            compressorPages: UInt64(info.compressor_page_count),
            pageSize: UInt64(pageSize)
        )
    }

    func vmProcesses(tartHome: URL) -> [VMProcess] {
        let home = Self.realPath(tartHome) + "/"
        var matched: [Int32: ProcessStart] = [:]
        let processes = table.vmPids().compactMap { pid -> VMProcess? in
            guard let start = table.startTime(pid) else {
                return nil
            }
            let kind: VMProcess.Home
            if tartMatches.withLock({ $0[pid] }) == start {
                kind = .tart
            } else {
                kind = Self.home(paths: table.openPaths(pid), tartHome: home)
            }
            if kind == .tart {
                matched[pid] = start
            }
            return VMProcess(pid: pid, footprintBytes: table.footprint(pid) ?? 0, home: kind)
        }
        tartMatches.withLock { $0 = matched }
        return processes
    }

    // From the paths of the process's open files, as lsof shows them. Device files such as /dev/null say nothing
    // about where a VM lives.
    static func home(paths: [String]?, tartHome: String) -> VMProcess.Home {
        let files = (paths ?? []).filter { !$0.isEmpty && !$0.hasPrefix("/dev/") }
        if files.contains(where: { $0.hasPrefix(tartHome) }) {
            return .tart
        }
        return files.isEmpty ? .unknown : .elsewhere
    }

    // The path the kernel reports for open files: URL.resolvingSymlinksInPath drops a leading /private, realpath keeps it.
    static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else {
            return url.standardizedFileURL.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

// The process table as libproc reports it for this user.
struct LibprocTable: VMProcessTable {
    private static let vmProcessName = "com.apple.Virtualization.VirtualMachine"

    func vmPids() -> [Int32] {
        Self.userPids().filter { Self.executableName($0) == Self.vmProcessName }
    }

    static func userPids() -> [Int32] {
        let uid = getuid()
        let size = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard size > 0 else {
            return []
        }
        // Room for processes that start between the two calls.
        var pids = [Int32](repeating: 0, count: Int(size) / MemoryLayout<Int32>.size + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else {
            return []
        }
        return Array(pids.prefix(Int(filled) / MemoryLayout<Int32>.size)).filter { $0 > 0 }
    }

    // Asked of every process of the user, so the name is cut from the path as text: URL(fileURLWithPath:) would stat
    // each path to learn whether it is a folder.
    static func executableName(_ pid: Int32) -> String? {
        executablePath(pid).map { path in path.split(separator: "/").last.map(String.init) ?? path }
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else {
            return nil
        }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    func startTime(_ pid: Int32) -> ProcessStart? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return ProcessStart(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    func footprint(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    func openPaths(_ pid: Int32) -> [String]? {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else {
            return nil
        }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let filled = descriptors.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else {
            return nil
        }
        return descriptors.prefix(Int(filled) / stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }.compactMap { descriptor in
            var vnode = vnode_fdinfowithpath()
            let vnodeSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, vnodeSize) == vnodeSize else {
                return nil
            }
            return withUnsafeBytes(of: vnode.pvip.vip_path) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
    }
}
