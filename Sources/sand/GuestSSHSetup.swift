import Foundation

/// What `ssh` and `scp` need for one VM: its pinned host key, under an alias that stays the same when the health
/// check finds the VM at a new address, and the VM's own login key.
struct SSHIdentity: Sendable, Equatable {
    let hostKeyAlias: String
    let knownHosts: String
    let privateKey: String

    init(vm: String, files: VMSSHFiles) {
        hostKeyAlias = "sand-" + SSHFileStore.safeName(vm)
        knownHosts = files.knownHosts.path
        privateKey = files.privateKey.path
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
        blob.appendString(Data(ed25519.utf8))
        blob.appendString(key)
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
    static let authorizedKeysExit: Int32 = 92
    static let dropInExit: Int32 = 93
    static let dropInIgnoredExit: Int32 = 94
    // $0 of the login key script; $1 is the validated vm.ssh.user, the only value from the config it gets.
    static let loginKeyName = "sand-login-key"
    static let dropIn = "/etc/ssh/sshd_config.d/00-sand.conf"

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

    // The public key arrives on standard input and is appended as the SSH user. sshd uses the first value it reads
    // for each setting and reads sshd_config.d in lexical order, so 00-sand.conf comes before the image's own files.
    // sshd -T -C then shows whether sshd applies it to the SSH user, with Match blocks for that user evaluated; the
    // address comes from the range RFC 5737 keeps for documentation. A drop-in that failed or is not applied is taken
    // out again, so a guest that falls back to password login still accepts one.
    static let loginKey = """
        set -u
        if ! sudo -n true 2>/dev/null; then
          echo "sand: sudo -n is not available" >&2
          exit \(noSudoExit)
        fi
        undo() {
          sudo -n /bin/sh -c 'rm -f \(dropIn); \
        if [ "$(uname -s)" = Linux ]; then systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service; fi' >/dev/null 2>&1
          exit "$1"
        }
        sudo -n -H -u "$1" /bin/sh -c 'set -eu; umask 077; IFS= read -r key; case "$key" in "ssh-ed25519 "*) ;; *) exit 1;; esac; \
        mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"; printf "%s\\n" "$key" >> "$HOME/.ssh/authorized_keys"; \
        chmod 600 "$HOME/.ssh/authorized_keys"' || exit \(authorizedKeysExit)
        sudo -n /bin/sh -c 'set -eu; mkdir -p /etc/ssh/sshd_config.d; \
        printf "PasswordAuthentication no\\nKbdInteractiveAuthentication no\\n" > \(dropIn); chmod 644 \(dropIn); \
        if [ "$(uname -s)" = Linux ]; then systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service; fi' || undo \(dropInExit)
        settings=$(sudo -n /usr/sbin/sshd -T -C "user=$1,host=sand,addr=192.0.2.1" 2>/dev/null) || undo \(dropInIgnoredExit)
        printf "%s\\n" "$settings" | grep -qx "passwordauthentication no" || undo \(dropInIgnoredExit)
        printf "%s\\n" "$settings" | grep -qx "kbdinteractiveauthentication no" || undo \(dropInIgnoredExit)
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

/// Pins a fresh host key for one VM and gives it a login key of its own, through the Tart guest agent, before sand
/// opens any SSH connection to it.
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
            output = try await script(vm: vm, ["/bin/sh", "-c", GuestScripts.hostKey]).stdout
        } catch let timeout as TimeoutError {
            return refuse(vm: vm, mode: mode, Self.scriptTimedOut(timeout))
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
        let identity: SSHIdentity
        let loginKey = SSHLoginKey.generate()
        do {
            let vmFiles = try files.create(vm: vm)
            identity = SSHIdentity(vm: vm, files: vmFiles)
            try vmFiles.write(Data("\(identity.hostKeyAlias) \(hostKey)\n".utf8), to: vmFiles.knownHosts)
            try vmFiles.write(Data(loginKey.privateKeyFile.utf8), to: vmFiles.privateKey)
        } catch {
            files.remove(vm: vm)
            return refuse(vm: vm, mode: mode, "sand cannot keep the VM's SSH files: \(String(describing: error))")
        }
        logger.info("VM \(vm): pinned a new host key")
        if let reason = try await installLoginKey(vm: vm, publicLine: loginKey.publicLine) {
            files.remove(vm: vm)
            return refuse(vm: vm, mode: mode, reason)
        }
        logger.info("VM \(vm): login key in place and password login off")
        return .verified(identity)
    }

    private func installLoginKey(vm: String, publicLine: String) async throws -> String? {
        do {
            _ = try await script(
                vm: vm,
                ["/bin/sh", "-c", GuestScripts.loginKey, GuestScripts.loginKeyName, ssh.user],
                standardInput: .data(Data((publicLine + "\n").utf8))
            )
            return nil
        } catch let timeout as TimeoutError {
            return Self.scriptTimedOut(timeout)
        } catch {
            if case let ProcessRunnerError.failed(exitCode, _, _, _) = error, let reason = loginKeyFailure(exitCode) {
                return reason
            }
            try Task.checkCancellation()
            return "tart exec failed: \(String(describing: error))"
        }
    }

    // The agent answered, so a script that never ends is a guest that hangs, and it would hold its VM and slot for good.
    private func script(vm: String, _ command: [String], standardInput: StandardInput? = nil) async throws -> ProcessResult {
        try await runWithTimeout(ssh.resolvedAgentTimeout) { [tart] in
            try await tart.exec(name: vm, command: command, standardInput: standardInput)
        }
    }

    private static func scriptTimedOut(_ timeout: TimeoutError) -> String {
        "the guest's setup script did not finish within \(Int(timeout.seconds))s"
    }

    private func loginKeyFailure(_ exitCode: Int32) -> String? {
        switch exitCode {
        case GuestScripts.noSudoExit:
            return "the guest agent's user cannot run sudo without a password"
        case GuestScripts.authorizedKeysExit:
            return "the guest could not add the login key to the authorized_keys of \(ssh.user)"
        case GuestScripts.dropInExit:
            return "the guest could not write \(GuestScripts.dropIn) and restart sshd"
        case GuestScripts.dropInIgnoredExit:
            return "the guest's sshd does not apply \(GuestScripts.dropIn), so password login would stay on"
        default:
            return nil
        }
    }

    private func refuse(vm: String, mode: Config.SSH.Verify, _ reason: String) -> GuestSSHSetupOutcome {
        if mode == .required {
            logger.error("VM \(vm): vm.ssh.verify is required, but \(reason); not using this VM")
            return .failed(reason)
        }
        logger.warning("VM \(vm): host key pinning and the login key skipped because \(reason); using password login without a host key check")
        return .skipped(reason)
    }
}
