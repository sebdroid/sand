import Darwin
import Foundation
import Synchronization
import Testing
@testable import sand

// The drain's answers in order, then false: a class, because a task's closure cannot capture a local Mutex.
private final class DrainAnswers: Sendable {
    private let answers: Mutex<[Bool]>

    init(_ answers: [Bool]) {
        self.answers = Mutex(answers)
    }

    func next() -> Bool {
        answers.withLock { $0.isEmpty ? false : $0.removeFirst() }
    }
}

private final class Returned: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }
}

// The handler a shutdown closure reaches, which it cannot capture while the handler is still being made.
private final class HandlerBox: Sendable {
    private let state = Mutex<SignalHandler?>(nil)

    var handler: SignalHandler? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

private let quiet = Logger(label: "signal.test", minimumLevel: .critical)

private func output(_ result: ExitTest.Result?) -> String {
    result.map { String(decoding: $0.standardOutputContent, as: UTF8.self) } ?? ""
}

@Suite(.removesTemporaryFolders) struct SignalDrainExitTests {
    @Test func aFirstSIGINTGoesToTheDrainAndASecondStopsNow() async {
        let result = await #expect(processExitsWith: .exitCode(130), observing: [\.standardOutputContent]) {
            let answers = DrainAnswers([true])
            let (drained, drain) = AsyncStream.makeStream(of: Void.self)
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], logger: quiet, timeout: 60) {
                print("stop now")
            }
            handler.attachDrain(on: SIGINT) {
                print("drain")
                drain.yield()
                return answers.next()
            }
            handler.atExit { print("at exit") }
            kill(getpid(), SIGINT)
            for await _ in drained {
                break
            }
            print("serving on")
            kill(getpid(), SIGINT)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        #expect(output(result) == "drain\nserving on\ndrain\nstop now\nat exit\n")
    }

    // Two that come before the handler runs make one event, and the second still stops now.
    @Test func twoQuickSIGINTsDrainAndThenStopNow() async {
        let result = await #expect(processExitsWith: .exitCode(130), observing: [\.standardOutputContent]) {
            let answers = DrainAnswers([true])
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], logger: quiet, timeout: 60) {
                print("stop now")
            }
            handler.attachDrain(on: SIGINT) {
                print("drain")
                return answers.next()
            }
            kill(getpid(), SIGINT)
            kill(getpid(), SIGINT)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        #expect(output(result) == "drain\ndrain\nstop now\n")
    }

    // SIGTERM is never the drain's, and the stop it starts is bounded as ever while the drain still waits.
    @Test func aSIGTERMDuringTheDrainStopsNowWithinTheLimit() async {
        let result = await #expect(processExitsWith: .exitCode(143), observing: [\.standardOutputContent]) {
            let (drained, drain) = AsyncStream.makeStream(of: Void.self)
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], logger: quiet, timeout: 0.5) {
                print("stop now")
                try? await Task.sleep(for: .seconds(60))
            }
            handler.attachDrain(on: SIGINT) {
                print("drain")
                drain.yield()
                return true
            }
            handler.atExit { print("at exit") }
            kill(getpid(), SIGINT)
            for await _ in drained {
                break
            }
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        #expect(output(result) == "drain\nstop now\nat exit\n")
    }

    // The drain to stop has finished, so the drain no longer takes a SIGINT and the stop it starts cuts nothing off.
    @Test(arguments: [SIGINT, SIGTERM])
    func aStopSignalAfterAFinishedDrainExits0(_ signalValue: Int32) async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) { [signalValue = signalValue as Int32] in
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60) {
                print("stop now")
            }
            handler.attachDrain(on: SIGINT) { false }
            handler.atExit { print("at exit") }
            handler.drainFinished()
            kill(getpid(), signalValue)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        #expect(output(result) == "stop now\nat exit\n")
    }

    // One more signal during that stop exits at once, still with 0.
    @Test func aSecondSignalAfterAFinishedDrainExits0() async {
        await #expect(processExitsWith: .success) {
            let (shutdownStarted, started) = AsyncStream.makeStream(of: Void.self)
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60) {
                started.yield()
                try? await Task.sleep(for: .seconds(60))
            }
            handler.drainFinished()
            kill(getpid(), SIGTERM)
            for await _ in shutdownStarted {
                break
            }
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    @Test(arguments: [SIGINT, SIGTERM])
    func aStopNowThatCutNoJobOffExits0(_ signalValue: Int32) async {
        await #expect(processExitsWith: .success) { [signalValue = signalValue as Int32] in
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60, cutOffJobs: { false }) {}
            kill(getpid(), signalValue)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    @Test func aStopNowThatCutAJobOffExits143() async {
        await #expect(processExitsWith: .exitCode(143)) {
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60, cutOffJobs: { true }) {}
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    // On-demand only: the drain's work ends normally once the stop now has cut its jobs off, and the drain then
    // reports itself finished. The stop still decides the exit.
    @Test func aDrainThatFinishesDuringAStopNowLeavesItsExitCode() async {
        await #expect(processExitsWith: .exitCode(143)) {
            let box = HandlerBox()
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60) {
                box.handler?.drainFinished()
            }
            box.handler = handler
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    @Test func aSIGQUITAfterAFinishedDrainStillExits131() async {
        await #expect(processExitsWith: .exitCode(131)) {
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60) {}
            handler.drainFinished()
            kill(getpid(), SIGQUIT)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    @Test func aSIGQUITExitsAtOnceWithoutTheStopAndNamesTheVMsItLeaves() async throws {
        let folder = try TemporaryFolders.make("quit")
        let log = folder.appendingPathComponent("sand.log").path
        let result = await #expect(processExitsWith: .exitCode(131), observing: [\.standardOutputContent]) { [log = log as String] in
            let (drained, drain) = AsyncStream.makeStream(of: Void.self)
            let logger = Logger(label: "sand.shutdown", minimumLevel: .info, sink: try LogFileSink(path: log))
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: logger, timeout: 60, runningVMs: { ["mac-1", "mac-2"] }) {
                print("stop now")
            }
            handler.attachDrain(on: SIGINT) {
                print("drain")
                drain.yield()
                return true
            }
            handler.atExit { print("at exit") }
            kill(getpid(), SIGINT)
            for await _ in drained {
                break
            }
            kill(getpid(), SIGQUIT)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        #expect(output(result) == "drain\nat exit\n")
        let lines = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(lines.contains("[warning] sand.shutdown received signal 3, exiting at once without cleanup; VMs left running: mac-1, mac-2; the next start deals with them"), "\(lines)")
    }

    // A replacement holds the exit lock from just after it begins until it has looked for signals that came first, so
    // while the test holds that lock, the signals it sends are kept for that look.
    @Test(arguments: [[SIGINT, SIGQUIT], [SIGQUIT]])
    func aSIGQUITThatCameJustBeforeAReplacementStillQuits(signals: [Int32]) async throws {
        let folder = try TemporaryFolders.make("replace-quit")
        let log = folder.appendingPathComponent("sand.log").path
        let result = await #expect(processExitsWith: .exitCode(131), observing: [\.standardOutputContent]) { [log = log as String, signals = signals as [Int32]] in
            let logger = Logger(label: "sand.shutdown", minimumLevel: .info, sink: try LogFileSink(path: log))
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: logger, timeout: 60, runningVMs: { ["mac-1"] }) {
                print("stop now")
            }
            handler.atExit { print("at exit") }
            let held = Returned()
            let release = DispatchSemaphore(value: 0)
            Thread {
                SignalExit.lock.lock()
                held.set()
                release.wait()
                SignalExit.lock.unlock()
            }.start()
            guard try await eventually({ held.isSet }) else {
                exit(40)
            }
            Thread {
                _ = handler.replaceProcess { ENOENT }
                exit(41)
            }.start()
            guard try await eventually({ handler.deferred != nil }) else {
                exit(42)
            }
            for (index, signalValue) in signals.enumerated() {
                kill(getpid(), signalValue)
                guard try await eventually({ handler.deferred?.count == index + 1 }) else {
                    exit(43)
                }
            }
            release.signal()
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        #expect(output(result) == "at exit\n")
        let lines = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(lines.contains("received signal 3, exiting at once without cleanup; VMs left running: mac-1; the next start deals with them"), "\(lines)")
    }

    // The key command ignores SIGTERM, so only the SIGKILL that follows at once, and not after the 5 second grace,
    // lets sand exit this soon. The killed command stays a zombie until sand has exited, so a watcher that sees it go
    // takes the time of that exit, which neither the exit test's own start nor a busy test runner delays.
    @Test func aSIGQUITKillsARunningKeyCommandWithoutItsGrace() async throws {
        let folder = try TemporaryFolders.make("quit-key").path
        await #expect(processExitsWith: .exitCode(131)) { [folder = folder as String] in
            let fifo = folder + "/fifo"
            guard mkfifo(fifo, 0o600) == 0 else {
                exit(40)
            }
            let handler = SignalHandler(signals: [SIGINT, SIGTERM], quit: SIGQUIT, logger: quiet, timeout: 60) {}
            let command = PrivateKeyCommand()
            Task { _ = try? await command.run(program: "/bin/sh", arguments: ["-c", "trap '' TERM; echo $$ > \"$1\"; exec /bin/sleep 600", "sh", fifo]) }
            guard let text = FileHandle(forReadingAtPath: fifo).map({ String(decoding: $0.readDataToEndOfFile(), as: UTF8.self) }),
                  let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                exit(41)
            }
            let watcher = Process()
            watcher.executableURL = URL(fileURLWithPath: "/bin/zsh")
            watcher.arguments = ["-c", "zmodload zsh/datetime; while kill -0 $1 2>/dev/null; do sleep 0.01; done; print -r -- $EPOCHREALTIME > $2", "zsh", "\(pid)", folder + "/gone"]
            watcher.standardInput = FileHandle.nullDevice
            watcher.standardOutput = FileHandle.nullDevice
            watcher.standardError = FileHandle.nullDevice
            try watcher.run()
            try String(Date().timeIntervalSince1970).write(toFile: folder + "/sent", atomically: true, encoding: .utf8)
            kill(getpid(), SIGQUIT)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
        func time(_ name: String) -> Double? {
            (try? String(contentsOfFile: folder + "/" + name, encoding: .utf8)).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        try await waitUntil("the key command to be gone", every: .milliseconds(10)) { time("gone") != nil }
        let sent = try #require(time("sent"))
        let gone = try #require(time("gone"))
        #expect(gone - sent < 4, "sand took \(gone - sent)s to exit")
    }

    // A signal's exit stops the key commands just before exit(). A stopped command's caller, such as the setup that
    // loads keys, would otherwise get the failure and could exit with its own code first.
    @Test func aCommandStoppedForASignalsExitNeverReturnsToItsCaller() async throws {
        let folder = try TemporaryFolders.make("exit-hold").path
        await #expect(processExitsWith: .success) { [folder = folder as String] in
            let fifo = folder + "/fifo"
            guard mkfifo(fifo, 0o600) == 0 else {
                exit(40)
            }
            let groups = KeyCommandGroups(guardsSignals: false)
            let returned = Returned()
            let command = PrivateKeyCommand(groups: groups)
            Task {
                _ = try? await command.run(program: "/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; exec /bin/sleep 600", "sh", fifo])
                returned.set()
            }
            guard FileHandle(forReadingAtPath: fifo).map({ !$0.readDataToEndOfFile().isEmpty }) == true else {
                exit(41)
            }
            groups.stopAllForExit(grace: 0)
            guard try await eventually({ groups.heldForExit == 1 || returned.isSet }) else {
                exit(42)
            }
            exit(returned.isSet ? 43 : 0)
        }
    }
}

struct SignalCountTests {
    // A handler without signals of its own, so the test runner's signals are left alone.
    @Test func twoSIGINTsInOneEventCountAsTwoOnceTheDrainIsAttachedAndTwoOfAnotherSignalAsOne() {
        let handler = SignalHandler(signals: [], logger: quiet, timeout: 60) {}
        #expect(handler.count(SIGINT, events: 2) == 1)
        handler.attachDrain(on: SIGINT) { true }
        #expect(handler.count(SIGINT, events: 2) == 2)
        #expect(handler.count(SIGINT, events: 5) == 2)
        #expect(handler.count(SIGINT, events: 1) == 1)
        #expect(handler.count(SIGTERM, events: 2) == 1)
    }
}
