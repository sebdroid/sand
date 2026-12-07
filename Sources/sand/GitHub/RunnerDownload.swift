import Foundation

// With vm.runnerCache false, the guest downloads the runner itself from github.com. The Mac resolves the version and
// the SHA-256 digest from the release API, so the guest needs neither api.github.com nor a token, and checks the file
// against that digest before it unpacks it. Exit 20: the download failed. 21: the digest differs, and the file is
// deleted. 22: unpacking failed.
enum RunnerDownload {
    static let remoteFile = "$HOME/.sand/runner.tar.gz"
    // Nothing else bounds the download, since SSH keeps a live link open however long a transfer stalls behind it.
    static let curlLimits = "--connect-timeout 30 --speed-limit 10240 --speed-time 60"

    static func command(asset: RunnerAsset, digest: String, path: String = RunnerShare.systemPath) -> String {
        [
            "PATH=\(path):$PATH; umask 022",
            "u='\(asset.url.absoluteString)'",
            "d='\(digest)'",
            "f=\"\(remoteFile)\"; R=~/actions-runner",
            "mkdir -p \"$HOME/.sand\" && curl -fsSL --retry 3 \(curlLimits) -o \"$f\" \"$u\" || exit 20",
            "h=$( (shasum -a 256 \"$f\" 2> /dev/null || sha256sum \"$f\") | cut -d' ' -f1 )",
            "[ \"$h\" = \"$d\" ] || { rm -f \"$f\"; echo \"digest $h, expected $d\" >&2; exit 21; }",
            "rm -rf \"$R\" && mkdir -p \"$R\" && tar -xzf \"$f\" -C \"$R\" && rm -f \"$f\" || exit 22",
            "echo \"Runner downloaded\"",
        ].joined(separator: "; ")
    }

    static func failure(vm: String, version: String, digest: String, exitCode: Int32, stderr: String) -> RunnerDownloadError {
        let last = stderr
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
            .map { String($0.prefix(200)) } ?? "no output"
        let line: String
        switch exitCode {
        case 20:
            line = "runnerCache false: VM \(vm) could not download runner \(version) from github.com: \(last)"
        case 21:
            let actual = last.hasPrefix("digest ") ? last.dropFirst("digest ".count).prefix { $0 != "," } : "unknown"
            line = "runnerCache false: VM \(vm) downloaded runner \(version), but its SHA-256 is \(actual), not the published \(digest); the file was deleted"
        case 22:
            line = "runnerCache false: VM \(vm) could not unpack runner \(version): \(last)"
        default:
            line = "runnerCache false: VM \(vm) could not get runner \(version) (exit \(exitCode)): \(last)"
        }
        return RunnerDownloadError(exitCode: exitCode, line: line)
    }
}

struct RunnerDownloadError: LocalizedError, Equatable {
    let exitCode: Int32
    let line: String

    // The guest could not reach github.com or the transfer stalled: an outage outside the VM, like a failed pull, so
    // it never counts toward a park. A digest that differs or an archive that does not unpack is the VM's own.
    var isOutage: Bool {
        exitCode == 20
    }

    var errorDescription: String? {
        line
    }
}
