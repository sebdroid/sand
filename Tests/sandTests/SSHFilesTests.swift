import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct SSHFilesTests {
    private func store(owner: Int32 = getpid()) throws -> SSHFileStore {
        SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: owner)
    }

    private func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test func standardStoreLivesInTheStateFolderUnderThisProcess() throws {
        let store = SSHFileStore.standard(stateDirectory: URL(fileURLWithPath: "/Users/admin/.local/state/sand"))
        #expect(store.root.path == "/Users/admin/.local/state/sand/ssh")
        let started = try #require(SSHFileStore.startTime(of: getpid()))
        #expect(store.processDirectory.path == "/Users/admin/.local/state/sand/ssh/\(getpid())-\(started)")
        #expect(store.directory(vm: "macos-27-od1").path == "/Users/admin/.local/state/sand/ssh/\(getpid())-\(started)/macos-27-od1")
    }

    @Test func createMakesEveryFolderOnlyTheUserCanOpenAndStartsEmpty() throws {
        let store = try store()
        let first = try store.create(vm: "vm1")
        try first.write(Data("old".utf8), to: first.knownHosts)
        let second = try store.create(vm: "vm1")
        #expect(second == first)
        #expect(!FileManager.default.fileExists(atPath: second.knownHosts.path))
        for folder in [store.root, store.processDirectory, second.directory] {
            #expect(try mode(folder) == 0o700, "\(folder.path)")
        }
    }

    @Test func aFolderLeftOpenIsClosedAgain() throws {
        let store = try store()
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try store.create(vm: "vm1")
        #expect(try mode(store.root) == 0o700)
    }

    @Test func aLinkInPlaceOfTheFolderIsRefused() throws {
        let store = try store()
        let elsewhere = try TemporaryFolders.make("elsewhere")
        try FileManager.default.createSymbolicLink(at: store.root, withDestinationURL: elsewhere)
        #expect(throws: SSHFilesError.self) {
            _ = try store.create(vm: "vm1")
        }
    }

    @Test func filesAreWrittenOnlyTheUserCanReadAndNeverOverAnExistingOne() throws {
        let files = try store().create(vm: "vm1")
        try files.write(Data("line\n".utf8), to: files.knownHosts)
        #expect(try mode(files.knownHosts) == 0o600)
        #expect(throws: SSHFilesError.self) {
            try files.write(Data("again".utf8), to: files.knownHosts)
        }
        #expect(try String(contentsOf: files.knownHosts, encoding: .utf8) == "line\n")
    }

    @Test func namesThatMeanSomethingInAPathOrAHostPatternAreReplaced() throws {
        #expect(SSHFileStore.safeName("macos-27-od1") == "macos-27-od1")
        let hashed = try Regex("^[A-Za-z0-9._-]+-[0-9a-f]{8}$")
        for (name, prefix) in [("a/b c,d*e?f!g", "a_b_c_d_e_f_g-"), ("..", "_..-"), ("", "_-"), (".x", "_.x-")] {
            let safe = SSHFileStore.safeName(name)
            #expect(safe.hasPrefix(prefix), "\(name) -> \(safe)")
            #expect(safe.wholeMatch(of: hashed) != nil, "\(name) -> \(safe)")
        }
    }

    @Test func runnerNamesThatMapToTheSameCharactersKeepFoldersAndAliasesOfTheirOwn() throws {
        let store = try store()
        let names = ["a b", "a_b", "a,b", "_x", ".x", "x"]
        #expect(Set(names.map(SSHFileStore.safeName)).count == names.count)
        let folders = try names.map { try store.create(vm: $0) }
        #expect(Set(folders.map(\.directory.path)).count == names.count)
        #expect(Set(zip(names, folders).map { SSHIdentity(vm: $0, files: $1).hostKeyAlias }).count == names.count)
        for files in folders {
            try files.write(Data("x".utf8), to: files.knownHosts)
        }
        store.remove(vm: "a b")
        #expect(!FileManager.default.fileExists(atPath: folders[0].directory.path))
        for files in folders.dropFirst() {
            #expect(FileManager.default.fileExists(atPath: files.knownHosts.path), "\(files.directory.path)")
        }
    }

    @Test func destroyingAVMRemovesItsFiles() async throws {
        let store = try store()
        let files = try store.create(vm: "vm1")
        try files.write(Data("x".utf8), to: files.knownHosts)
        let runner = FakeGuest(vm: "vm1")
        let tart = Tart(processRunner: runner, logger: Logger(label: "test", minimumLevel: .critical))
        try await VMDestroyer(tart: tart, logger: Logger(label: "test", minimumLevel: .critical), sshFiles: store).destroy(name: "vm1")
        #expect(!FileManager.default.fileExists(atPath: files.directory.path))
    }

    @Test func tearingDownAnOnDemandVMRemovesItsFilesEvenWhenTartNoLongerListsIt() async throws {
        let store = try store()
        let files = try store.create(vm: "vm1")
        let runner = FakeGuest(vm: "vm1")
        let tart = Tart(processRunner: runner, logger: Logger(label: "test", minimumLevel: .critical))
        #expect(await VMTeardown(tart: tart, logger: Logger(label: "test", minimumLevel: .critical), sshFiles: store).destroy("vm1"))
        #expect(runner.events.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: files.directory.path))
    }

    @Test func aShutdownRemovesTheFilesOfTheVMItStops() async throws {
        let harness = try VerifyHarness()
        let store = try #require(harness.store)
        let coordinator = VMShutdownCoordinator(destroyer: harness.destroyer(), logger: harness.log.logger())
        _ = try store.create(vm: harness.vm)
        await coordinator.activate(name: harness.vm)
        await coordinator.cleanup(reason: "signal shutdown")
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: harness.vm).path))
    }

    @Test func sweepAtStartRemovesFoldersOfSandsThatAreGoneAndOfThisProcess() throws {
        let root = try TemporaryFolders.make("state").appendingPathComponent("ssh")
        let mine = SSHFileStore(root: root, owner: 300, started: 10)
        let live = SSHFileStore(root: root, owner: 301, started: 11)
        let dead = SSHFileStore(root: root, owner: 302, started: 12)
        let reused = SSHFileStore(root: root, owner: 303, started: 13)
        let oldStyleLive = SSHFileStore(root: root, owner: 304)
        let oldStyleDead = SSHFileStore(root: root, owner: 305)
        for store in [mine, live, dead, reused, oldStyleLive, oldStyleDead] {
            _ = try store.create(vm: "vm1")
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notes"), withIntermediateDirectories: true)
        let running: [Int32: Int64] = [300: 10, 301: 11, 303: 99, 304: 50]
        let removed = mine.sweep { running[$0] }
        #expect(Set(removed.map(\.lastPathComponent)) == ["300-10", "302-12", "303-13", "305"])
        #expect(FileManager.default.fileExists(atPath: live.directory(vm: "vm1").path))
        #expect(FileManager.default.fileExists(atPath: oldStyleLive.directory(vm: "vm1").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes").path))
    }

    @Test func aKilledSandsFolderGoesEvenWhenItsPidNowBelongsToAnotherProcess() throws {
        let root = try TemporaryFolders.make("state").appendingPathComponent("ssh")
        let now = try #require(SSHFileStore.startTime(of: getpid()))
        let killed = SSHFileStore(root: root, owner: getpid(), started: now - 1)
        let mine = SSHFileStore(root: root, owner: getpid(), started: now)
        _ = try killed.create(vm: "vm1")
        #expect(mine.sweep().map(\.lastPathComponent) == [killed.processDirectory.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: killed.processDirectory.path))
    }

    @Test func runStartRemovesLeftFoldersAndSaysWhere() throws {
        let root = try TemporaryFolders.make("state").appendingPathComponent("ssh")
        let mine = SSHFileStore.standard(stateDirectory: root.deletingLastPathComponent())
        let gone = SSHFileStore(root: root, owner: Int32.max, started: 1)
        _ = try mine.create(vm: "vm1")
        _ = try gone.create(vm: "vm1")
        let log = try CapturedLog()
        Run.sweepSSHFiles(mine, logger: log.logger())
        #expect(!FileManager.default.fileExists(atPath: mine.processDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: gone.processDirectory.path))
        let lines = log.lines(.info).filter { $0.contains("removed SSH files left by an earlier sand at") }
        #expect(lines.count == 2)
        #expect(lines.contains { $0.hasSuffix("/" + gone.processDirectory.lastPathComponent) })
    }

    @Test func sweepWithoutAFolderDoesNothing() throws {
        let store = try store()
        #expect(store.sweep().isEmpty)
    }

    @Test func runningProcessesHaveAStartTimeAndMissingOnesNone() throws {
        let mine = try #require(SSHFileStore.startTime(of: getpid()))
        let launchd = try #require(SSHFileStore.startTime(of: 1))
        #expect(launchd < mine)
        #expect(mine <= Int64(Date().timeIntervalSince1970 * 1_000_000))
        #expect(SSHFileStore.startTime(of: Int32.max) == nil)
        #expect(SSHFileStore.startTime(of: 0) == nil)
    }
}

@Suite(.removesTemporaryFolders)
struct SSHPublicKeyTests {
    private let key = Data((1...32).map { UInt8($0) })

    @Test func aKeyLineIsRebuiltWithoutItsComment() {
        let blob = SSHPublicKey.wireFormat(key).base64EncodedString()
        #expect(SSHPublicKey.ed25519Line(in: "ssh-ed25519 \(blob) root@guest\n") == "ssh-ed25519 \(blob)")
    }

    @Test func theLastKeyLineWinsOverAnythingTheGuestPrintedBefore() {
        let first = SSHPublicKey.wireFormat(Data(repeating: 7, count: 32)).base64EncodedString()
        let last = SSHPublicKey.wireFormat(key).base64EncodedString()
        #expect(SSHPublicKey.ed25519Line(in: "Welcome\nssh-ed25519 \(first)\nssh-ed25519 \(last)\n") == "ssh-ed25519 \(last)")
    }

    @Test(arguments: [
        "",
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ",
        "ssh-ed25519 not-base64!",
        "ssh-ed25519 " + Data("short".utf8).base64EncodedString(),
        "ssh-ed25519 " + SSHPublicKey.wireFormat(Data(repeating: 1, count: 31)).base64EncodedString(),
        "ssh-ed25519 " + (SSHPublicKey.wireFormat(Data(repeating: 1, count: 32)) + Data([0])).base64EncodedString(),
        "ssh-ed25519\n" + SSHPublicKey.wireFormat(Data(repeating: 1, count: 32)).base64EncodedString(),
    ])
    func anythingButOneEd25519KeyIsRefused(output: String) {
        #expect(SSHPublicKey.ed25519Line(in: output) == nil)
    }

    @Test func aBlobNamingAnotherTypeIsRefused() {
        var blob = Data()
        for field in [Data("ssh-ed448!!".utf8), key] {
            blob.append(contentsOf: withUnsafeBytes(of: UInt32(field.count).bigEndian, Array.init))
            blob.append(field)
        }
        #expect(SSHPublicKey.ed25519Line(in: "ssh-ed25519 \(blob.base64EncodedString())") == nil)
    }

    @Test func theWireFormatMatchesWhatSSHKeygenPrints() async throws {
        let folder = try TemporaryFolders.make("keygen")
        let path = folder.appendingPathComponent("key").path
        _ = try await SystemProcessRunner().run(executable: "/usr/bin/ssh-keygen", arguments: ["-q", "-t", "ed25519", "-N", "", "-C", "c", "-f", path], wait: true)
        let printed = try String(contentsOfFile: path + ".pub", encoding: .utf8)
        let line = try #require(SSHPublicKey.ed25519Line(in: printed))
        #expect(printed.hasPrefix(line + " "))
    }
}
