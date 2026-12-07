import Foundation
import Testing
@testable import sand

/// A Linux builder inside one temporary folder, and the Linux builder script run against it under a POSIX shell. The
/// attached disk is a regular file at dev/vdb, of a few MiB with sand's mark at its start, and sys/class/block and
/// proc/swaps say what the kernel would. sudo, lsblk, findmnt, blkid, mkfs.ext4, e2fsck, mount, umount, stat, df and ip
/// are stand-ins that record their arguments: mounts are lines of `mounts`, a bind makes its target a link to its
/// source, and mkfs.ext4 leaves the UUID it was given under fs/, which blkid then reports as ext4.
private final class LinuxBuilder {
    struct Result {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        func has(_ line: String) -> Bool {
            stdout.split(separator: "\n").contains { $0 == line }
        }
    }

    static let uuid = "6f1c2a9e-4b7d-4e3a-9c5f-1d2e3f4a5b6c"
    static let mark = "0123456789abcdef0123456789abcdef"
    static let mib = 1_048_576
    static let bytes = 4 * mib

    let root: URL
    var home: URL { root.appendingPathComponent("home/admin") }
    var share: URL { home.appendingPathComponent(".sand-tcb/share/sand-tool-cache-build") }
    var device: URL { root.appendingPathComponent("dev/vdb") }
    var volume: URL { root.appendingPathComponent("mnt/sand-tool-cache/legacy") }
    var toolCache: URL { volume.appendingPathComponent("hostedtoolcache") }
    var installFolder: URL { root.appendingPathComponent("opt/hostedtoolcache") }
    var sys: URL { root.appendingPathComponent("sys/class/block/vdb") }
    private var stubs: URL { root.appendingPathComponent("stubs") }
    private var calls: URL { root.appendingPathComponent("calls.log") }
    private var mounts: URL { root.appendingPathComponent("mounts") }
    var plan: [String] = []

    /// What the stand-ins answer, each a file the stand-in reads.
    var rootSource = "/dev/vda1"
    var rootChain = "/dev/vda1 part\n/dev/vda disk"
    var disks = "/dev/vda disk\n/dev/vdb disk"
    var children = ""
    // The first line and the exit status of lsblk listing the disk and what it holds.
    var listedFirst = "/dev/vdb"
    var listExit: Int32 = 0
    var lsblkSize = String(LinuxBuilder.bytes)
    // Variables of sand's record of the build that the step is given empty.
    var empty: [String] = []
    // A sudo that says something of itself on stderr before it runs the command.
    var sudoWarns = false
    // The exit status of a mount of the volume.
    var mountExit: Int32 = 0

    init() throws {
        root = try TemporaryFolders.make("linux-builder")
        for folder in [share, stubs, sys.appendingPathComponent("holders"), root.appendingPathComponent("tmp"), root.appendingPathComponent("fs"), root.appendingPathComponent("dev")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try file(sys.appendingPathComponent("size"), String(Self.bytes / 512))
        try file(root.appendingPathComponent("proc/swaps"), "Filename\tType\tSize\tUsed\tPriority\n")
        try file(root.appendingPathComponent("etc/os-release"), "NAME=\"Ubuntu\"\nID=ubuntu\nVERSION_ID=\"24.04\"\n")
        try file(root.appendingPathComponent("free-kb"), "99999999")
        try file(root.appendingPathComponent("used-kb"), "2500000")
        try file(mounts, "")
        try disk()
    }

    func file(_ url: URL, _ contents: String = "", executable: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).writeUnsynced(to: url)
        if executable {
            chmod(url.path, 0o755)
        }
    }

    /// The empty image as sand writes it: the mark at byte 0 and zeros to `bytes`, with what a test changes after.
    func disk(mark: String = "SAND-TOOL-CACHE-EMPTY \(LinuxBuilder.mark)", bytes: Int = LinuxBuilder.bytes, writes: [(offset: Int, text: String)] = []) throws {
        var data = Data(count: bytes)
        data.replaceSubrange(0..<mark.utf8.count, with: Data(mark.utf8))
        for write in writes {
            data.replaceSubrange(write.offset..<(write.offset + write.text.utf8.count), with: Data(write.text.utf8))
        }
        try data.writeUnsynced(to: device)
    }

    /// A volume an earlier builder formatted, as blkid reports it.
    func formatted(uuid: String = LinuxBuilder.uuid) throws {
        try file(root.appendingPathComponent("fs/vdb"), uuid)
        try disk(mark: String(repeating: "\0", count: 8))
    }

    func mounted(_ source: String, at target: String) throws {
        try file(mounts, (read(mounts) ?? "") + "\(source) \(target)\n")
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func read(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    var recordedCalls: [String] {
        (read(calls) ?? "").split(separator: "\n").map(String.init)
    }

    var formatted: Bool {
        recordedCalls.contains { $0.hasPrefix("mkfs.ext4 ") }
    }

    /// The disk written to by anything but the read-back of what a check read.
    var written: Bool {
        recordedCalls.contains { $0.hasPrefix("sudo -n dd ") && $0.contains(" of=") }
    }

    /// The bind a prepare step makes, as if it had run.
    func bound() throws {
        try FileManager.default.createDirectory(at: toolCache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: installFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: installFolder.path, withDestinationPath: toolCache.path)
    }

    /// A tarball in the share made from a folder of files, each path relative to the tarball's root.
    func tarball(_ name: String, _ files: [String: String]) async throws {
        let source = try TemporaryFolders.make("tarball")
        for (path, contents) in files {
            try file(source.appendingPathComponent(path), contents, executable: path.contains("/bin/"))
        }
        _ = try await runChild("/usr/bin/tar", ["-czf", share.appendingPathComponent(name).path, "-C", source.path] + files.keys.sorted())
    }

    func writeShare() throws {
        try Data(plan.map { $0 + "\n" }.joined().utf8).writeUnsynced(to: share.appendingPathComponent("plan.tsv"))
        var sums: [String: String] = [:]
        for case let url as URL in FileManager.default.enumerator(at: share, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init() {
            let path = String(url.standardizedFileURL.path.dropFirst(share.standardizedFileURL.path.count + 1))
            if path != "files.sha256", (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                sums[path] = GitHubToolData.sha(try Data(contentsOf: url))
            }
        }
        try Data(ToolCacheBuildCycle.sumLines(sums).map { $0 + "\n" }.joined().utf8).writeUnsynced(to: share.appendingPathComponent("files.sha256"))
    }

    private func stub(_ name: String, _ body: String) throws -> String {
        let url = stubs.appendingPathComponent(name)
        try file(url, "#!/bin/bash\nprintf '\(name) %s\\n' \"$*\" >> '\(calls.path)'\n" + body + "\n", executable: true)
        return url.path
    }

    struct Probe {
        var rc: Int32 = 2
        var out = ""
        var err = ""
    }

    func run(
        _ step: String, shell: String, pickup: Bool = false, seal: Bool = false, line: Int? = nil, probe: Probe? = nil, mkfsUUID: String? = nil, e2fsck: Int32 = 0
    ) async throws -> Result {
        try writeShare()
        if step != "prepare" {
            let copy = home.appendingPathComponent(".sand-tcb/in")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: share, to: copy)
        }
        let r = root.path
        let fs = root.appendingPathComponent("fs").path
        let probeBody = probe.map { probe in
            "printf '%s' '\(probe.out)'; printf '%s' '\(probe.err)' >&2; exit \(probe.rc)"
        } ?? """
            f='\(fs)'/$(basename "$4")
            [ -f "$f" ] || exit 2
            printf 'DEVNAME=%s\\nUUID=%s\\nBLOCK_SIZE=4096\\nTYPE=ext4\\n' "${4#\(r)}" "$(cat "$f")"
            """
        let environment = [
            "HOME": home.path,
            "SAND_TCB_STEP": step,
            "SAND_TCB_NAME": "legacy",
            "SAND_TCB_ROOT": r,
            "SAND_TCB_UUID": Self.uuid,
            "SAND_TCB_DISK_MARK": Self.mark,
            "SAND_TCB_DISK_BYTES": String(Self.bytes),
            "SAND_TCB_SHARE_WAIT": "0",
            "SAND_TCB_MIN_FREE_KB": "1000",
            "SAND_TCB_SUDO": try stub("sudo", (sudoWarns ? "echo 'sudo: unable to resolve host builder: Name or service not known' >&2\n" : "") + #"[ "$1" = -n ] && shift; exec "$@""#),
            "SAND_TCB_FINDMNT": try stub("findmnt", """
                m='\(mounts.path)'
                case "$*" in
                  "-n -v -o SOURCE -M /") [ -n '\(rootSource)' ] && echo '\(rootSource)'; exit 0 ;;
                  "-n -r -o TARGET -S "*) awk -v s="$6" '$1 == s { print $2 }' "$m"; exit 0 ;;
                  "-n -r -o SOURCE -M "*) awk -v t="$6" '$2 == t { print $1; f = 1 } END { exit !f }' "$m"; exit ;;
                  "-n -M "*) awk -v t="$3" '$2 == t { f = 1 } END { exit !f }' "$m"; exit ;;
                esac
                exit 64
                """),
            "SAND_TCB_LSBLK": try stub("lsblk", """
                case "$*" in
                  "-n -r -s -p -o NAME,TYPE "*) printf '\(rootChain)\\n' ;;
                  "-d -n -r -p -o NAME,TYPE") printf '\(disks)\\n' ;;
                  "-n -r -p -o NAME "*) echo '\(listedFirst)'; [ -n '\(children)' ] && printf '\(children)\\n'; exit \(listExit) ;;
                  "-b -d -n -o SIZE "*) echo '  \(lsblkSize)' ;;
                  *) exit 64 ;;
                esac
                """),
            "SAND_TCB_BLKID": try stub("blkid", """
                case "$1 $2 $3" in
                  "-p -o export") \(probeBody) ;;
                  "-p -s UUID") cat '\(fs)'/$(basename "$6") ;;
                  *) exit 64 ;;
                esac
                """),
            "SAND_TCB_MKFS": try stub("mkfs.ext4", #"""
                [ "$1 $2" = "-F -U" ] || exit 64
                printf '%s' '\#(mkfsUUID ?? "")' > '\#(fs)'/$(basename "${10}")
                [ -s '\#(fs)'/$(basename "${10}") ] || printf '%s' "$3" > '\#(fs)'/$(basename "${10}")
                """#),
            "SAND_TCB_E2FSCK": try stub("e2fsck", e2fsck == 0 ? "exit 0" : "echo 'e2fsck: Bad magic number in super-block'; exit \(e2fsck)"),
            "SAND_TCB_MOUNT": try stub("mount", """
                m='\(mounts.path)'
                case "$1" in
                  -t) [ "$2" = virtiofs ] && exit 0
                      [ "$2 $3 $4" = "ext4 -o nosuid,nodev" ] || exit 64
                      [ \(mountExit) = 0 ] || { echo 'mount: /mnt/sand-tool-cache/legacy: wrong fs type, bad option, bad superblock'; exit \(mountExit); }
                      echo "$5 $6" >> "$m" ;;
                  --bind) rmdir "$3" && ln -s "$2" "$3" && echo "$2 $3" >> "$m" ;;
                  *) exit 64 ;;
                esac
                """),
            "SAND_TCB_UMOUNT": try stub("umount", """
                m='\(mounts.path)'
                awk -v t="$1" '$2 != t' "$m" > "$m.new" && mv "$m.new" "$m"
                if [ -L "$1" ]; then rm "$1" && mkdir "$1"; fi
                """),
            "SAND_TCB_STAT": try stub("stat", #"[ "$1" = -c ] && [ "$2" = %u ] && exec /usr/bin/stat -f %u "$3"; exit 64"#),
            "SAND_TCB_DF": try stub("df", "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/x 1 %s %s 1%% %s\\n' \"$(cat '\(root.appendingPathComponent("used-kb").path)')\" \"$(cat '\(root.appendingPathComponent("free-kb").path)')\" \"$2\""),
            "SAND_TCB_IP": try stub("ip", #"[ "$*" = "-o -4 route show default" ] && echo 'default via 192.168.64.1 dev enp0s1 proto dhcp src 192.168.64.5 metric 100'"#),
        ]
        var all = environment
        if pickup {
            all["SAND_TCB_PICKUP"] = "1"
        }
        if seal {
            all["SAND_TCB_SEAL"] = "1"
        }
        if let line {
            all["SAND_TCB_LINE"] = String(line)
        }
        for key in empty {
            all[key] = ""
        }
        let script = root.appendingPathComponent("builder.sh")
        try file(script, ToolCacheBuilderGuest.script(.linux))
        let run = try await runChild("/usr/bin/env", ["-i"] + all.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + [shell, script.path], in: root)
        return Result(exitCode: run.status, stdout: run.stdout, stderr: run.stderr)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct LinuxToolCacheBuilderScriptTests {
    /// Ubuntu's /bin/sh is dash; this Mac's /bin/sh is a POSIX bash.
    static let shells = ["/bin/sh", "/bin/dash"].filter { FileManager.default.isExecutableFile(atPath: $0) }
    private static let mkfs = "-F -U \(LinuxBuilder.uuid) -L sandtc -i 65536 -E lazy_itable_init=0,lazy_journal_init=0,nodiscard"

    @Test func theScriptIsValidUnderEachShell() async throws {
        let file = try TemporaryFolders.make("script").appendingPathComponent("builder.sh")
        try Data(ToolCacheBuilderGuest.command(.prepare, name: "legacy", guest: .linux).utf8).writeUnsynced(to: file)
        for shell in Self.shells {
            #expect(try await runChild(shell, ["-n", file.path]).status == 0, "\(shell)")
        }
    }

    @Test func thePrepareStepGetsTheDiskSandMadeOnlyInItsOwnForm() {
        let disk = ToolCacheBuilderGuest.Disk(uuid: LinuxBuilder.uuid.uppercased(), mark: LinuxBuilder.mark, bytes: 68_719_476_736)
        #expect(ToolCacheBuilderGuest.command(.prepare, name: "legacy", guest: .linux, disk: disk).hasPrefix(
            "SAND_TCB_STEP=prepare\nSAND_TCB_NAME=legacy\nSAND_TCB_UUID=\(LinuxBuilder.uuid)\nSAND_TCB_DISK_MARK=\(LinuxBuilder.mark)\nSAND_TCB_DISK_BYTES=68719476736\nset -u\n"
        ))
        let odd = ToolCacheBuilderGuest.Disk(uuid: "../../vda", mark: "x'y", bytes: 1)
        #expect(ToolCacheBuilderGuest.command(.prepare, name: "legacy", guest: .linux, disk: odd).hasPrefix("SAND_TCB_STEP=prepare\nSAND_TCB_NAME=legacy\nset -u\n"))
    }

    // MARK: The format

    @Test(arguments: shells)
    func theProvenDiskIsClearedFormattedOnceReadBackAndMounted(shell: String) async throws {
        let b = try LinuxBuilder()
        let result = try await b.run("prepare", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let calls = b.recordedCalls
        let device = b.device.path
        #expect(calls.filter { $0.hasPrefix("mkfs.ext4 ") } == ["mkfs.ext4 \(Self.mkfs) \(device)"])
        let clear = try #require(calls.firstIndex(of: "sudo -n dd if=/dev/zero of=\(device) bs=1048576 count=1 conv=notrunc"))
        let format = try #require(calls.firstIndex { $0.hasPrefix("mkfs.ext4 ") })
        let readBack = try #require(calls.lastIndex(of: "blkid -p -o export \(device)"))
        let mount = try #require(calls.firstIndex(of: "mount -t ext4 -o nosuid,nodev \(device) \(b.volume.path)"))
        #expect(clear < format && format < readBack && readBack < mount)
        #expect(try Data(contentsOf: b.device).prefix(LinuxBuilder.mib).allSatisfy { $0 == 0 })
        #expect(result.has("SAND_TCB volume mounted=formatted disk=/dev/vdb"))
        #expect(result.has("SAND_TCB os ubuntu 24.04"))
        #expect(result.has("SAND_TCB share \(b.home.path)/.sand-tcb/share"))
        #expect(result.has("SAND_TCB interface enp0s1"))
    }

    @Test(arguments: shells)
    func aFormatThatDoesNotReadBackAsTheBuildsVolumeStopsWith23(shell: String) async throws {
        let b = try LinuxBuilder()
        let result = try await b.run("prepare", shell: shell, mkfsUUID: "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d")

        #expect(result.exitCode == 23)
        #expect(result.stderr == "/dev/vdb does not hold ext4 with the UUID \(LinuxBuilder.uuid) after mkfs.ext4\n")
        #expect(!b.recordedCalls.contains { $0.hasPrefix("mount -t ext4") })
    }

    @Test(arguments: shells)
    func theFirstBuilderBindsTheVolumesToolFolderWhereJobsFindIt(shell: String) async throws {
        let b = try LinuxBuilder()
        let result = try await b.run("prepare", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(b.recordedCalls.contains("mount --bind \(b.toolCache.path) \(b.installFolder.path)"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: b.installFolder.path) == b.toolCache.path)
    }

    // MARK: What the proof refuses

    private func refused(_ b: LinuxBuilder, shell: String, probe: LinuxBuilder.Probe? = nil, because reason: String) async throws {
        let result = try await b.run("prepare", shell: shell, probe: probe)
        #expect(result.exitCode == 22, "\(result.stdout)")
        #expect(result.stderr == reason + "\n")
        #expect(!b.formatted)
        #expect(!b.written)
        #expect(!b.recordedCalls.contains { $0.hasPrefix("mount -t ext4") })
    }

    @Test(arguments: shells)
    func aRootDiskThatCannotBeToldIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        b.rootSource = ""
        try await refused(b, shell: shell, because: "cannot tell which disk holds /")
    }

    @Test(arguments: shells)
    func noDiskBesidesTheRootIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        b.disks = "/dev/vda disk"
        try await refused(b, shell: shell, because: "found 0 disks besides the one that holds /: none; the builder takes one only when exactly one is attached")
    }

    @Test(arguments: shells)
    func twoDisksBesidesTheRootAreRefusedAndNeitherIsPicked(shell: String) async throws {
        let b = try LinuxBuilder()
        b.disks = "/dev/vda disk\n/dev/vdb disk\n/dev/vdc disk"
        try await refused(b, shell: shell, because: "found 2 disks besides the one that holds /: /dev/vdb /dev/vdc; the builder takes one only when exactly one is attached")
    }

    @Test(arguments: shells)
    func theRootsDiskIsNeverACandidateWhateverItIsNamed(shell: String) async throws {
        let b = try LinuxBuilder()
        b.rootChain = "/dev/mapper/ubuntu--vg-root lvm\n/dev/vdb2 part\n/dev/vdb disk"
        b.disks = "/dev/vdb disk"
        try await refused(b, shell: shell, because: "found 0 disks besides the one that holds /: none; the builder takes one only when exactly one is attached")
    }

    @Test(arguments: shells)
    func aDiskWithAPartitionIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        b.children = "/dev/vdb1"
        try await refused(b, shell: shell, because: "/dev/vdb holds partitions or is in use by /dev/vdb1")
    }

    @Test(arguments: shells)
    func aDiskWithAHolderIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try FileManager.default.createDirectory(at: b.sys.appendingPathComponent("holders/dm-0"), withIntermediateDirectories: true)
        try await refused(b, shell: shell, because: "/dev/vdb is in use by dm-0")
    }

    @Test(arguments: shells)
    func aMountedDiskIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.mounted(b.device.path, at: "/media/data")
        try await refused(b, shell: shell, because: "/dev/vdb is mounted at /media/data")
    }

    @Test(arguments: shells)
    func aSwapDiskIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.file(b.root.appendingPathComponent("proc/swaps"), "Filename\tType\tSize\tUsed\tPriority\n/dev/vdb\tpartition\t4096\t0\t-2\n")
        try await refused(b, shell: shell, because: "/dev/vdb is used for swap")
    }

    @Test(arguments: shells)
    func aSizeFromLsblkThatIsNotTheImagesIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        b.lsblkSize = String(2 * LinuxBuilder.bytes)
        try await refused(b, shell: shell, because: "/dev/vdb is \(2 * LinuxBuilder.bytes) bytes, and the image sand made is \(LinuxBuilder.bytes)")
    }

    @Test(arguments: shells)
    func aSizeFromTheKernelThatIsNotTheImagesIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.file(b.sys.appendingPathComponent("size"), String(LinuxBuilder.bytes / 512 + 8))
        try await refused(b, shell: shell, because: "/dev/vdb is \(LinuxBuilder.bytes + 4096) bytes, and the image sand made is \(LinuxBuilder.bytes)")
    }

    @Test(arguments: shells)
    func aFileSystemSignatureIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try await refused(b, shell: shell, probe: .init(rc: 0, out: "DEVNAME=/dev/vdb\nUUID=1234\nTYPE=xfs\n"), because: "/dev/vdb holds a signature blkid knows (TYPE=xfs)")
    }

    @Test(arguments: shells)
    func aPartitionTableIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try await refused(b, shell: shell, probe: .init(rc: 0, out: "DEVNAME=/dev/vdb\nPTUUID=abcd\nPTTYPE=gpt\n"), because: "/dev/vdb holds a signature blkid knows (PTTYPE=gpt)")
    }

    @Test(arguments: shells)
    func aProbeThatCouldNotReadTheDiskIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try await refused(b, shell: shell, probe: .init(rc: 2, err: "blkid: error: /dev/vdb: Permission denied"), because: "/dev/vdb cannot be probed (blkid exit 2: blkid: error: /dev/vdb: Permission denied)")
    }

    @Test(arguments: shells)
    func anAmbivalentProbeIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try await refused(b, shell: shell, probe: .init(rc: 8, err: "blkid: /dev/vdb: ambivalent result"), because: "/dev/vdb holds more than one signature (blkid exit 8)")
    }

    @Test(arguments: shells)
    func aDiskWithAnotherBuildsMarkIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.disk(mark: "SAND-TOOL-CACHE-EMPTY fedcba9876543210fedcba9876543210")
        try await refused(b, shell: shell, because: "/dev/vdb does not start with the mark sand wrote for this build")
    }

    @Test(arguments: shells)
    func dataAfterTheMarkIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.disk(writes: [(offset: 4096, text: "x")])
        try await refused(b, shell: shell, because: "/dev/vdb holds data after the mark")
    }

    @Test(arguments: shells)
    func dataInTheLastMiBIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.disk(writes: [(offset: LinuxBuilder.bytes - 512, text: "EFI PART")])
        try await refused(b, shell: shell, because: "/dev/vdb is not empty at its end")
    }

    @Test(arguments: shells)
    func aLastMiBThatReadsShortIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.disk(bytes: LinuxBuilder.bytes - LinuxBuilder.mib / 2)
        try await refused(b, shell: shell, because: "/dev/vdb is not empty at its end")
    }

    @Test(arguments: shells)
    func aDiskLsblkCannotListIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        b.listExit = 1
        try await refused(b, shell: shell, because: "lsblk cannot list /dev/vdb")
    }

    @Test(arguments: shells)
    func aListingThatDoesNotStartWithTheDiskIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        b.listedFirst = "/dev/vdc"
        try await refused(b, shell: shell, because: "lsblk cannot list /dev/vdb")
    }

    @Test(arguments: shells)
    func aDiskWhoseHoldersTheKernelDoesNotListIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try FileManager.default.removeItem(at: b.sys.appendingPathComponent("holders"))
        try await refused(b, shell: shell, because: "cannot read /dev/vdb in /sys/class/block")
    }

    @Test(arguments: shells)
    func aDiskWhoseSizeTheKernelDoesNotGiveIsRefused(shell: String) async throws {
        let b = try LinuxBuilder()
        try FileManager.default.removeItem(at: b.sys.appendingPathComponent("size"))
        try await refused(b, shell: shell, because: "cannot read the size of /dev/vdb in /sys/class/block")
    }

    @Test(arguments: shells, [
        (name: "SAND_TCB_DISK_BYTES", reason: "sand gave no size for the disk it made"),
        (name: "SAND_TCB_DISK_MARK", reason: "sand gave no mark for the disk it made"),
        (name: "SAND_TCB_UUID", reason: "sand gave no UUID for the volume"),
    ])
    func aRecordWithoutTheDisksSizeMarkOrUUIDIsRefused(shell: String, missing: (name: String, reason: String)) async throws {
        let b = try LinuxBuilder()
        b.empty = [missing.name]
        try await refused(b, shell: shell, because: missing.reason)
    }

    // Tart attaches the image as a virtio disk, so a disk of another kind is never a candidate, and the mark proves
    // which vd disk is this build's file.
    @Test(arguments: shells)
    func aDiskOfAnotherKindIsNoCandidate(shell: String) async throws {
        let b = try LinuxBuilder()
        b.disks = "/dev/vda disk\n/dev/sda disk\n/dev/vdb disk"
        let result = try await b.run("prepare", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(b.recordedCalls.filter { $0.hasPrefix("mkfs.ext4 ") } == ["mkfs.ext4 \(Self.mkfs) \(b.device.path)"])
    }

    // Only blkid's own stderr says the disk could not be read; sudo may say something of itself on every call.
    @Test(arguments: shells)
    func whatSudoSaysOfItselfDoesNotRefuseTheEmptyDisk(shell: String) async throws {
        let b = try LinuxBuilder()
        b.sudoWarns = true
        let result = try await b.run("prepare", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(b.formatted)
        #expect(result.has("SAND_TCB volume mounted=formatted disk=/dev/vdb"))
    }

    // MARK: A pick-up and the sealing builder

    @Test(arguments: shells)
    func aPickUpChecksTheBuildsVolumeMountsAndBindsItWithoutAFormat(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        let result = try await b.run("prepare", shell: shell, pickup: true)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!b.formatted)
        #expect(!b.written)
        #expect(b.recordedCalls.contains("e2fsck -fn \(b.device.path)"))
        #expect(b.recordedCalls.contains("mount --bind \(b.toolCache.path) \(b.installFolder.path)"))
        #expect(result.has("SAND_TCB volume mounted=found disk=/dev/vdb"))
    }

    // A builder that ended without a shutdown left the journal to replay, which e2fsck -n would skip.
    @Test(arguments: shells)
    func aPickUpReplaysTheJournalByAMountBeforeTheCheck(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        let result = try await b.run("prepare", shell: shell, pickup: true)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let calls = b.recordedCalls
        let mount = "mount -t ext4 -o nosuid,nodev \(b.device.path) \(b.volume.path)"
        let replay = try #require(calls.firstIndex(of: mount))
        let unmount = try #require(calls.firstIndex(of: "umount \(b.volume.path)"))
        let check = try #require(calls.firstIndex(of: "e2fsck -fn \(b.device.path)"))
        let mounted = try #require(calls.lastIndex(of: mount))
        #expect(replay < unmount && unmount < check && check < mounted)
    }

    @Test(arguments: shells)
    func aPickUpWhoseVolumeDoesNotMountStopsWith15(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        b.mountExit = 32
        let result = try await b.run("prepare", shell: shell, pickup: true)

        #expect(result.exitCode == 15)
        #expect(result.stderr == "/dev/vdb did not mount to replay its journal: mount: /mnt/sand-tool-cache/legacy: wrong fs type, bad option, bad superblock\n")
        #expect(!b.recordedCalls.contains { $0.hasPrefix("e2fsck") })
    }

    @Test(arguments: shells)
    func aPickUpWhoseVolumeDoesNotPassE2fsckStopsWith15(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        let result = try await b.run("prepare", shell: shell, pickup: true, e2fsck: 4)

        #expect(result.exitCode == 15)
        #expect(result.stderr == "/dev/vdb did not pass e2fsck -fn: e2fsck: Bad magic number in super-block\n")
        #expect(b.recordedCalls.filter { $0.hasPrefix("mount -t ext4") }.count == 1)
        #expect(!b.recordedCalls.contains { $0.hasPrefix("mount --bind") })
    }

    @Test(arguments: shells)
    func theSealingBuilderMountsTheBuildsVolumeWithoutTheBind(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        let result = try await b.run("prepare", shell: shell, seal: true)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(!b.formatted)
        #expect(b.recordedCalls.contains("mount -t ext4 -o nosuid,nodev \(b.device.path) \(b.volume.path)"))
        #expect(!b.recordedCalls.contains { $0.hasPrefix("mount --bind") })
    }

    @Test(arguments: shells, [true, false])
    func aDiskWithoutTheBuildsVolumeIsRefusedWithoutAFormat(shell: String, pickup: Bool) async throws {
        let cases: [(LinuxBuilder.Probe, String)] = [
            (.init(rc: 2), "/dev/vdb holds no file system sand made (blkid exit 2)"),
            (.init(rc: 8, err: "blkid: /dev/vdb: ambivalent result"), "/dev/vdb holds no file system sand made (blkid exit 8: blkid: /dev/vdb: ambivalent result)"),
            (.init(rc: 0, out: "TYPE=btrfs\nUUID=\(LinuxBuilder.uuid)\n"), "/dev/vdb holds no ext4 file system (TYPE=btrfs)"),
            (.init(rc: 0, out: "TYPE=ext4\nUUID=0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d\n"), "/dev/vdb holds ext4 with another UUID than the \(LinuxBuilder.uuid) sand gave it"),
            (.init(rc: 0, out: "PTTYPE=dos\nTYPE=ext4\nUUID=\(LinuxBuilder.uuid)\n"), "/dev/vdb holds a partition table (PTTYPE=dos TYPE=ext4)"),
        ]
        for (probe, reason) in cases {
            let b = try LinuxBuilder()
            try b.formatted()
            let result = try await b.run("prepare", shell: shell, pickup: pickup, seal: !pickup, probe: probe)
            #expect(result.exitCode == 22, "\(reason)")
            #expect(result.stderr == reason + "\n")
            #expect(!b.formatted)
            #expect(!b.written)
            #expect(!b.recordedCalls.contains { $0.hasPrefix("mount -t ext4") || $0.hasPrefix("e2fsck") })
        }
    }

    @Test(arguments: shells, [true, false])
    func aPickUpOrSealOfAnotherDiskIsRefusedByTheSameProof(shell: String, pickup: Bool) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        b.disks = "/dev/vda disk\n/dev/vdb disk\n/dev/vdc disk"
        let result = try await b.run("prepare", shell: shell, pickup: pickup, seal: !pickup)
        #expect(result.exitCode == 22)
        #expect(!b.recordedCalls.contains { $0.hasPrefix("mount -t ext4") || $0.hasPrefix("blkid") })
    }

    // MARK: The steps on Linux

    @Test(arguments: shells)
    func eachPythonVersionRunsFromTheToolFolderJobsUse(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        let python = """
            #!/bin/bash
            case "$0" in */opt/hostedtoolcache/Python/*) ;; *) echo "not from /opt/hostedtoolcache" >&2; exit 1 ;; esac
            case "$1" in
              -m) echo "pip 25.1 from somewhere" ;;
              -c) case "$2" in *certifi*) echo 2025.1.31 ;; *) echo "OpenSSL 3.0.13" ;; esac ;;
            esac
            """
        for version in ["3.12.10", "3.13.3"] {
            try b.file(b.toolCache.appendingPathComponent("Python/\(version)/arm64/bin/python3"), python, executable: true)
        }
        let result = try await b.run("python", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB python 3.12.10 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.13"))
        #expect(result.has("SAND_TCB python 3.13.3 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.13"))
    }

    private static func nodeTarball(_ b: LinuxBuilder, printing line: String, exit code: Int) async throws {
        try await b.tarball("node-26.14.0-linux-arm64.tar.gz", ["setup.sh": """
            #!/bin/bash
            d="$RUNNER_TOOL_CACHE/node/26.14.0/arm64"; mkdir -p "$d/bin"
            printf '#!/bin/bash\\necho "\(line)" >&2\\nexit \(code)\\n' > "$d/bin/node"; chmod +x "$d/bin/node"
            touch "$RUNNER_TOOL_CACHE/node/26.14.0/arm64.complete"
            """])
        b.plan = ["setup\tnode\t26.14.0\tnode-26.14.0-linux-arm64.tar.gz\tNode"]
    }

    @Test(arguments: shells)
    func aNodeThatNeedsALibraryTheBuilderLacksIsSkippedWithItsLine(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        try await Self.nodeTarball(
            b, printing: "node: error while loading shared libraries: libatomic.so.1: cannot open shared object file: No such file or directory", exit: 127
        )
        let result = try await b.run("tool", shell: shell, line: 1)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB skipped Node 26.14.0 needs libatomic.so.1, which this builder does not have"))
        #expect(!result.stdout.contains("SAND_TCB installed"))
        #expect(!b.exists(b.toolCache.appendingPathComponent("node")))
    }

    @Test(arguments: shells)
    func aNodeThatDoesNotStartForAnotherReasonStillStopsTheBuild(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        try await Self.nodeTarball(b, printing: "Illegal instruction", exit: 132)
        let result = try await b.run("tool", shell: shell, line: 1)

        #expect(result.exitCode == 8)
        #expect(result.stderr.contains("node --version printed Illegal instruction"))
    }

    @Test(arguments: shells)
    func aPythonThatNeedsALibraryTheBuilderLacksIsSkippedAndTheOthersAreChecked(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        try b.file(b.toolCache.appendingPathComponent("Python/3.12.10/arm64/bin/python3"), """
            #!/bin/bash
            case "$1" in
              -m) echo "pip 25.1 from somewhere" ;;
              -c) case "$2" in *certifi*) echo 2025.1.31 ;; *) echo "OpenSSL 3.0.13" ;; esac ;;
            esac
            """, executable: true)
        try b.file(b.toolCache.appendingPathComponent("Python/3.13.3/arm64/bin/python3"), """
            #!/bin/bash
            echo "ImportError: libsqlite3.so.0: cannot open shared object file: No such file or directory" >&2
            exit 1
            """, executable: true)
        let result = try await b.run("python", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB python 3.12.10 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.13"))
        #expect(result.has("SAND_TCB skipped Python 3.13.3 needs libsqlite3.so.0, which this builder does not have"))
        #expect(!b.exists(b.toolCache.appendingPathComponent("Python/3.13.3")))
        #expect(b.exists(b.toolCache.appendingPathComponent("Python/3.12.10")))
    }

    @Test(arguments: shells)
    func aRubyThatNeedsALibraryTheBuilderLacksIsSkippedWithItsLine(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        try b.file(b.root.appendingPathComponent("lib/aarch64-linux-gnu/libz.so.1"))
        try await b.tarball("ruby-3.3.6-ubuntu-24.04-arm64.tar.gz", [
            "arm64/bin/ruby": "#!/bin/bash\n# libruby.so.3.3\nprintf 3.3.6\n",
            "arm64/bin/gem": "#!/bin/bash\necho 3.5.22",
            "arm64/lib/libruby.so.3.3": "\0libz.so.1\0",
            "arm64/lib/ruby/3.3.0/aarch64-linux/psych.so": "\0libyaml-0.so.2\0",
        ])
        b.plan = ["ruby\tRuby\t3.3.6\truby-3.3.6-ubuntu-24.04-arm64.tar.gz\tRuby"]
        let result = try await b.run("tool", shell: shell, line: 1)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB skipped Ruby 3.3.6 needs libyaml-0.so.2, which this builder does not have"))
        #expect(!b.exists(b.toolCache.appendingPathComponent("Ruby/3.3.6")))
    }

    @Test(arguments: shells)
    func aRubyWithEveryLibraryIsInstalledInPlace(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        for library in ["libz.so.1", "libyaml-0.so.2"] {
            try b.file(b.root.appendingPathComponent("usr/lib/aarch64-linux-gnu/\(library)"))
        }
        try await b.tarball("ruby-3.3.6-ubuntu-24.04-arm64.tar.gz", [
            "arm64/bin/ruby": "#!/bin/bash\n# libruby.so.3.3\nprintf 3.3.6\n",
            "arm64/bin/gem": "#!/bin/bash\necho 3.5.22",
            "arm64/lib/libruby.so.3.3": "\0libz.so.1\0",
            "arm64/lib/ruby/3.3.0/aarch64-linux/psych.so": "\0libyaml-0.so.2\0",
        ])
        b.plan = ["ruby\tRuby\t3.3.6\truby-3.3.6-ubuntu-24.04-arm64.tar.gz\tRuby"]
        let result = try await b.run("tool", shell: shell, line: 1)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(b.exists(b.toolCache.appendingPathComponent("Ruby/3.3.6/arm64.complete")))
        #expect(!result.stdout.contains("SAND_TCB needs "))
    }

    @Test(arguments: shells)
    func aRubyTarballWithoutItsBinaryIsARecordedSkip(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.bound()
        try await b.tarball("ruby-3.3.6-ubuntu-24.04-arm64.tar.gz", ["ruby-3.3.6/bin/ruby": "#!/bin/bash\n"])
        b.plan = ["ruby\tRuby\t3.3.6\truby-3.3.6-ubuntu-24.04-arm64.tar.gz\tRuby"]
        let result = try await b.run("tool", shell: shell, line: 1)

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(result.has("SAND_TCB skipped Ruby 3.3.6 ruby-3.3.6-ubuntu-24.04-arm64.tar.gz has no arm64/bin/ruby"))
    }

    // MARK: finish

    @Test(arguments: shells)
    func finishUnmountsTheBindFirstThenChecksTheVolumeAndSaysItsUUID(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        try b.bound()
        try b.mounted(b.device.path, at: b.volume.path)
        try b.mounted(b.toolCache.path, at: b.installFolder.path)
        let result = try await b.run("finish", shell: shell)

        #expect(result.exitCode == 0, "\(result.stderr)")
        let calls = b.recordedCalls
        let bind = try #require(calls.firstIndex(of: "umount \(b.installFolder.path)"))
        let volume = try #require(calls.firstIndex(of: "umount \(b.volume.path)"))
        let check = try #require(calls.firstIndex(of: "e2fsck -fn \(b.device.path)"))
        let measured = try #require(calls.firstIndex(of: "df -Pk \(b.volume.path)"))
        #expect(measured < bind && bind < volume && volume < check)
        #expect(result.has("SAND_TCB used 2500000"))
        #expect(result.has("SAND_TCB uuid \(LinuxBuilder.uuid)"))
        #expect(result.has("SAND_TCB unmounted"))
        #expect(b.exists(b.volume.appendingPathComponent(".sand-tool-cache")))
    }

    @Test(arguments: shells)
    func aVolumeThatDoesNotPassE2fsckAtTheEndStopsWith15(shell: String) async throws {
        let b = try LinuxBuilder()
        try b.formatted()
        try b.mounted(b.device.path, at: b.volume.path)
        try FileManager.default.createDirectory(at: b.volume, withIntermediateDirectories: true)
        let result = try await b.run("finish", shell: shell, e2fsck: 4)

        #expect(result.exitCode == 15)
        #expect(!result.has("SAND_TCB unmounted"))
    }
}
