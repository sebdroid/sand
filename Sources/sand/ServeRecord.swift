import Darwin
import Foundation

// What a sand run says of itself while it serves, for sand doctor: serving/<pid>.json under the state folder. It is
// not in serve.lock, whose content every released sand reads as the record of a sand prepare that builds, and several
// runs can hold that lock at once. Each image a reload starts writes it again, and a reload removes it just before it
// replaces the image, so a record never names a program its process no longer runs.
struct ServeRecord: Codable, Sendable, Equatable {
    static let folderName = "serving"

    var pid: Int32
    var processStart: Int
    var version: String
    var program: String
    // What a reload runs, and the content of the program there when this image started.
    var launchPath: String?
    var sha256: String?

    static func directory(stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    static func url(directory: URL, pid: Int32) -> URL {
        directory.appendingPathComponent("\(pid).json")
    }

    func write(directory: URL, calls: StateFileCalls = .system) throws {
        let data = try OnDemandStateStore.encoder().encode(self)
        try StateFile.replace(Self.url(directory: directory, pid: pid).path, with: data, in: directory, calls: calls)
    }

    static func remove(pid: Int32, directory: URL, calls: StateFileCalls = .system) {
        let path = url(directory: directory, pid: pid).path
        guard FileManager.default.fileExists(atPath: path) else {
            return
        }
        try? StateFile.remove(path, in: directory, calls: calls)
    }

    // A kill leaves its record behind, and a later process can take its pid. A record this sand cannot read is kept
    // while its process runs.
    static func removeDead(directory: URL, processStart: (Int32) -> Int? = ToolCacheGuard.processStart, calls: StateFileCalls = .system) {
        for file in files(in: directory) {
            let start = processStart(file.pid)
            guard start == nil || file.record.map({ !isLive($0, pid: file.pid, start: start) }) == true else {
                continue
            }
            try? StateFile.remove(file.url.path, in: directory, calls: calls)
        }
    }

    static func readLive(directory: URL, processStart: (Int32) -> Int? = ToolCacheGuard.processStart) -> [ServeRecord] {
        files(in: directory).compactMap { file in
            file.record.flatMap { isLive($0, pid: file.pid, start: processStart(file.pid)) ? $0 : nil }
        }
    }

    private static func isLive(_ record: ServeRecord, pid: Int32, start: Int?) -> Bool {
        guard record.pid == pid, let start else {
            return false
        }
        return record.processStart == start || record.processStart == 0
    }

    // A <pid>.json.tmp has no record.
    private static func files(in directory: URL) -> [(pid: Int32, url: URL, record: ServeRecord?)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> (pid: Int32, url: URL, record: ServeRecord?)? in
            guard let pid = PidFileName.pid(name) else {
                return nil
            }
            let url = directory.appendingPathComponent(name)
            let record = url.pathExtension == "json" ? (try? Data(contentsOf: url)).flatMap { try? OnDemandStateStore.decoder().decode(ServeRecord.self, from: $0) } : nil
            return (pid: pid, url: url, record: record)
        }.sorted { $0.pid < $1.pid }
    }
}

struct OwnServeRecord: Sendable {
    let record: ServeRecord
    let directory: URL

    init(stateDirectory: URL, program: String, launchPath: String?, sha256: String?) {
        let pid = getpid()
        record = ServeRecord(
            pid: pid, processStart: ToolCacheGuard.processStart(pid) ?? 0, version: SandVersion.current, program: program, launchPath: launchPath, sha256: sha256
        )
        directory = ServeRecord.directory(stateDirectory: stateDirectory)
    }

    func start(logger: Logger) {
        ServeRecord.removeDead(directory: directory)
        do {
            try record.write(directory: directory)
        } catch {
            logger.warning("cannot write \(ServeRecord.url(directory: directory, pid: record.pid).path): \(fileErrorReason(error)); sand doctor takes this run for an older sand")
        }
    }

    // After a replacement of the image that failed, so this image's record stands again.
    func restore() {
        try? record.write(directory: directory)
    }

    func remove() {
        ServeRecord.remove(pid: record.pid, directory: directory)
    }
}

// A sand run that serves on this Mac, as sand doctor finds it: by its record, or, for a sand older than this one, which
// records nothing, by its holding serve.lock open.
struct ServingSand: Equatable, Sendable {
    let pid: Int32
    let record: ServeRecord?
    // The file the process runs, as the kernel names it; read only for a process without a record.
    var executable: String? = nil

    static func find(
        stateDirectory: URL,
        own: Int32 = getpid(),
        processStart: (Int32) -> Int? = ToolCacheGuard.processStart,
        lockHolders: (String) -> [Int32] = ServingSand.lockHolders,
        executable: (Int32) -> String? = LibprocTable.executablePath
    ) -> [ServingSand] {
        let records = ServeRecord.readLive(directory: ServeRecord.directory(stateDirectory: stateDirectory), processStart: processStart).filter { $0.pid != own }
        var found = records.map { ServingSand(pid: $0.pid, record: $0) }
        let root = ToolCacheGuard.root(stateDirectory: stateDirectory)
        let lock = ServeLock.path(root: root)
        // While sand prepare holds serve.lock no run serves, and a run that waits for it opens the file only for a moment.
        if FileManager.default.fileExists(atPath: lock), ServeLock.holder(root: root) == nil {
            let recorded = Set(records.map(\.pid))
            for pid in Set(lockHolders(lock)) where pid != own && !recorded.contains(pid) {
                found.append(ServingSand(pid: pid, record: nil, executable: executable(pid)))
            }
        }
        return found.sorted { $0.pid < $1.pid }
    }

    static func lockHolders(_ path: String) -> [Int32] {
        let target = SystemHostReading.realPath(URL(fileURLWithPath: path))
        let table = LibprocTable()
        return LibprocTable.userPids().filter { table.openPaths($0)?.contains(target) ?? false }
    }
}

struct DoctorVersion: Sendable {
    let version: String
    let launchPath: String?
    let program: String
    // The content of this program, read only when a sand run serves.
    let sha256: String?
    var contentAt: @Sendable (String) -> String? = RunningProgram.sha256(of:)

    static func current(readingContent: Bool) -> DoctorVersion {
        let launchPath = LaunchPath.current()
        return DoctorVersion(
            version: SandVersion.current, launchPath: launchPath, program: LaunchPath.program(launchPath),
            sha256: readingContent ? launchPath.flatMap(RunningProgram.sha256(of:)) : nil
        )
    }

    var line: String {
        Self.line(version: version, program: program)
    }

    static func line(version: String, program: String) -> String {
        "- sand \(version), program \(program)"
    }

    // nil for a sand run that runs this same program.
    func line(for serving: ServingSand) -> String? {
        guard let record = serving.record else {
            let program = serving.executable.map { ", program \($0)" } ?? ""
            let reload = launchPath.map { "; it becomes this version at its next reload if it was started as \($0)" } ?? ""
            return "- sand run pid \(serving.pid) serves as an older sand\(program)\(reload)"
        }
        guard !runsThisProgram(record) else {
            return nil
        }
        return "- sand run pid \(serving.pid) serves as sand \(record.version), program \(record.program)\(reload(record))"
    }

    // By content when both are known, since a dev build and a copy over the file keep the version and the path. Else by
    // the file each path leads to through every link, so that a link and the file it ends at count as one program.
    private func runsThisProgram(_ record: ServeRecord) -> Bool {
        if let sha256, let theirs = record.sha256 {
            return sha256 == theirs
        }
        guard record.version == version else {
            return false
        }
        guard let launchPath, let theirs = record.launchPath else {
            return record.program == program
        }
        return Self.resolved(theirs) == Self.resolved(launchPath)
    }

    private static func resolved(_ path: String) -> String {
        SystemHostReading.realPath(URL(fileURLWithPath: path))
    }

    private func reload(_ record: ServeRecord) -> String {
        guard let path = record.launchPath else {
            return ""
        }
        guard let sha256, let there = contentAt(path) else {
            return "; its next reload runs what \(path) holds then"
        }
        return there == sha256 ? "; it becomes this version at its next reload" : "; its next reload runs \(path), which holds another program than this one"
    }
}
