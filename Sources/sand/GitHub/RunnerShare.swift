import Foundation

struct RunnerInstall: Sendable, Equatable {
    let platform: String
    let system: String?
    let assembled: Bool
}

// The unpacked runner of one version and platform, attached read-only to one VM as a virtio-fs device of its own tag,
// which sand mounts in the guest itself. A macOS image that cannot mount it without root, as a fallback, gets it as a
// named folder on Tart's default tag, which the guest mounts by itself under /Volumes/My Shared Files.
struct RunnerShare: Sendable, Equatable {
    static let name = "sand-actions-runner"
    static let tag = "sand-actions-runner"
    static let macOSPath = "$HOME/.sand/runner-cache"
    static let macOSDefaultTagPath = "/Volumes/My Shared Files/sand-actions-runner"
    static let linuxPath = "/mnt/sand-actions-runner"
    static let defaultWaitSeconds = 30

    enum Attachment: Sendable, Equatable {
        case ownTag
        case defaultTag

        var label: String {
            switch self {
            case .ownTag: "own tag"
            case .defaultTag: "default tag"
            }
        }
    }

    let vm: String
    let guest: GuestOS
    let platform: String
    let version: String
    let treePath: String
    var attachment: Attachment = .ownTag

    var mount: Tart.DirectoryMount {
        switch attachment {
        case .ownTag:
            return Tart.DirectoryMount(hostPath: treePath, name: nil, readOnly: true, tag: Self.tag)
        case .defaultTag:
            return Tart.DirectoryMount(hostPath: treePath, name: Self.name, readOnly: true)
        }
    }

    // Copies the top-level files, because run.sh resolves its own path and writes run-helper.sh next to it, and keeps
    // bin a real folder holding copies of the apphosts and their entry files, because the apphosts resolve their own
    // path and the runner takes its root from there: with bin linked, the root lands on the read-only share and the
    // runner cannot start. Everything else is linked. Exit 3: the share is not readable. 4: putting the runner together
    // failed. 5: no passwordless sudo (Linux). 6: the mount failed. 7: the tag is not attached. 8: mount_virtiofs needs
    // root and there is no passwordless sudo (macOS). 127: mount_virtiofs is missing.
    static func assembleCommand(
        guest: GuestOS,
        attachment: Attachment = .ownTag,
        sharePath: String? = nil,
        waitSeconds: Int = defaultWaitSeconds,
        path: String = systemPath
    ) -> String {
        let start: String
        var end = "echo \"Runner assembled from the share\""
        switch (guest, attachment) {
        case (.macos, .ownTag):
            start = "S=\"\(sharePath ?? macOSPath)\"; R=~/actions-runner; if ! mount | grep -qF \" on $S \"; then mkdir -p \"$S\" || exit 4; "
                + "command -v mount_virtiofs > /dev/null || { echo \"mount_virtiofs: command not found\" >&2; exit 127; }; "
                + "if ! out=$(mount_virtiofs -r \(tag) \"$S\" 2>&1); then "
                + "case $out in *\"not found\"*) printf \"%s\\n\" \"$out\" >&2; exit 7 ;; esac; "
                + "sudo -n true 2> /dev/null || { printf \"%s\\n\" \"$out\" >&2; exit 8; }; "
                + "sudo -n mount_virtiofs -r \(tag) \"$S\" || exit 6; fi; fi"
        case (.macos, .defaultTag):
            start = "S=\"\(sharePath ?? macOSDefaultTagPath)\"; R=~/actions-runner; i=0; while [ ! -d \"$S\" ] && [ $i -lt \(waitSeconds) ]; do sleep 1; i=$((i + 1)); done"
            end = "echo \"Runner assembled from the share after ${i}s\""
        case (.linux, _):
            start = "S=\"\(sharePath ?? linuxPath)\"; R=~/actions-runner; if ! mount | grep -qF \" on $S \"; then sudo -n true || exit 5; sudo -n mkdir -p \"$S\" && sudo -n mount -t virtiofs -o ro \(tag) \"$S\" || exit 6; fi"
        }
        return ["PATH=\(path):$PATH; umask 022", start, assembly, end].joined(separator: "; ")
    }

    // The assembly was tested with the system's tools first on PATH and this umask. A login shell keeps the image's
    // PATH, where a GNU cp or ln from Homebrew could otherwise come first.
    static let systemPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    private static let assembly = [
        "head -c 1 \"$S/bin/Runner.Listener\" > /dev/null || exit 3",
        "rm -rf \"$R\" && mkdir \"$R\" || exit 4",
        "for f in \"$S\"/* \"$S\"/.[!.]*; do [ -e \"$f\" ] || continue; n=${f##*/}; case $n in bin|externals) continue ;; esac; if [ -d \"$f\" ]; then ln -s \"$f\" \"$R/$n\" || exit 4; else cp -p \"$f\" \"$R/$n\" || exit 4; fi; done",
        "mkdir \"$R/bin\" || exit 4",
        "for f in \"$S/bin\"/*; do [ -f \"$f\" ] && [ -x \"$f\" ] && [ -f \"$f.dll\" ] || continue; n=${f##*/}; for x in \"\" .dll .deps.json .runtimeconfig.json; do [ ! -f \"$f$x\" ] || cp -p \"$f$x\" \"$R/bin/$n$x\" || exit 4; done; done",
        "for f in \"$S/bin\"/* \"$S/bin\"/.[!.]*; do [ -e \"$f\" ] || continue; n=${f##*/}; [ -e \"$R/bin/$n\" ] || [ -L \"$R/bin/$n\" ] || ln -s \"$f\" \"$R/bin/$n\" || exit 4; done",
        "ln -s \"$S/externals\" \"$R/externals\" || exit 4",
    ].joined(separator: "; ")

    // The tags the guest's virtio-fs devices carry, for the log when the mount fails.
    static let tagsCommand = "ioreg -l | grep -i AppleVirtIOFSTag"

    static func tags(ioregOutput: String) -> [String] {
        var tags: [String] = []
        for line in ioregOutput.split(whereSeparator: \.isNewline) {
            guard let equals = line.lastIndex(of: "=") else {
                continue
            }
            let tag = line[line.index(after: equals)...].trimmingCharacters(in: CharacterSet(charactersIn: "\" <>").union(.whitespaces))
            if !tag.isEmpty, !tags.contains(tag) {
                tags.append(tag)
            }
        }
        return tags
    }

    static func reason(exitCode: Int32, stderr: String) -> String {
        let line = stderr
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            .map { " (\($0.prefix(200)))" } ?? ""
        switch exitCode {
        case 3:
            return "the runner share is not readable in the guest\(line)"
        case 4:
            return "putting the runner together from the share failed\(line)"
        case 5:
            return "mounting the runner share needs passwordless sudo in the guest\(line)"
        case 6:
            return "the guest could not mount the runner share\(line)"
        case 7:
            return "the guest does not see the device \(tag)\(line)"
        case 8:
            return "mounting the runner share needs root in this guest, and it has no passwordless sudo\(line)"
        case 127:
            return "the guest has no mount_virtiofs\(line)"
        default:
            return "putting the runner together from the share exited with \(exitCode)\(line)"
        }
    }
}
