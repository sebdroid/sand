import Foundation

struct OutputLines: Sendable {
    static let maxLineBytes = 4_096
    let onLine: @Sendable (String) -> Void
}

final class PipeDrain: @unchecked Sendable {
    private let handle: FileHandle
    private let limit: Int?
    private let lines: OutputLines?
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var dropped = 0
    private var finished = false
    private var partialLine: [UInt8] = []
    private var partialLineCut = false

    init(pipe: Pipe, limit: Int?, lines: OutputLines? = nil) {
        handle = pipe.fileHandleForReading
        self.limit = limit
        self.lines = lines
        handle.readabilityHandler = { [self] handle in
            lock.withLock {
                guard !finished else {
                    handle.readabilityHandler = nil
                    return
                }
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    append(chunk)
                }
            }
        }
    }

    var bufferedByteCount: Int {
        lock.withLock { bytes.count }
    }

    func finish() -> String {
        handle.readabilityHandler = nil
        return lock.withLock {
            if !finished {
                finished = true
                drainRemaining()
                if !partialLine.isEmpty {
                    deliverPartialLine()
                }
                try? handle.close()
                if let limit {
                    trim(to: limit)
                }
            }
            let text = String(decoding: bytes, as: UTF8.self)
            guard dropped > 0 else {
                return text
            }
            return "[sand: dropped \(dropped) bytes of earlier output]\n" + text
        }
    }

    private func append<Chunk: Collection<UInt8>>(_ chunk: Chunk) {
        splitLines(chunk)
        bytes.append(contentsOf: chunk)
        if let limit, bytes.count > 2 * limit {
            trim(to: limit)
        }
    }

    private func splitLines<Chunk: Collection<UInt8>>(_ chunk: Chunk) {
        guard lines != nil else {
            return
        }
        var start = chunk.startIndex
        while let newline = chunk[start...].firstIndex(of: UInt8(ascii: "\n")) {
            addToPartialLine(chunk[start..<newline])
            deliverPartialLine()
            start = chunk.index(after: newline)
        }
        addToPartialLine(chunk[start...])
    }

    private func addToPartialLine<Slice: Collection<UInt8>>(_ slice: Slice) {
        guard !partialLineCut else {
            return
        }
        let room = OutputLines.maxLineBytes - partialLine.count
        if slice.count > room {
            partialLine.append(contentsOf: slice.prefix(room))
            partialLineCut = true
        } else {
            partialLine.append(contentsOf: slice)
        }
    }

    private func deliverPartialLine() {
        let line = String(decoding: partialLine, as: UTF8.self)
        partialLine.removeAll(keepingCapacity: true)
        partialLineCut = false
        lines?.onLine(line)
    }

    private func trim(to limit: Int) {
        guard bytes.count > limit else {
            return
        }
        var cut = bytes.count - limit
        let lastCut = min(cut + 3, bytes.count)
        while cut < lastCut, bytes[cut] & 0xC0 == 0x80 {
            cut += 1
        }
        bytes.removeFirst(cut)
        dropped += cut
    }

    private func drainRemaining() {
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            return
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else {
                return
            }
            append(buffer[0..<count])
        }
    }
}

struct ProcessResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

actor ProcessHandle {
    private let process: Process?
    private let stdoutDrain: PipeDrain?
    private let stderrDrain: PipeDrain?
    private let command: [String]?
    private let waitAsyncBlock: (() async throws -> ProcessResult)?
    private let terminateBlock: (() -> Void)?
    private let hasEndedBlock: (@Sendable () -> Bool)?
    private var cachedResult: Result<ProcessResult, Error>?
    private var waiters: [UUID: CheckedContinuation<ProcessResult, Error>] = [:]
    private var terminationHandlerInstalled = false

    init(process: Process, stdoutPipe: Pipe, stderrPipe: Pipe, command: [String], outputLimit: Int?, lines: OutputLines? = nil) {
        self.process = process
        self.stdoutDrain = PipeDrain(pipe: stdoutPipe, limit: outputLimit, lines: lines)
        self.stderrDrain = PipeDrain(pipe: stderrPipe, limit: outputLimit, lines: lines)
        self.command = command
        self.waitAsyncBlock = nil
        self.terminateBlock = nil
        self.hasEndedBlock = nil
    }

    init(
        waitAsync: @escaping () async throws -> ProcessResult,
        terminate: @escaping () -> Void,
        hasEnded: (@Sendable () -> Bool)? = nil
    ) {
        self.process = nil
        self.stdoutDrain = nil
        self.stderrDrain = nil
        self.command = nil
        self.waitAsyncBlock = waitAsync
        self.terminateBlock = terminate
        self.hasEndedBlock = hasEnded
    }

    var hasEnded: Bool {
        if let hasEndedBlock {
            return hasEndedBlock()
        }
        if cachedResult != nil {
            return true
        }
        guard let process else {
            return false
        }
        return !process.isRunning
    }

    func waitAsync(terminateOnCancel: Bool = true) async throws -> ProcessResult {
        if let waitAsyncBlock {
            return try await withTaskCancellationHandler {
                try await waitAsyncBlock()
            } onCancel: {
                if terminateOnCancel {
                    Task { await self.terminate() }
                }
            }
        }
        if let cachedResult {
            return try cachedResult.get()
        }
        guard let process else {
            throw ProcessRunnerError.invalidCommand
        }
        if !process.isRunning {
            return try resolveResult().get()
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if let cachedResult {
                    continuation.resume(with: cachedResult)
                    return
                }
                waiters[waiterID] = continuation
                installTerminationHandlerIfNeeded()
                if !process.isRunning {
                    waiters.removeValue(forKey: waiterID)
                    continuation.resume(with: resolveResult())
                }
            }
        }, onCancel: {
            Task { await cancelWaiter(id: waiterID, terminateProcess: terminateOnCancel) }
        })
    }

    func terminate() {
        if let terminateBlock {
            terminateBlock()
            return
        }
        guard let process, process.isRunning else {
            return
        }
        process.terminate()
    }

    private func resolveResult() -> Result<ProcessResult, Error> {
        if let cachedResult {
            return cachedResult
        }
        guard let process, let stdoutDrain, let stderrDrain, let command else {
            let failure = Result<ProcessResult, Error>.failure(ProcessRunnerError.invalidCommand)
            cachedResult = failure
            return failure
        }
        let stdout = stdoutDrain.finish()
        let stderr = stderrDrain.finish()
        let exitCode = process.terminationStatus
        let result: Result<ProcessResult, Error>
        if exitCode != 0 {
            result = .failure(ProcessRunnerError.failed(exitCode: exitCode, stdout: stdout, stderr: stderr, command: command))
        } else {
            result = .success(ProcessResult(stdout: stdout, stderr: stderr, exitCode: exitCode))
        }
        cachedResult = result
        return result
    }

    private func installTerminationHandlerIfNeeded() {
        guard !terminationHandlerInstalled, let process else {
            return
        }
        terminationHandlerInstalled = true
        process.terminationHandler = { [weak self] _ in
            guard let self else {
                return
            }
            Task { await self.processDidExit() }
        }
    }

    private func processDidExit() {
        let result = resolveResult()
        resumeWaiters(with: result)
    }

    private func resumeWaiters(with result: Result<ProcessResult, Error>) {
        let pending = waiters
        waiters = [:]
        for continuation in pending.values {
            continuation.resume(with: result)
        }
    }

    private func cancelWaiter(id: UUID, terminateProcess: Bool) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
        if terminateProcess, cachedResult == nil, let process, process.isRunning {
            process.terminate()
        }
    }
}

enum ProcessRunnerError: LocalizedError, CustomStringConvertible {
    case failed(exitCode: Int32, stdout: String, stderr: String, command: [String])
    case invalidCommand

    var description: String {
        switch self {
        case let .failed(exitCode, _, stderr, command):
            let program = command.first ?? "process"
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines).escapingControlCharacters()
            if detail.isEmpty {
                return "\(program) exited with code \(exitCode)"
            }
            return "\(program) exited with code \(exitCode): \(detail)"
        case .invalidCommand:
            return "invalid command"
        }
    }

    var errorDescription: String? {
        description.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "; ")
    }
}

enum StandardInput: Sendable, Equatable {
    case data(Data)
    case file(String)
}

protocol ProcessRunning: Sendable {
    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult?
    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult?
    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, wait: Bool) async throws -> ProcessResult?
    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult?
    func run(executable: String, arguments: [String], lines: OutputLines, wait: Bool) async throws -> ProcessResult?
    func start(executable: String, arguments: [String]) throws -> ProcessHandle
    func start(executable: String, arguments: [String], environment: [String: String]) throws -> ProcessHandle
    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?) throws -> ProcessHandle
    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle
    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?, standardInput: StandardInput?) throws -> ProcessHandle
}

extension ProcessRunning {
    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, wait: wait)
    }

    func run(executable: String, arguments: [String], lines: OutputLines, wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, wait: wait)
    }

    func start(executable: String, arguments: [String], environment: [String: String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?, standardInput: StandardInput?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines)
    }
}

struct SystemProcessRunner: ProcessRunning, Sendable {
    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        let handle = try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: nil, standardInput: standardInput)
        guard wait else {
            return nil
        }
        return try await handle.waitAsync()
    }

    func run(executable: String, arguments: [String], lines: OutputLines, wait: Bool) async throws -> ProcessResult? {
        let handle = try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: lines, standardInput: nil)
        guard wait else {
            return nil
        }
        return try await handle.waitAsync()
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:])
    }

    func start(executable: String, arguments: [String], environment: [String: String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines, standardInput: nil)
    }

    // Without a source the child shares sand's standard input, as it always has.
    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?, standardInput: StandardInput?) throws -> ProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let command = [executable] + arguments
        process.arguments = command
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        var feeding: (data: Data, pipe: Pipe)?
        switch standardInput {
        case nil:
            break
        case .file(let path):
            guard let file = FileHandle(forReadingAtPath: path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
            }
            process.standardInput = file
        case .data(let data):
            let pipe = Pipe()
            process.standardInput = pipe
            feeding = (data, pipe)
        }
        try process.run()
        if let feeding {
            Self.feed(feeding.data, to: feeding.pipe)
        }
        return ProcessHandle(process: process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe, command: command, outputLimit: outputLimit, lines: lines)
    }

    // A child that exits before reading everything must not end sand with SIGPIPE, and a large input must not
    // block the caller while the child is still busy.
    private static func feed(_ data: Data, to pipe: Pipe) {
        let writer = pipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .utility).async {
            try? writer.write(contentsOf: data)
            try? writer.close()
        }
    }
}
