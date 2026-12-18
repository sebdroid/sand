import Foundation
import Synchronization

// The parks of one sand run process, for sand doctor: parked/<pid>.json under the state folder, replaced whole after
// every change and removed when the run's setup closes. sand run never reads it, so a park never outlives its process.
final class ParkFile: Sendable {
    static let folderName = "parked"
    static let currentVersion = 1

    struct Contents: Codable, Equatable, Sendable {
        var version = ParkFile.currentVersion
        var pid: Int32
        var parks: [Entry]
    }

    struct Entry: Codable, Equatable, Sendable {
        let kind: String
        let name: String
        let failures: Int
        let lastVM: String
        let lastError: String
        let since: Date
        let until: Date?

        var unit: ParkUnit? {
            ParkUnit(kind: kind, name: name)
        }

        init(unit: ParkUnit, park: Park) {
            kind = unit.kind
            name = unit.name
            failures = park.failures
            lastVM = park.lastVM
            lastError = park.lastError
            since = park.since
            until = park.untilDate
        }

        // until is written as null for a park that lasts until a reload, so the file says so.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(kind, forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(failures, forKey: .failures)
            try container.encode(lastVM, forKey: .lastVM)
            try container.encode(lastError, forKey: .lastError)
            try container.encode(since, forKey: .since)
            try container.encode(until, forKey: .until)
        }

        private enum CodingKeys: String, CodingKey {
            case kind, name, failures, lastVM, lastError, since, until
        }
    }

    let directory: URL
    let pid: Int32
    private let calls: StateFileCalls
    private let closed = Mutex(false)

    init(stateDirectory: URL, pid: Int32 = getpid(), calls: StateFileCalls = .system) {
        directory = Self.directory(stateDirectory: stateDirectory)
        self.pid = pid
        self.calls = calls
    }

    static func directory(stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    var url: URL {
        directory.appendingPathComponent("\(pid).json")
    }

    // Nothing is written once the setup closed, so a park that ends after a reload in this process leaves no file.
    func write(_ parks: [ParkUnit: Park]) throws {
        let entries = parks.map { Entry(unit: $0.key, park: $0.value) }.sorted { ($0.kind, $0.name) < ($1.kind, $1.name) }
        let data = try Self.encoder.encode(Contents(pid: pid, parks: entries))
        try closed.withLock { closed in
            guard !closed else {
                return
            }
            try StateFile.replace(url.path, with: data, in: directory, calls: calls)
        }
    }

    // An exec keeps the pid, so a reload finds the file of the process it replaced under its own name.
    func removeOwn() {
        Self.remove(url, in: directory, calls: calls)
    }

    func close() {
        closed.withLock { closed in
            closed = true
            removeOwn()
        }
    }

    static func removeDead(directory: URL, isRunning: (Int32) -> Bool = DoctorJobs.isRunning, calls: StateFileCalls = .system) {
        for (pid, url) in files(in: directory) where !isRunning(pid) {
            remove(url, in: directory, calls: calls)
        }
    }

    // The files of the sand run processes that still run, in pid order; one that cannot be read is left out.
    static func readLive(directory: URL, isRunning: (Int32) -> Bool = DoctorJobs.isRunning) -> [Contents] {
        files(in: directory).filter { isRunning($0.pid) && $0.url.pathExtension == "json" }.sorted { $0.pid < $1.pid }.compactMap { _, url in
            guard let data = try? Data(contentsOf: url), let contents = try? decoder.decode(Contents.self, from: data),
                  contents.version == currentVersion else {
                return nil
            }
            return contents
        }
    }

    private static func files(in directory: URL) -> [(pid: Int32, url: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            PidFileName.pid(name).map { ($0, directory.appendingPathComponent(name)) }
        }
    }

    private static func remove(_ url: URL, in directory: URL, calls: StateFileCalls) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        try? StateFile.remove(url.path, in: directory, calls: calls)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// <pid>.json, and the <pid>.json.tmp a write leaves when it is killed.
enum PidFileName {
    static func pid(_ name: String) -> Int32? {
        let stem = name.hasSuffix(".json.tmp") ? name.dropLast(".json.tmp".count) : name.hasSuffix(".json") ? name.dropLast(".json".count) : nil
        guard let stem, !stem.isEmpty, stem.allSatisfy({ $0.isASCII && $0.isWholeNumber }) else {
            return nil
        }
        return Int32(stem)
    }
}
