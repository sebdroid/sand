import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct VersionTests {
    static let workflowPath = ".github/workflows/release.yml"

    // The value of an env key of the release workflow, single-quoted or plain.
    static func env(_ key: String, in workflow: String) throws -> String {
        let prefix = "          \(key): "
        let line = try #require(workflow.components(separatedBy: "\n").first { $0.hasPrefix(prefix) })
        let value = String(line.dropFirst(prefix.count))
        return value.hasPrefix("'") && value.hasSuffix("'") ? String(value.dropFirst().dropLast()) : value
    }

    @Test func theRepositorySaysDev() {
        #expect(SandVersion.current == "dev")
    }

    // The substitution the release makes, applied here to the source as it is, so that renaming the constant fails
    // this test instead of a release.
    @Test func theReleaseStampingFindsItsLine() throws {
        let workflow = try ReleaseAssetTests.read(Self.workflowPath)
        let file = try Self.env("VERSION_FILE", in: workflow)
        let line = try Self.env("VERSION_LINE", in: workflow)
        #expect(workflow.contains(#"awk -v line="${VERSION_LINE}" -v version="${VERSION}" '$0 == line { sub(/"dev"/, "\"" version "\"") } { print }' "${VERSION_FILE}" > "${RUNNER_TEMP}/Version.swift""#))

        let source = try ReleaseAssetTests.read(file).components(separatedBy: "\n")
        #expect(source.filter { $0 == line }.count == 1)
        let stamped = source.map { $0 == line ? $0.replacingOccurrences(of: "\"dev\"", with: "\"1.2.3\"") : $0 }
        let changed = zip(source, stamped).filter { $0 != $1 }.map(\.1)
        #expect(changed == ["    static let current = \"1.2.3\""])
        #expect(line == "    static let current = \"\(SandVersion.current)\"")
        #expect(Sand.configuration.version == SandVersion.current)
    }

    // The value comes through env:, is checked before it is written, and the built binary must say exactly it.
    @Test func theReleaseChecksTheVersionItWritesAndTheBinarySaysIt() throws {
        let workflow = try ReleaseAssetTests.read(Self.workflowPath)
        let steps = workflow.components(separatedBy: "\n      - ")
        let stamp = try #require(steps.first { $0.hasPrefix("name: write the version into sand\n") })
        let build = try #require(steps.firstIndex { $0.hasPrefix("run: swift build -c release") })
        #expect(steps.firstIndex { $0 == stamp }.map { $0 < build } == true)
        #expect(stamp.contains("          VERSION: ${{ inputs.version }}\n"))
        #expect(stamp.contains(#"[[ ${VERSION} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail"#))
        let binary = try #require(steps.first { $0.hasPrefix("id: binary\n") })
        #expect(binary.contains("said=$(.build/release/sand --version)\n"))
        #expect(binary.contains(#"[[ ${said} == "${VERSION}" ]] || fail"#))
        #expect(!workflow.contains("git commit") && !workflow.contains("git push"))
    }

    // Every ${{ }} in the release stays out of a script, in env:, outputs and names.
    @Test func noExpressionReachesAReleaseScript() throws {
        let lines = try ReleaseAssetTests.read(Self.workflowPath).components(separatedBy: "\n")
        var scriptIndent: Int?
        for line in lines {
            let indent = line.prefix { $0 == " " }.count
            if let current = scriptIndent, line.trimmingCharacters(in: .whitespaces).isEmpty || indent > current {
                #expect(!line.contains("${{"), "\(line)")
                continue
            }
            scriptIndent = nil
            let key = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "- ", with: "")
            if key.hasPrefix("run: ") {
                #expect(!line.contains("${{"), "\(line)")
                if key == "run: |" {
                    scriptIndent = indent
                }
            }
        }
    }

    @Test func versionPrintsTheVersionAndExitsZero() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await Sand.main(["--version"])
        }
        #expect(result.map { String(decoding: $0.standardOutputContent, as: UTF8.self) } == "dev\n")
        #expect(result.map { $0.standardErrorContent.isEmpty } == true)
    }

    @Test func aCommandTakesVersionToo() {
        do {
            _ = try Sand.parseAsRoot(["doctor", "--version"])
            Issue.record("doctor --version parsed as a command")
        } catch {
            #expect(Sand.fullMessage(for: error) == "dev")
            #expect(Sand.exitCode(for: error) == .success)
        }
    }

    @Test func doctorsLineNamesTheVersionAndTheProgramAsTheRunningConfigLineDoes() throws {
        let folder = try TemporaryFolders.make("version")
        let target = folder.appendingPathComponent("sand-0.3.0").path
        let link = folder.appendingPathComponent("sand").path
        FileManager.default.createFile(atPath: target, contents: Data())
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "sand-0.3.0")
        let program = LaunchPath.program(link)

        #expect(program == "\(link) -> \(target)")
        #expect(LaunchPath.program(nil) == "unknown")
        #expect(DoctorVersion.line(version: "0.3.0", program: program) == "- sand 0.3.0, program \(link) -> \(target)")
        let snapshot = ConfigSnapshot(path: "/Users/me/.config/sand/config.yml", data: Data("x".utf8))
        #expect(Run.runningConfigLine(snapshot, program: program).hasSuffix("; program \(program)"))
        #expect(DoctorVersion.current(readingContent: false).line.hasPrefix("- sand dev, program "))
    }

    @Test func doctorPrintsTheVersionFirst() async throws {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardErrorContent]) { [host = host as String] in
            unsetenv("SAND_ALLOW_ROOT")
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            await Sand.main(["doctor", "--config", path])
        }
        let lines = SandExitCodeTests.stderr(result).components(separatedBy: "\n")
        #expect(lines.first == "sand doctor checks:")
        #expect(lines.dropFirst().first?.hasPrefix("- sand dev, program ") == true, "\(lines)")
        let dependencies = try #require(lines.firstIndex(of: "- dependencies: tart, ssh, scp"))
        // A sand run that serves on the Mac the tests run on adds its line in between.
        #expect(lines[2..<max(2, dependencies)].allSatisfy { $0.hasPrefix("- sand run pid ") }, "\(lines)")
    }
}

@Suite(.removesTemporaryFolders)
struct ServingSandTests {
    static let own = DoctorVersion(
        version: "0.3.0", launchPath: "/opt/homebrew/bin/sand", program: "/opt/homebrew/bin/sand -> /opt/homebrew/Cellar/sand/0.3.0/bin/sand",
        sha256: "new", contentAt: { _ in "new" }
    )

    static func record(pid: Int32 = 812, version: String = "0.2.0", sha256: String? = "old") -> ServeRecord {
        ServeRecord(
            pid: pid, processStart: 1_800_000_000, version: version, program: "/opt/homebrew/bin/sand -> /opt/homebrew/Cellar/sand/\(version)/bin/sand",
            launchPath: "/opt/homebrew/bin/sand", sha256: sha256
        )
    }

    @Test func noServingSandAddsNoLine() throws {
        let state = try TemporaryFolders.make("state")
        #expect(ServingSand.find(stateDirectory: state, own: 4343, lockHolders: { _ in [] }).isEmpty)
        let root = ToolCacheGuard.root(stateDirectory: state)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: ServeLock.path(root: root), contents: Data()))
        #expect(ServingSand.find(stateDirectory: state, own: 4343, lockHolders: { _ in [4343] }).isEmpty)
    }

    @Test func aRunOfThisSameProgramAddsNoLine() {
        #expect(Self.own.line(for: ServingSand(pid: 812, record: Self.record(version: "0.3.0", sha256: "new"))) == nil)
        let unread = DoctorVersion(version: "0.3.0", launchPath: "/opt/homebrew/bin/sand", program: "/opt/homebrew/bin/sand -> /opt/homebrew/Cellar/sand/0.3.0/bin/sand", sha256: nil)
        #expect(unread.line(for: ServingSand(pid: 812, record: Self.record(version: "0.3.0", sha256: nil))) == nil)
    }

    @Test func withoutContentALinkAndTheFileItEndsAtAreOneProgram() throws {
        let folder = try TemporaryFolders.make("programs")
        let file = folder.appendingPathComponent("sand-0.3.0").path
        let other = folder.appendingPathComponent("sand-copy").path
        let link = folder.appendingPathComponent("sand").path
        FileManager.default.createFile(atPath: file, contents: Data())
        FileManager.default.createFile(atPath: other, contents: Data())
        let outer = folder.appendingPathComponent("sand-outer").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "sand-0.3.0")
        try FileManager.default.createSymbolicLink(atPath: outer, withDestinationPath: link)
        let own = DoctorVersion(version: "0.3.0", launchPath: link, program: LaunchPath.program(link), sha256: nil)
        func started(as path: String) -> ServingSand {
            ServingSand(pid: 812, record: ServeRecord(pid: 812, processStart: 1, version: "0.3.0", program: LaunchPath.program(path), launchPath: path, sha256: nil))
        }

        #expect(own.line(for: started(as: file)) == nil)
        #expect(own.line(for: started(as: link)) == nil)
        #expect(own.line(for: started(as: outer)) == nil)
        #expect(own.line(for: started(as: other)) != nil)

        let throughBoth = DoctorVersion(version: "0.3.0", launchPath: outer, program: LaunchPath.program(outer), sha256: nil)
        #expect(throughBoth.line(for: started(as: file)) == nil)
        #expect(throughBoth.line(for: started(as: other)) != nil)
    }

    @Test func anotherProgramThatRecordedItsVersionIsNamedWithIt() {
        let serving = ServingSand(pid: 812, record: Self.record())
        #expect(Self.own.line(for: serving) == "- sand run pid 812 serves as sand 0.2.0, program /opt/homebrew/bin/sand -> /opt/homebrew/Cellar/sand/0.2.0/bin/sand; it becomes this version at its next reload")

        var elsewhere = Self.own
        elsewhere.contentAt = { _ in "other" }
        #expect(elsewhere.line(for: serving) == "- sand run pid 812 serves as sand 0.2.0, program /opt/homebrew/bin/sand -> /opt/homebrew/Cellar/sand/0.2.0/bin/sand; its next reload runs /opt/homebrew/bin/sand, which holds another program than this one")
        var unreadable = Self.own
        unreadable.contentAt = { _ in nil }
        #expect(unreadable.line(for: serving) == "- sand run pid 812 serves as sand 0.2.0, program /opt/homebrew/bin/sand -> /opt/homebrew/Cellar/sand/0.2.0/bin/sand; its next reload runs what /opt/homebrew/bin/sand holds then")
        // A dev build of other content keeps the version and the path.
        #expect(Self.own.line(for: ServingSand(pid: 812, record: Self.record(version: "0.3.0", sha256: "older build"))) != nil)
    }

    @Test func anOlderSandWithoutARecordGetsNoVersion() {
        let read = ServingSand(pid: 812, record: nil, executable: "/opt/homebrew/Cellar/sand/0.2.0/bin/sand")
        #expect(Self.own.line(for: read) == "- sand run pid 812 serves as an older sand, program /opt/homebrew/Cellar/sand/0.2.0/bin/sand; it becomes this version at its next reload if it was started as /opt/homebrew/bin/sand")
        #expect(Self.own.line(for: ServingSand(pid: 812, record: nil)) == "- sand run pid 812 serves as an older sand; it becomes this version at its next reload if it was started as /opt/homebrew/bin/sand")
    }

    // A live record names its run; a holder of serve.lock without one is an older sand, and a dead record is gone.
    @Test func findJoinsTheRecordsWithTheHoldersOfServeLock() throws {
        let state = try TemporaryFolders.make("state")
        let directory = ServeRecord.directory(stateDirectory: state)
        let pid = getpid()
        var live = Self.record(pid: pid)
        live.processStart = try #require(ToolCacheGuard.processStart(pid))
        try live.write(directory: directory)
        try Self.record(pid: 4242).write(directory: directory)
        guard case .held(let run) = ServeLock.shared(root: ToolCacheGuard.root(stateDirectory: state)) else {
            Issue.record("no serve.lock for the run")
            return
        }
        defer { run.release() }

        let found = ServingSand.find(stateDirectory: state, own: 1, processStart: { $0 == pid ? live.processStart : $0 == 4242 ? 7 : nil }, lockHolders: { _ in [pid, 4343] }, executable: { "/opt/x/\($0)/sand" })
        #expect(found == [ServingSand(pid: 4343, record: nil, executable: "/opt/x/4343/sand"), ServingSand(pid: pid, record: live)].sorted { $0.pid < $1.pid })
        #expect(ServingSand.find(stateDirectory: state, own: pid, lockHolders: { _ in [] }).isEmpty)
        #expect(ServeLock.holder(root: ToolCacheGuard.root(stateDirectory: state)) == nil)

        ServeRecord.removeDead(directory: directory, processStart: { $0 == pid ? live.processStart : $0 == 4242 ? 7 : nil })
        #expect(FileManager.default.fileExists(atPath: ServeRecord.url(directory: directory, pid: pid).path))
        #expect(!FileManager.default.fileExists(atPath: ServeRecord.url(directory: directory, pid: 4242).path))
    }

    @Test func withoutServeLockNoProcessIsAsked() throws {
        let state = try TemporaryFolders.make("state")
        #expect(ServingSand.find(stateDirectory: state, own: 1, lockHolders: { _ in Issue.record("read the holders"); return [4343] }).isEmpty)
    }

    @Test func whilePrepareHoldsServeLockOnlyRecordsCount() throws {
        let state = try TemporaryFolders.make("state")
        let lock = ServeLock.exclusive(root: ToolCacheGuard.root(stateDirectory: state))
        guard case .held(let prepare) = lock else {
            Issue.record("prepare did not get serve.lock")
            return
        }
        defer { prepare.release() }
        #expect(ServingSand.find(stateDirectory: state, own: 1, lockHolders: { _ in Issue.record("read the holders"); return [4343] }).isEmpty)
    }
}
