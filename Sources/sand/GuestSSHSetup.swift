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
    static let sshdRestartExit: Int32 = 95
    static let keyLoginOffExit: Int32 = 96
    // $0 of the login key script; $1 is the validated vm.ssh.user, the only value from the config it gets.
    static let loginKeyName = "sand-login-key"
    // The login key script's last line of output. tart exec can exit 0 without the guest's exit status when the agent's
    // stream ends early, so a clean exit alone does not show the script finished.
    static let loginKeyDone = "sand: login key in place"
    static let dropIn = "/etc/ssh/sshd_config.d/00-sand.conf"
    // Outside sshd_config.d, so no Include pattern reads it before it is complete.
    static let stagedDropIn = "/etc/ssh/sand_sshd_config.new"
    private static let restartSSHDOnLinux = #"if [ "$(uname -s)" = Linux ]; then systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service; fi"#

    // A cut at any line leaves sshd a host key: the new key is made under a name sshd does not read and swapped in with
    // one rename, and the image's other keys go only after that. Between the two moves the old .pub sits beside the
    // new key, which sshd logs and then ignores. macOS starts sshd for each connection, so only Linux restarts it. A
    // failed restart may leave sshd stopped, so it has a code of its own that sand does not fall back from.
    static let hostKey = """
        set -u
        if ! sudo -n true 2>/dev/null; then
          echo "sand: sudo -n is not available" >&2
          exit \(noSudoExit)
        fi
        sudo -n rm -f /etc/ssh/sand_host_key /etc/ssh/sand_host_key.pub || exit \(hostKeyExit)
        sudo -n /bin/sh -c 'umask 022; exec ssh-keygen -q -t ed25519 -N "" -C "" -f /etc/ssh/sand_host_key' || exit \(hostKeyExit)
        sudo -n mv -f /etc/ssh/sand_host_key /etc/ssh/ssh_host_ed25519_key || exit \(hostKeyExit)
        sudo -n mv -f /etc/ssh/sand_host_key.pub /etc/ssh/ssh_host_ed25519_key.pub || exit \(hostKeyExit)
        sudo -n find /etc/ssh -maxdepth 1 -name "ssh_host_*" ! -name ssh_host_ed25519_key ! -name ssh_host_ed25519_key.pub -delete || exit \(hostKeyExit)
        sudo -n /bin/sh -c '\(restartSSHDOnLinux)' || exit \(sshdRestartExit)
        cat /etc/ssh/ssh_host_ed25519_key.pub
        """

    // The public key arrives on standard input and is appended as the SSH user and read back, and sshd -T has to show
    // that sshd would accept it from that file, all before anything turns password login off, so a cut at any line
    // leaves a login that works. sshd uses the first value it reads for each setting and reads sshd_config.d in
    // lexical order, so 00-sand.conf comes before the image's own files. It moves in with one rename, which turns
    // password login off on macOS; on Linux the restart does, as the last step. sshd -T -C evaluates Match blocks for
    // the SSH user; the address comes from the range RFC 5737 keeps for documentation. A drop-in that failed or is not
    // applied is taken out again, so a guest that falls back to password login still accepts one. If that fails too,
    // the script exits with a code sand does not know, and sand gives the VM up.
    static let loginKey = """
        set -u
        if ! sudo -n true 2>/dev/null; then
          echo "sand: sudo -n is not available" >&2
          exit \(noSudoExit)
        fi
        undo() {
          sudo -n /bin/sh -c 'set -e; rm -f \(stagedDropIn) \(dropIn); \(restartSSHDOnLinux)' >/dev/null 2>&1 || exit 1
          exit "$1"
        }
        sudo -n -H -u "$1" /bin/sh -c 'set -eu; umask 077; IFS= read -r key; case "$key" in "ssh-ed25519 "*) ;; *) exit 1;; esac; \
        mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"; printf "%s\\n" "$key" >> "$HOME/.ssh/authorized_keys"; \
        chmod 600 "$HOME/.ssh/authorized_keys"; grep -qxF -- "$key" "$HOME/.ssh/authorized_keys"' || exit \(authorizedKeysExit)
        keys=$(sudo -n /usr/sbin/sshd -T -C "user=$1,host=sand,addr=192.0.2.1" 2>/dev/null) || exit \(keyLoginOffExit)
        printf "%s\\n" "$keys" | grep -qx "pubkeyauthentication yes" || exit \(keyLoginOffExit)
        printf "%s\\n" "$keys" | grep -Eq '^authorizedkeysfile (.* )?(%h/)?\\.ssh/authorized_keys( |$)' || exit \(keyLoginOffExit)
        sudo -n /bin/sh -c 'set -eu; mkdir -p /etc/ssh/sshd_config.d; \
        printf "PasswordAuthentication no\\nKbdInteractiveAuthentication no\\n" > \(stagedDropIn); chmod 644 \(stagedDropIn)' || undo \(dropInExit)
        sudo -n mv -f \(stagedDropIn) \(dropIn) || undo \(dropInExit)
        settings=$(sudo -n /usr/sbin/sshd -T -C "user=$1,host=sand,addr=192.0.2.1" 2>/dev/null) || undo \(dropInIgnoredExit)
        printf "%s\\n" "$settings" | grep -qx "passwordauthentication no" || undo \(dropInIgnoredExit)
        printf "%s\\n" "$settings" | grep -qx "kbdinteractiveauthentication no" || undo \(dropInIgnoredExit)
        sudo -n /bin/sh -c '\(restartSSHDOnLinux)' || undo \(dropInExit)
        echo "\(loginKeyDone)"
        """
}

enum GuestSSHSetupOutcome: Sendable, Equatable {
    // vm.ssh.verify is off: no call was made.
    case off
    case verified(SSHIdentity)
    // auto, after a warning: the VM runs as it did before verify existed.
    case skipped(String)
    // The VM must not be used: required, or a guest whose setup did not finish under either mode.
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
            if let state = try await notRunning(vm: vm) {
                let reason = "Tart does not report the VM as running (\(state)) after the Tart guest agent stayed silent for \(Int(timeout))s"
                logger.error("VM \(vm): \(reason), so sand does not fall back to password login without a host key check; not using this VM")
                return .failed(reason)
            }
            return refuse(vm: vm, mode: mode, "the Tart guest agent did not answer within \(Int(timeout))s (\(detail)); the image \(image) may not include it")
        }
        let output: String
        switch try await script(vm: vm, "host key", ["/bin/sh", "-c", GuestScripts.hostKey], failure: hostKeyFailure) {
        case .finished(let stdout):
            output = stdout
        case .failed(let reason):
            return refuse(vm: vm, mode: mode, reason)
        case .unfinished(let reason):
            return giveUp(vm: vm, reason)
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
        let loginKeyEnd = try await script(
            vm: vm,
            "login key",
            ["/bin/sh", "-c", GuestScripts.loginKey, GuestScripts.loginKeyName, ssh.user],
            standardInput: .data(Data((loginKey.publicLine + "\n").utf8)),
            failure: loginKeyFailure
        )
        switch loginKeyEnd {
        case .finished(let stdout) where !stdout.split(whereSeparator: \.isNewline).contains(Substring(GuestScripts.loginKeyDone)):
            files.remove(vm: vm)
            return giveUp(vm: vm, "the login key script exited without saying it finished")
        case .finished:
            logger.info("VM \(vm): login key in place and password login off")
            return .verified(identity)
        case .failed(let reason):
            files.remove(vm: vm)
            return refuse(vm: vm, mode: mode, reason)
        case .unfinished(let reason):
            files.remove(vm: vm)
            return giveUp(vm: vm, reason)
        }
    }

    private enum ScriptEnd {
        case finished(stdout: String)
        // The script exited with one of the codes it uses only where the guest still takes the password.
        case failed(String)
        // Cut by the time limit, ended without one of the script's codes, or with one that says sshd may be down: what
        // the guest accepts is not known.
        case unfinished(String)
    }

    // The agent answered, so a script that never ends is a guest that hangs, and it would hold its VM and slot for good.
    // Ending tart exec undoes nothing in the guest, and the guest agent may not even stop the command.
    private func script(
        vm: String,
        _ name: String,
        _ command: [String],
        standardInput: StandardInput? = nil,
        failure: (Int32) -> ScriptEnd?
    ) async throws -> ScriptEnd {
        do {
            let result = try await runWithTimeout(ssh.resolvedAgentTimeout) { [tart] in
                try await tart.exec(name: vm, command: command, standardInput: standardInput)
            }
            return .finished(stdout: result.stdout)
        } catch let timeout as TimeoutError {
            return .unfinished("the \(name) script did not finish within \(Int(timeout.seconds))s")
        } catch {
            if case let ProcessRunnerError.failed(exitCode, _, _, _) = error, let end = failure(exitCode) {
                return end
            }
            try Task.checkCancellation()
            return .unfinished("tart exec ended without the \(name) script's own result: \(String(describing: error))")
        }
    }

    private func hostKeyFailure(_ exitCode: Int32) -> ScriptEnd? {
        switch exitCode {
        case GuestScripts.noSudoExit:
            return .failed("the guest agent's user cannot run sudo without a password")
        case GuestScripts.hostKeyExit:
            return .failed("the guest could not make a new host key and put it in place")
        case GuestScripts.sshdRestartExit:
            return .unfinished("the guest's sshd did not restart after the host key changed, so it may be stopped")
        default:
            return nil
        }
    }

    private func loginKeyFailure(_ exitCode: Int32) -> ScriptEnd? {
        switch exitCode {
        case GuestScripts.noSudoExit:
            return .failed("the guest agent's user cannot run sudo without a password")
        case GuestScripts.authorizedKeysExit:
            return .failed("the guest could not add the login key to the authorized_keys of \(ssh.user)")
        case GuestScripts.keyLoginOffExit:
            return .failed("the guest's sshd would not accept a login key from ~/.ssh/authorized_keys for \(ssh.user)")
        case GuestScripts.dropInExit:
            return .failed("the guest could not write \(GuestScripts.dropIn) and restart sshd")
        case GuestScripts.dropInIgnoredExit:
            return .failed("the guest's sshd does not apply \(GuestScripts.dropIn), so password login would stay on")
        default:
            return nil
        }
    }

    // The silent-agent fallback is for an image without the agent. The address sand has for a VM that is not running
    // may be left over from an earlier VM, and a login there without a host key check could reach another machine.
    private func notRunning(vm: String) async throws -> String? {
        do {
            switch try await tart.status(name: vm) {
            case .running:
                return nil
            case .stopped:
                return "stopped"
            case .suspended:
                return "suspended"
            case .missing:
                return "not listed"
            }
        } catch {
            try Task.checkCancellation()
            return "tart list failed: \(Tart.firstLine(String(describing: error)))"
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

    // A half-changed guest may already refuse the password, and a fresh VM costs less than the whole SSH wait, so
    // auto does not fall back here.
    private func giveUp(vm: String, _ reason: String) -> GuestSSHSetupOutcome {
        logger.error("VM \(vm): the guest's SSH setup did not finish, so sand cannot tell which logins it accepts (\(reason)); not using this VM")
        return .failed(reason)
    }
}
