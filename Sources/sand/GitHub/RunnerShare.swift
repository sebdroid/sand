import Foundation

struct RunnerInstall: Sendable, Equatable {
    let platform: String
    let assembled: Bool
}

// The unpacked runner of one version and platform, attached read-only to one VM. On macOS it is a named share on
// Tart's default tag, which the guest mounts by itself under /Volumes/My Shared Files. On Linux nothing mounts by
// itself, so it has a tag of its own: mounting it never touches the default tag that a preRun may mount.
struct RunnerShare: Sendable, Equatable {
    static let name = "sand-actions-runner"
    static let tag = "sand-actions-runner"
    static let macOSPath = "/Volumes/My Shared Files/sand-actions-runner"
    static let linuxPath = "/mnt/sand-actions-runner"
    static let defaultWaitSeconds = 30

    let guest: GuestOS
    let platform: String
    let version: String
    let treePath: String

    var mount: Tart.DirectoryMount {
        switch guest {
        case .macos:
            return Tart.DirectoryMount(hostPath: treePath, name: Self.name, readOnly: true)
        case .linux:
            return Tart.DirectoryMount(hostPath: treePath, name: nil, readOnly: true, tag: Self.tag)
        }
    }

    // The layout that started on both guests in the probe: the top-level files and bin copied to the guest's disk,
    // because the runner takes its root from bin's real path and writes there, and externals a link into the share.
    // Exit 3: the share is not readable. 4: putting the runner together failed. 5: no passwordless sudo. 6: the mount
    // failed.
    static func assembleCommand(guest: GuestOS, sharePath: String? = nil, waitSeconds: Int = defaultWaitSeconds) -> String {
        let start: String
        let end: String
        switch guest {
        case .macos:
            start = "S=\"\(sharePath ?? macOSPath)\"; R=~/actions-runner; i=0; while [ ! -d \"$S\" ] && [ $i -lt \(waitSeconds) ]; do sleep 1; i=$((i + 1)); done"
            end = "echo \"Runner assembled from the share after ${i}s\""
        case .linux:
            start = "S=\"\(sharePath ?? linuxPath)\"; R=~/actions-runner; if ! mount | grep -qF \" on $S \"; then sudo -n true || exit 5; sudo -n mkdir -p \"$S\" && sudo -n mount -t virtiofs -o ro \(tag) \"$S\" || exit 6; fi"
            end = "echo \"Runner assembled from the share\""
        }
        return [environment, start, assembly, end].joined(separator: "; ")
    }

    // The probe ran its layout with the system's tools first on PATH and this umask. A login shell keeps the image's
    // PATH, where a GNU cp or ln from Homebrew could otherwise come first.
    static let environment = "PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH; umask 022"

    static let assembly = [
        "head -c 1 \"$S/bin/Runner.Listener\" > /dev/null || exit 3",
        "rm -rf \"$R\" && mkdir \"$R\" || exit 4",
        "for f in \"$S\"/* \"$S\"/.[!.]*; do [ -e \"$f\" ] || continue; n=${f##*/}; case $n in bin|externals) continue ;; esac; if [ -d \"$f\" ]; then ln -s \"$f\" \"$R/$n\" || exit 4; else cp -p \"$f\" \"$R/$n\" || exit 4; fi; done",
        "cp -pR \"$S/bin\" \"$R/bin\" && ln -s \"$S/externals\" \"$R/externals\" || exit 4"
    ].joined(separator: "; ")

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
            return "the guest could not mount the runner share, because it has no virtiofs or the share is not attached\(line)"
        default:
            return "putting the runner together from the share exited with \(exitCode)\(line)"
        }
    }
}
