import Darwin
import Foundation
import Testing
@testable import sand

private func held(_ outcome: ServeLock.Outcome) -> ServeLock? {
    if case .held(let lock) = outcome {
        return lock
    }
    return nil
}

private func isBusy(_ outcome: ServeLock.Outcome) -> Bool {
    if case .busy = outcome {
        return true
    }
    return false
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ServeLockTests {
    // No tart or ssh child inherits it; only a reload's replacement does, by name.
    @Test func theDescriptorClosesOnExecAndAnAdoptedOneIsSetToCloseAgain() throws {
        let root = try TemporaryFolders.make("serve")
        let lock = try #require(held(ServeLock.shared(root: root)))
        #expect(fcntl(lock.descriptor, F_GETFD) & FD_CLOEXEC != 0)

        let inherited = dup(lock.descriptor)
        #expect(fcntl(inherited, F_GETFD) & FD_CLOEXEC == 0)
        let adopted = try #require(ServeLock.adopt(descriptor: inherited, root: root))
        #expect(fcntl(adopted.descriptor, F_GETFD) & FD_CLOEXEC != 0)
        lock.release()
        #expect(isBusy(ServeLock.exclusive(root: root)))
        adopted.release()

        let other = open(root.appendingPathComponent("other").path, O_RDWR | O_CREAT, 0o600)
        #expect(ServeLock.adopt(descriptor: other, root: root) == nil)
        #expect(fcntl(other, F_GETFD) & FD_CLOEXEC != 0)
        close(other)
        #expect(ServeLock.adopt(descriptor: 9_999, root: root) == nil)
    }

    @Test func aRunThatFindsPrepareBuildingHoldsServeWantWaitsSaysWhatItWaitsForAndServesOnceItStops() async throws {
        let root = try TemporaryFolders.make("serve")
        let images = try TemporaryFolders.make("tool-cache")
        let image = images.appendingPathComponent("github/macos-arm64.img").path
        try FileManager.default.createDirectory(atPath: (image as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let prepare = try #require(held(ServeLock.exclusive(root: root)))
        prepare.update {
            $0.cache = "github"
            $0.image = image
        }
        let buildRecord = ToolCacheFiles(image: image).buildRecord
        try ToolCacheBuildRecord(
            fingerprint: "f", writer: .prepare, contentKey: "k", builderVM: "sand-tool-cache-x", base: "golden", platform: ToolCachePlatform.macOS.stem, majors: [26],
            newImage: "\(image).new-1", stepRunning: "python", startedAt: Date(), downloadSeconds: 1, runningSeconds: 120, buildTimeout: 5400
        ).write(to: buildRecord)
        // The running time counts on in real time from the record's modification date, so a date ahead of the clock keeps
        // the time this test takes out of the status line.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(86_400)], ofItemAtPath: buildRecord)
        let written = try #require(try FileManager.default.attributesOfItem(atPath: buildRecord)[.modificationDate] as? Date)
        let lines = try LogLines()
        let manual = ManualDemandClock()
        let ticks = TickGate()
        let wait = ServeWait(root: root, clock: manual.clock, sleep: { duration in
            manual.advance(by: duration)
            try await ticks.wait()
        }, logger: Logger(label: "sand", minimumLevel: .debug, sink: lines.sink))

        let served = Latch()
        let taking = Task {
            defer { served.open() }
            return try await wait.take(carried: nil)
        }
        try await waitUntil("the run to wait") { ticks.waiting == 1 }
        #expect(lines.count("sand prepare (pid \(getpid())) is building tool caches on this Mac; this run waits for the build it is running, then prepare stops") == 1)
        #expect(ServeLock.runWaits(root: root))
        for step in 1...30 {
            ticks.fire()
            try await waitUntil("wait \(step)") { ticks.waiting == 1 }
        }
        #expect(lines.count("still waiting for sand prepare (pid \(getpid())): building github macos-arm64, python, 2m of its 90m limit") == 1)
        #expect(lines.count(" of its 90m limit") == 1)
        #expect(ServeWait.doing(ServeLock.holder(root: root), now: written.addingTimeInterval(75)) == "building github macos-arm64, python, 3m 15s of its 90m limit")

        // A child spawned beside this test can keep a released lock for a moment, so the run may wait once more.
        prepare.release()
        repeat {
            ticks.fire()
            try await waitUntil("the run to serve or wait again") { served.isOpen || ticks.waiting == 1 }
        } while !served.isOpen
        let lock = try await taking.value
        #expect(lock != nil)
        #expect(lines.count("sand prepare has stopped; this run serves") == 1)
        #expect(isBusy(ServeLock.exclusive(root: root)))
        lock?.release()
    }
}

// A child that another test spawns holds a copy of each of this process's descriptors, O_CLOEXEC ones too, until its
// exec closes them, and the lock goes only with the last copy. So a test that needs a released lock free at once takes
// it in a process of its own, which spawns nothing.
@Suite(.removesTemporaryFolders) struct ServeLockExecTests {
    @Test func runsShareTheLockAndPrepareGetsItOnlyWhenNoRunHoldsIt() async throws {
        let root = try TemporaryFolders.make("serve").path
        await #expect(processExitsWith: .exitCode(0)) { [root = root as String] in
            let root = URL(fileURLWithPath: root)
            guard let first = held(ServeLock.shared(root: root)), let second = held(ServeLock.shared(root: root)) else {
                exit(11)
            }
            guard isBusy(ServeLock.exclusive(root: root)) else {
                exit(12)
            }
            first.release()
            guard isBusy(ServeLock.exclusive(root: root)) else {
                exit(13)
            }
            second.release()
            guard let prepare = held(ServeLock.exclusive(root: root, now: Date(timeIntervalSince1970: 1_000_000))) else {
                exit(14)
            }
            guard case .busy(let record) = ServeLock.shared(root: root), record?.pid == getpid(), record?.since == Date(timeIntervalSince1970: 1_000_000) else {
                exit(15)
            }
            prepare.release()
            guard ServeLock.holder(root: root) == nil, held(ServeLock.shared(root: root)) != nil else {
                exit(16)
            }
            exit(0)
        }
    }

    // prepare reads serve.want as a run that still waits, so a run lets it go before it serves.
    @Test func aRunLetsServeWantGoBeforeItServes() async throws {
        let root = try TemporaryFolders.make("serve").path
        await #expect(processExitsWith: .exitCode(0)) { [root = root as String] in
            let root = URL(fileURLWithPath: root)
            guard let prepare = held(ServeLock.exclusive(root: root)) else {
                exit(11)
            }
            let wait = ServeWait(root: root, clock: ManualDemandClock().clock, sleep: { _ in
                guard ServeLock.runWaits(root: root) else {
                    exit(12)
                }
                prepare.release()
            }, logger: Logger(label: "sand", minimumLevel: .critical))
            guard let lock = try? await wait.take(carried: nil) else {
                exit(13)
            }
            guard !ServeLock.runWaits(root: root) else {
                exit(14)
            }
            guard isBusy(ServeLock.exclusive(root: root)) else {
                exit(15)
            }
            lock.release()
            exit(0)
        }
    }

    // The shell the replacement starts still has the lock's descriptor open, so the lock survives the exec, and a
    // descriptor that is not named is closed.
    @Test func theLockSurvivesAReloadsReplacementThroughTheInheritAction() async throws {
        let root = try TemporaryFolders.make("serve").path
        await #expect(processExitsWith: .exitCode(0)) { [root = root as String] in
            guard case .held(let lock) = ServeLock.shared(root: URL(fileURLWithPath: root)) else {
                exit(20)
            }
            let other = open("\(root)/other", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            // The new image still holds the lock: a second open of serve.lock cannot take it exclusively.
            let script = """
                (: <&\(lock.descriptor)) 2>/dev/null || exit 11
                if (: <&\(other)) 2>/dev/null; then exit 12; fi
                /usr/bin/perl -e 'use Fcntl qw(:flock); open(my $f, "<", $ARGV[0]) or exit 13; exit(flock($f, LOCK_EX | LOCK_NB) ? 14 : 0)' '\(root)/serve.lock' || exit $?
                exit 0
                """
            let error = withExtendedLifetime(lock) {
                PosixSpawnReplacement().replace(path: "/bin/sh", arguments: ["sh", "-c", script], environment: ["PATH": "/usr/bin:/bin"], inheriting: [lock.descriptor])
            }
            exit(error == 0 ? 21 : 22)
        }
    }

    @Test func aFailedReplacementPutsTheCloseOnExecMarkBack() async throws {
        let root = try TemporaryFolders.make("serve").path
        await #expect(processExitsWith: .exitCode(0)) { [root = root as String] in
            guard case .held(let lock) = ServeLock.shared(root: URL(fileURLWithPath: root)) else {
                exit(20)
            }
            let error = withExtendedLifetime(lock) {
                PosixSpawnReplacement().replace(path: "\(root)/no-such-sand", arguments: ["sand"], environment: [:], inheriting: [lock.descriptor])
            }
            exit(error == ENOENT && fcntl(lock.descriptor, F_GETFD) & FD_CLOEXEC != 0 ? 0 : 21)
        }
    }
}
