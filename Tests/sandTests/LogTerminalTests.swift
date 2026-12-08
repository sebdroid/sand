import Foundation
import Testing
@testable import sand

/// A file that stands in for the terminal, read back as a whole.
private struct FakeTerminal {
    let path: String
    let terminal: LogTerminal

    init() throws {
        path = try TemporaryFolders.make("terminal").appendingPathComponent("stderr").path
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        terminal = LogTerminal(handle: handle)
    }

    var text: String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }
}

private let noLogFileInTheEnvironment = ProcessInfo.processInfo.environment["SAND_LOG_FILE"] == nil

@Suite(.removesTemporaryFolders)
struct LogTerminalTests {
    @Test func aLineReachesTheTerminalAsTheFileHasIt() throws {
        let fake = try FakeTerminal()
        let path = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        let logger = Logger(label: "test", minimumLevel: .info, sink: try LogFileSink(path: path, terminal: fake.terminal))

        logger.info("hello\nworld")
        logger.debug("below the level")

        let file = try String(contentsOfFile: path, encoding: .utf8)
        #expect(file.hasSuffix("[info] test hello\\nworld\n"))
        #expect(file.split(separator: "\n").count == 1)
        #expect(fake.text == file)
    }

    @Test func theFileHasTheSameLinesWithOrWithoutATerminal() throws {
        let fake = try FakeTerminal()
        let folder = try TemporaryFolders.make("log")
        let plain = Logger(label: "test", minimumLevel: .info, sink: try LogFileSink(path: folder.appendingPathComponent("plain.log").path))
        let both = Logger(label: "test", minimumLevel: .info, sink: try LogFileSink(path: folder.appendingPathComponent("both.log").path, terminal: fake.terminal))

        for logger in [plain, both] {
            logger.info("one")
            logger.warning("two\tthree")
        }

        func messages(_ name: String) throws -> [String] {
            try String(contentsOfFile: folder.appendingPathComponent(name).path, encoding: .utf8)
                .split(separator: "\n")
                .map { String($0.drop { $0 != " " }) }
        }
        #expect(try messages("plain.log") == [" [info] test one", " [warning] test two\tthree"])
        #expect(try messages("both.log") == messages("plain.log"))
    }

    @Test func theTerminalGetsControlCharactersEscaped() throws {
        let fake = try FakeTerminal()
        let logger = Logger(label: "test", minimumLevel: .info, sink: LogFileSink(handle: nil, terminal: fake.terminal))

        logger.info("guest \u{1B}[2J\u{1B}]0;title\u{07} said\r\nhi\u{9B}")

        #expect(fake.text.hasSuffix("[info] test guest \\x1b[2J\\x1b]0;title\\x07 said\\nhi\\x9b\n"))
        let controls = fake.text.unicodeScalars.filter { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
        #expect(String(controls) == "\n")
    }

    @Test func standardErrorCountsOnlyWhenItIsATerminal() {
        #expect(LogTerminal.standardError(isTerminal: false) == nil)
        #expect(LogTerminal.standardError(isTerminal: true) != nil)
    }

    @Test(.enabled(if: noLogFileInTheEnvironment)) func withNoLogFileTheTerminalStillGetsTheLines() throws {
        let fake = try FakeTerminal()
        let options = try LogLevelOptions.parse([])

        #expect(try options.makeLogFileSink() == nil)
        let sink = try #require(try options.makeLogFileSink(terminal: fake.terminal))
        Logger(label: "sand", minimumLevel: options.resolvedLevel(), sink: sink).info("=== sand prepare start ===")

        #expect(fake.text.hasSuffix("[info] sand === sand prepare start ===\n"))
    }

    @Test func prepareSendsItsOwnAndTartsLinesToTheTerminal() async throws {
        let fake = try FakeTerminal()
        let config = try Config.load(path: writeTempFile(contents: """
            runnerTypes:
              - { name: agent, vm: { source: { type: oci, image: ghcr.io/acme/agent:latest }, guest: linux } }
            script:
              - { name: pool, runnerType: agent, run: x }
            """).path)
        let host = FakeVMHost(vmName: "unused")
        host.cacheOCI([])
        let sink = LogFileSink(handle: nil, terminal: fake.terminal)

        let pulls = try await Prepare.pull(
            config: config, only: [], processRunner: host, level: .info, logSink: sink,
            logger: Logger(label: "sand", minimumLevel: .info, sink: sink)
        )

        #expect(pulls == .init())
        let messages = fake.text.split(separator: "\n").map { String($0.drop { $0 != " " }) }
        #expect(messages.count == 3)
        #expect(messages.first == " [info] sand prepare: image ghcr.io/acme/agent:latest for agent")
        #expect(messages.dropFirst().first == " [info] tart.agent pull ghcr.io/acme/agent:latest started")
        #expect(messages.last?.hasPrefix(" [info] tart.agent pull ghcr.io/acme/agent:latest done in ") == true)
    }
}
