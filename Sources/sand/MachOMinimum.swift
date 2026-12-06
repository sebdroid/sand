import Compression
import Foundation

// The oldest macOS a tool build runs on, as its main binary declares it (LC_BUILD_VERSION, which dyld enforces), read
// from the .tar.gz while it is streamed: no tool runs and nothing is unpacked.
enum MachOMinimum {
    struct Failure: Error, Equatable, LocalizedError {
        let reason: String

        var errorDescription: String? {
            reason
        }
    }

    // Python's builds are installer packages, whose payload is not opened: python.org states their minimum.
    static func binary(of tool: ToolCacheBuildSpec.Tool) -> String? {
        switch tool {
        case .node: "bin/node"
        case .go: "bin/go"
        case .ruby: "bin/ruby"
        case .python: nil
        }
    }

    // "macOS 10.13 and later" up to 3.13, "10.15 and later" from 3.14: below every macOS Tart runs either way.
    static func python(_ version: String) -> String {
        let numbers = parts(version)
        return numbers.count >= 2 && (numbers[0], numbers[1]) >= (3, 14) ? "10.15" : "10.13"
    }

    static func read(archive: URL, binary: String) throws -> String {
        var reader = TarReader(binary: binary)
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: archive)
        } catch {
            throw Failure(reason: "cannot open the archive (\(fileErrorReason(error)))")
        }
        defer { try? handle.close() }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw Failure(reason: "cannot start a decompressor")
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
                throw Failure(reason: "cannot read the archive (\(fileErrorReason(error)))")
            }
            let atEnd = chunk.isEmpty
            if first {
                first = false
                chunk = chunk.dropFirst(try gzipHeaderLength(chunk))
            }
            var ended = false
            let found: String? = try chunk.withUnsafeBytes { raw in
                stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(output)
                stream.pointee.src_size = raw.count
                while true {
                    stream.pointee.dst_ptr = output
                    stream.pointee.dst_size = capacity
                    let status = compression_stream_process(stream, atEnd ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    guard status != COMPRESSION_STATUS_ERROR else {
                        throw Failure(reason: "the archive is not a valid gzip stream")
                    }
                    let produced = capacity - stream.pointee.dst_size
                    if produced > 0, let minimum = try reader.feed(UnsafeBufferPointer(start: output, count: produced)) {
                        return minimum
                    }
                    if status == COMPRESSION_STATUS_END {
                        ended = true
                        return nil
                    }
                    if stream.pointee.src_size == 0, stream.pointee.dst_size > 0 {
                        return nil
                    }
                }
            }
            if let found {
                return found
            }
            if ended || atEnd {
                throw Failure(reason: reader.missing)
            }
        }
    }

    static func gzipHeaderLength(_ data: Data) throws -> Int {
        let bytes = [UInt8](data.prefix(1 << 16))
        guard bytes.count >= 10, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
            throw Failure(reason: "the archive is not gzip-compressed")
        }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 {
            guard index + 2 <= bytes.count else {
                throw Failure(reason: "the archive's gzip header is cut short")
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
            throw Failure(reason: "the archive's gzip header is cut short")
        }
        return index
    }

    enum Parse: Equatable {
        case found(String)
        case needs(Int)
        case failed(String)
    }

    static let arm64: UInt32 = 0x0100_000C
    static let largestCollected = 64 << 20

    // A thin arm64 or 64-bit binary, or a universal one whose arm64 slice is read.
    static func parse(_ bytes: [UInt8]) -> Parse {
        guard bytes.count >= 8 else {
            return .needs(8)
        }
        switch bigEndian(bytes, 0) {
        case 0xcafe_babe, 0xcafe_babf:
            let wide = bigEndian(bytes, 0) == 0xcafe_babf
            let count = Int(bigEndian(bytes, 4))
            let entry = wide ? 32 : 20
            guard bytes.count >= 8 + count * entry else {
                return .needs(8 + count * entry)
            }
            for index in 0..<count {
                let at = 8 + index * entry
                guard bigEndian(bytes, at) == arm64 else {
                    continue
                }
                let offset = wide ? Int(exactly: UInt64(bigEndian(bytes, at + 8)) << 32 | UInt64(bigEndian(bytes, at + 12))) : Int(bigEndian(bytes, at + 8))
                guard let offset, offset < largestCollected else {
                    return .failed("its arm64 slice starts too far into the file")
                }
                guard bytes.count >= offset + 32 else {
                    return .needs(offset + 32)
                }
                return thin(bytes, at: offset)
            }
            return .failed("it has no arm64 slice")
        case 0xcffa_edfe:
            guard bytes.count >= 32 else {
                return .needs(32)
            }
            return thin(bytes, at: 0)
        default:
            return .failed("it is not a 64-bit Mach-O binary")
        }
    }

    private static func thin(_ bytes: [UInt8], at start: Int) -> Parse {
        guard littleEndian(bytes, start) == 0xfeed_facf else {
            return .failed("it is not a 64-bit Mach-O binary")
        }
        let commands = Int(littleEndian(bytes, start + 16))
        let size = Int(littleEndian(bytes, start + 20))
        guard bytes.count >= start + 32 + size else {
            return .needs(start + 32 + size)
        }
        let end = start + 32 + size
        var at = start + 32
        for _ in 0..<commands {
            guard at + 8 <= end else {
                break
            }
            let command = littleEndian(bytes, at)
            let length = Int(littleEndian(bytes, at + 4))
            guard length >= 8, at + length <= end else {
                break
            }
            if command == 0x32, length >= 24, littleEndian(bytes, at + 8) == 1 {
                return .found(text(littleEndian(bytes, at + 12)))
            }
            if command == 0x24, length >= 16 {
                return .found(text(littleEndian(bytes, at + 8)))
            }
            at += length
        }
        return .failed("it declares no minimum macOS")
    }

    // X.Y.Z in nibbles xxxx.yy.zz.
    static func text(_ encoded: UInt32) -> String {
        let patch = encoded & 0xff
        return "\(encoded >> 16).\((encoded >> 8) & 0xff)" + (patch == 0 ? "" : ".\(patch)")
    }

    private static func bigEndian(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }

    private static func littleEndian(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }

    // "15.0", "13.5" or "26" as whole numbers.
    static func parts(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }

    // By major and minor, as the guest step compares them.
    static func runs(_ minimum: String, on version: String) -> Bool {
        let need = parts(minimum) + [0, 0]
        let have = parts(version) + [0, 0]
        return (have[0], have[1]) >= (need[0], need[1])
    }
}

// Walks a tar stream header by header, and keeps only the start of the one file it looks for.
private struct TarReader {
    let binary: String
    private var pending: [UInt8] = []
    private var skip = 0
    private var collect = 0
    private var padding = 0
    private var collected: [UInt8]?
    private var needed = 0
    private var nextName: String?
    private var nextNameData: [UInt8]?
    private var nextNameIsPax = false
    private var finished = false
    private var lastProblem: String?

    init(binary: String) {
        self.binary = binary
    }

    var missing: String {
        lastProblem.map { "\(binary) in the archive: \($0)" } ?? "the archive holds no \(binary)"
    }

    private func wanted(_ path: String) -> Bool {
        var name = Substring(path)
        while name.hasPrefix("./") {
            name = name.dropFirst(2)
        }
        guard name == binary || name.hasSuffix("/" + binary) else {
            return false
        }
        return name.split(separator: "/").count <= binary.split(separator: "/").count + 2
    }

    mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>) throws -> String? {
        guard !finished else {
            return nil
        }
        var index = 0
        while index < bytes.count {
            if skip > 0 {
                let step = min(skip, bytes.count - index)
                if collected != nil {
                    collected?.append(contentsOf: bytes[index..<(index + step)])
                } else if nextNameData != nil {
                    nextNameData?.append(contentsOf: bytes[index..<(index + step)])
                }
                skip -= step
                index += step
                if let found = try settle(entryEnded: skip == 0) {
                    return found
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
                if header.allSatisfy({ $0 == 0 }) {
                    finished = true
                    return nil
                }
                try start(header)
            }
        }
        return nil
    }

    private mutating func start(_ header: [UInt8]) throws {
        let size = Self.size(header)
        padding = (512 - size % 512) % 512
        skip = size
        let type = header[156]
        switch type {
        case UInt8(ascii: "L"):
            nextNameData = []
            nextNameIsPax = false
        case UInt8(ascii: "x"):
            nextNameData = []
            nextNameIsPax = true
        default:
            let path = nextName ?? Self.path(header)
            nextName = nil
            if type == 0 || type == UInt8(ascii: "0"), wanted(path) {
                collected = []
                needed = 32
            }
        }
        if size == 0 {
            _ = try settle(entryEnded: true)
        }
    }

    private mutating func settle(entryEnded: Bool) throws -> String? {
        if let data = nextNameData, entryEnded {
            nextNameData = nil
            nextName = nextNameIsPax ? Self.paxPath(data) : String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            return nil
        }
        guard let bytes = collected else {
            return nil
        }
        if bytes.count >= needed || entryEnded {
            switch MachOMinimum.parse(bytes) {
            case .found(let minimum):
                finished = true
                return minimum
            case .needs(let more) where !entryEnded && more <= MachOMinimum.largestCollected:
                needed = more
            case .needs:
                lastProblem = "it ends before its load commands"
                collected = nil
            case .failed(let reason):
                lastProblem = reason
                collected = nil
            }
        }
        return nil
    }

    private static func size(_ header: [UInt8]) -> Int {
        let field = header[124..<136]
        if let first = field.first, first & 0x80 != 0 {
            return field.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        }
        let digits = field.prefix { $0 != 0 && $0 != 0x20 }.drop { $0 == 0x20 }
        return Int(String(decoding: digits, as: UTF8.self), radix: 8) ?? 0
    }

    private static func path(_ header: [UInt8]) -> String {
        let name = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
        guard header[257..<262].elementsEqual(Array("ustar".utf8)) else {
            return name
        }
        let prefix = String(decoding: header[345..<500].prefix { $0 != 0 }, as: UTF8.self)
        return prefix.isEmpty ? name : prefix + "/" + name
    }

    private static func paxPath(_ data: [UInt8]) -> String? {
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
}
