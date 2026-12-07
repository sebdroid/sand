import Compression
import CryptoKit
import Foundation

struct ArchiveFailure: Error, Equatable, LocalizedError {
    let reason: String

    var errorDescription: String? {
        reason
    }
}

// A .tar.gz decompressed as a stream: nothing is unpacked, and `consume` gets the bytes until it returns true.
enum GzipStream {
    static func read(_ archive: URL, consume: (UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: archive)
        } catch {
            throw ArchiveFailure(reason: "cannot open the archive (\(fileErrorReason(error)))")
        }
        defer { try? handle.close() }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ArchiveFailure(reason: "cannot start a decompressor")
        }
        defer { compression_stream_destroy(stream) }
        let capacity = 1 << 16
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { output.deallocate() }
        var first = true
        while true {
            var chunk: Data
            do {
                chunk = try handle.read(upToCount: capacity) ?? Data()
            } catch {
                throw ArchiveFailure(reason: "cannot read the archive (\(fileErrorReason(error)))")
            }
            let atEnd = chunk.isEmpty
            if first {
                first = false
                chunk = chunk.dropFirst(try headerLength(chunk))
            }
            var ended = false
            let stopped: Bool = try chunk.withUnsafeBytes { raw in
                stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(output)
                stream.pointee.src_size = raw.count
                while true {
                    stream.pointee.dst_ptr = output
                    stream.pointee.dst_size = capacity
                    let status = compression_stream_process(stream, atEnd ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    guard status != COMPRESSION_STATUS_ERROR else {
                        throw ArchiveFailure(reason: "the archive is not a valid gzip stream")
                    }
                    let produced = capacity - stream.pointee.dst_size
                    if produced > 0, try consume(UnsafeBufferPointer(start: output, count: produced)) {
                        return true
                    }
                    if status == COMPRESSION_STATUS_END {
                        ended = true
                        return false
                    }
                    if stream.pointee.src_size == 0, stream.pointee.dst_size > 0 {
                        return false
                    }
                }
            }
            if stopped || ended || atEnd {
                return
            }
        }
    }

    static func headerLength(_ data: Data) throws -> Int {
        let bytes = [UInt8](data.prefix(1 << 16))
        guard bytes.count >= 10, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
            throw ArchiveFailure(reason: "the archive is not gzip-compressed")
        }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 {
            guard index + 2 <= bytes.count else {
                throw ArchiveFailure(reason: "the archive's gzip header is cut short")
            }
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            while index < bytes.count, bytes[index] != 0 {
                index += 1
            }
            index += 1
        }
        if flags & 0x02 != 0 {
            index += 2
        }
        guard index <= bytes.count else {
            throw ArchiveFailure(reason: "the archive's gzip header is cut short")
        }
        return index
    }
}

// The fields of a 512-byte tar header, with the long names of GNU 'L' entries and pax 'x' records.
enum TarHeader {
    static func size(_ header: [UInt8]) -> Int {
        let field = header[124..<136]
        if let first = field.first, first & 0x80 != 0 {
            return field.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        }
        let digits = field.prefix { $0 != 0 && $0 != 0x20 }.drop { $0 == 0x20 }
        return Int(String(decoding: digits, as: UTF8.self), radix: 8) ?? 0
    }

    static func path(_ header: [UInt8]) -> String {
        let name = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
        guard header[257..<262].elementsEqual(Array("ustar".utf8)) else {
            return name
        }
        let prefix = String(decoding: header[345..<500].prefix { $0 != 0 }, as: UTF8.self)
        return prefix.isEmpty ? name : prefix + "/" + name
    }

    static func paxPath(_ data: [UInt8]) -> String? {
        for record in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let space = record.firstIndex(of: " ") else {
                continue
            }
            let pair = record[record.index(after: space)...]
            if pair.hasPrefix("path=") {
                return String(pair.dropFirst("path=".count))
            }
        }
        return nil
    }

    static func longName(_ data: [UInt8], pax: Bool) -> String? {
        pax ? paxPath(data) : String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func isRegularFile(_ header: [UInt8]) -> Bool {
        header[156] == 0 || header[156] == UInt8(ascii: "0")
    }
}

// A tar stream walked header by header: each regular file is announced with its path without a leading ./, then its
// bytes in pieces, then its end. GNU long names and pax paths are followed.
struct TarStream {
    private(set) var finished = false
    private var pending: [UInt8] = []
    private var remaining = 0
    private var padding = 0
    private var inFile = false
    private var nameData: [UInt8]?
    private var nameIsPax = false
    private var nextName: String?

    static func normalized(_ path: String) -> String {
        var name = Substring(path)
        while name.hasPrefix("./") {
            name = name.dropFirst(2)
        }
        return String(name)
    }

    mutating func feed(
        _ bytes: UnsafeBufferPointer<UInt8>, file: (String) -> Void, data: (UnsafeBufferPointer<UInt8>) -> Void, ended: () -> Void
    ) {
        var index = 0
        while index < bytes.count, !finished {
            if remaining > 0 {
                let step = min(remaining, bytes.count - index)
                let slice = UnsafeBufferPointer(rebasing: bytes[index..<(index + step)])
                if inFile {
                    data(slice)
                } else if nameData != nil {
                    nameData?.append(contentsOf: slice)
                }
                remaining -= step
                index += step
                if remaining == 0 {
                    entryEnded(ended)
                }
                continue
            }
            if padding > 0 {
                let step = min(padding, bytes.count - index)
                padding -= step
                index += step
                continue
            }
            let step = min(512 - pending.count, bytes.count - index)
            pending.append(contentsOf: bytes[index..<(index + step)])
            index += step
            if pending.count == 512 {
                let header = pending
                pending.removeAll(keepingCapacity: true)
                start(header, file: file, ended: ended)
            }
        }
    }

    private mutating func start(_ header: [UInt8], file: (String) -> Void, ended: () -> Void) {
        if header.allSatisfy({ $0 == 0 }) {
            finished = true
            return
        }
        let size = TarHeader.size(header)
        remaining = size
        padding = (512 - size % 512) % 512
        switch header[156] {
        case UInt8(ascii: "L"), UInt8(ascii: "x"):
            nameData = []
            nameIsPax = header[156] == UInt8(ascii: "x")
        default:
            let path = Self.normalized(nextName ?? TarHeader.path(header))
            nextName = nil
            if TarHeader.isRegularFile(header), !path.isEmpty {
                inFile = true
                file(path)
            }
        }
        if size == 0 {
            entryEnded(ended)
        }
    }

    private mutating func entryEnded(_ ended: () -> Void) {
        if let data = nameData {
            nameData = nil
            nextName = TarHeader.longName(data, pax: nameIsPax)
            return
        }
        if inFile {
            inFile = false
            ended()
        }
    }
}

// The SHA-256 of every regular file in a .tar.gz, by its path without a leading ./, read while it is streamed. An
// AppleDouble ._ entry is left out: macOS tar makes it the extended attributes of the file it belongs to, so it never
// lands in a folder a macOS builder unpacks the archive into.
enum TarFileHashes {
    static func read(archive: URL) throws -> [String: String] {
        var stream = TarStream()
        var hashes: [String: String] = [:]
        var current: (path: String, hasher: SHA256)?
        try GzipStream.read(archive) { bytes in
            stream.feed(bytes, file: { path in
                current = path.split(separator: "/").last?.hasPrefix("._") == true ? nil : (path, SHA256())
            }, data: { slice in
                current?.hasher.update(bufferPointer: UnsafeRawBufferPointer(slice))
            }, ended: {
                if let (path, hasher) = current {
                    hashes[path] = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                }
                current = nil
            })
            return stream.finished
        }
        return hashes
    }
}

enum TarFiles {
    // Every regular file's path, and the contents of those `wanted` picks, each at most `limit` bytes.
    static func read(archive: URL, limit: Int = 1 << 20, wanted: (String) -> Bool) throws -> (paths: [String], contents: [String: Data]) {
        var stream = TarStream()
        var paths: [String] = []
        var contents: [String: Data] = [:]
        var current: (path: String, data: Data)?
        var tooLarge: String?
        try GzipStream.read(archive) { bytes in
            stream.feed(bytes, file: { path in
                paths.append(path)
                current = wanted(path) ? (path, Data()) : nil
            }, data: { slice in
                guard current != nil else {
                    return
                }
                current?.data.append(contentsOf: slice)
                if (current?.data.count ?? 0) > limit {
                    tooLarge = current?.path
                    current = nil
                }
            }, ended: {
                if let (path, data) = current {
                    contents[path] = data
                }
                current = nil
            })
            return stream.finished
        }
        if let tooLarge {
            throw ArchiveFailure(reason: "\(tooLarge) in the archive is larger than \(limit) bytes")
        }
        return (paths, contents)
    }

    // Writes one regular file of the archive to `destination`, with the mode given.
    static func extract(archive: URL, path: String, to destination: URL, mode: mode_t = 0o755) throws {
        var stream = TarStream()
        var output: FileHandle?
        var found = false
        var failure: Error?
        try GzipStream.read(archive) { bytes in
            stream.feed(bytes, file: { name in
                guard name == path, !found, failure == nil else {
                    return
                }
                do {
                    try? FileManager.default.removeItem(at: destination)
                    guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: mode]) else {
                        throw ArchiveFailure(reason: "cannot make \(destination.path)")
                    }
                    output = try FileHandle(forWritingTo: destination)
                    found = true
                } catch {
                    failure = error
                }
            }, data: { slice in
                guard let handle = output else {
                    return
                }
                do {
                    try handle.write(contentsOf: UnsafeRawBufferPointer(slice))
                } catch {
                    failure = error
                    output = nil
                }
            }, ended: {
                try? output?.close()
                output = nil
            })
            return stream.finished || failure != nil || (found && output == nil)
        }
        try? output?.close()
        if let failure {
            throw failure
        }
        guard found else {
            throw ArchiveFailure(reason: "the archive holds no \(path)")
        }
    }
}
