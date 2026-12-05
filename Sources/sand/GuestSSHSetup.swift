import Foundation

/// What `ssh` and `scp` need to trust one VM: its pinned host key, under an alias that stays the same when the
/// health check finds the VM at a new address.
struct SSHIdentity: Sendable, Equatable {
    let hostKeyAlias: String
    let knownHosts: String

    init(vm: String, files: VMSSHFiles) {
        hostKeyAlias = "sand-" + SSHFileStore.safeName(vm)
        knownHosts = files.knownHosts.path
    }
}

enum SSHPublicKey {
    static let ed25519 = "ssh-ed25519"

    /// The last `ssh-ed25519 <base64>` line of the output, rebuilt from its decoded key so nothing else from the
    /// guest reaches the known-hosts file. The key blob must be exactly the type name and 32 key bytes.
    static func ed25519Line(in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2, fields[0] == ed25519, let blob = Data(base64Encoded: String(fields[1])),
                  let key = keyBytes(blob) else {
                continue
            }
            return "\(ed25519) \(wireFormat(key).base64EncodedString())"
        }
        return nil
    }

    static func wireFormat(_ key: Data) -> Data {
        var blob = Data()
        for field in [Data(ed25519.utf8), key] {
            blob.append(contentsOf: withUnsafeBytes(of: UInt32(field.count).bigEndian, Array.init))
            blob.append(field)
        }
        return blob
    }

    private static func keyBytes(_ blob: Data) -> Data? {
        let bytes = [UInt8](blob)
        let name = Array(ed25519.utf8)
        guard bytes.count == 4 + name.count + 4 + 32,
              Array(bytes[0..<4]) == [0, 0, 0, UInt8(name.count)],
              Array(bytes[4..<(4 + name.count)]) == name,
              Array(bytes[(4 + name.count)..<(8 + name.count)]) == [0, 0, 0, 32] else {
            return nil
        }
        return Data(bytes[(8 + name.count)...])
    }
}

/// Fixed scripts that run in the guest through the Tart guest agent. Nothing from the guest or the config is ever
/// written into them.
enum GuestScripts {
    static let noSudoExit: Int32 = 90
    static let hostKeyExit: Int32 = 91

    // The new key is made before the old ones go, so a guest whose ssh-keygen fails keeps a working sshd. macOS starts
    // sshd for each connection, so only Linux restarts it.
    static let hostKey = """
        set -u
        if ! sudo -n true 2>/dev/null; then
          echo "sand: sudo -n is not available" >&2
          exit \(noSudoExit)
        fi
        sudo -n /bin/sh -c 'set -eu; umask 022; rm -f /etc/ssh/sand_host_key /etc/ssh/sand_host_key.pub; \
        ssh-keygen -q -t ed25519 -N "" -C "" -f /etc/ssh/sand_host_key; rm -f /etc/ssh/ssh_host_*; \
        mv /etc/ssh/sand_host_key /etc/ssh/ssh_host_ed25519_key; mv /etc/ssh/sand_host_key.pub /etc/ssh/ssh_host_ed25519_key.pub; \
        if [ "$(uname -s)" = Linux ]; then systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service; fi' || exit \(hostKeyExit)
        cat /etc/ssh/ssh_host_ed25519_key.pub
        """
}

enum GuestSSHSetupOutcome: Sendable, Equatable {
    // vm.ssh.verify is off: no call was made.
    case off
    case verified(SSHIdentity)
    // auto, after a warning: the VM runs as it did before verify existed.
    case skipped(String)
    // required: the VM must not be used.
    case failed(String)
}

/// Pins a fresh host key for one VM through the Tart guest agent before sand opens any SSH connection to it.
struct GuestSSHSetup: Sendable {
    let tart: Tart
    let ssh: Config.SSH
    let image: String
    let files: SSHFileStore?
    let pollInterval: TimeInterval
    let logger: Logger

    func run(vm: String) async throws -> GuestSSHSetupOutcome {
        let mode = ssh.resolvedVerify
        guard mode != .off else {
            return .off
        }
        guard let files else {
            return refuse(vm: vm, mode: mode, "sand has no folder for the VM's SSH files")
        }
        let timeout = ssh.resolvedAgentTimeout
        logger.info("VM \(vm): waiting up to \(Int(timeout))s for the Tart guest agent (vm.ssh.verify: \(mode.rawValue))")
        switch try await tart.waitForGuestAgent(name: vm, timeout: timeout, interval: pollInterval) {
        case .answered:
            break
        case .noExecCommand(let detail):
            return refuse(vm: vm, mode: mode, "this Tart has no exec command (\(detail)); Tart 2.27.3 or later has one")
        case .silent(let detail):
            return refuse(vm: vm, mode: mode, "the Tart guest agent did not answer within \(Int(timeout))s (\(detail)); the image \(image) may not include it")
        }
        let output: String
        do {
            output = try await tart.exec(name: vm, command: ["/bin/sh", "-c", GuestScripts.hostKey]).stdout
        } catch let ProcessRunnerError.failed(exitCode, _, _, _) where exitCode == GuestScripts.noSudoExit {
            return refuse(vm: vm, mode: mode, "the guest agent's user cannot run sudo without a password")
        } catch let ProcessRunnerError.failed(exitCode, _, _, _) where exitCode == GuestScripts.hostKeyExit {
            return refuse(vm: vm, mode: mode, "the guest could not make a new host key with ssh-keygen and restart sshd")
        } catch {
            try Task.checkCancellation()
            return refuse(vm: vm, mode: mode, "tart exec failed: \(String(describing: error))")
        }
        guard let hostKey = SSHPublicKey.ed25519Line(in: output) else {
            return refuse(vm: vm, mode: mode, "the guest printed no ed25519 host key")
        }
        let vmFiles: VMSSHFiles
        do {
            vmFiles = try files.create(vm: vm)
            let identity = SSHIdentity(vm: vm, files: vmFiles)
            try vmFiles.write(Data("\(identity.hostKeyAlias) \(hostKey)\n".utf8), to: vmFiles.knownHosts)
            logger.info("VM \(vm): pinned a new host key")
            return .verified(identity)
        } catch {
            files.remove(vm: vm)
            return refuse(vm: vm, mode: mode, "sand cannot keep the VM's SSH files: \(String(describing: error))")
        }
    }

    private func refuse(vm: String, mode: Config.SSH.Verify, _ reason: String) -> GuestSSHSetupOutcome {
        if mode == .required {
            logger.error("VM \(vm): vm.ssh.verify is required, but \(reason); not using this VM")
            return .failed(reason)
        }
        logger.warning("VM \(vm): host key pinning skipped because \(reason); using password login without a host key check")
        return .skipped(reason)
    }
}
