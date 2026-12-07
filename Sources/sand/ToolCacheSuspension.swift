import Darwin
import Foundation
import Synchronization

// Suspending a tool cache builder so a job can boot in its place, and resuming it later. Tart saves a suspendable VM's
// state to disk and ends its tart run, so a suspended macOS builder holds no slot and a Linux one no memory. Each Mac
// proves the whole order on a throwaway clone, per guest system and network mode, before any build relies on it.
enum ToolCacheSuspension {
    static let probePrefix = "sand-suspend-probe-"
    // What sand passes for a suspendable builder, which a restore needs to be the same: one extra disk, one share on the
    // default tag, and --suspendable. Graphics, audio and the clipboard follow the base VM's config, as the probe's do.
    static let devices = "disk=1 share=default-tag dir=1 suspendable"
    // Every pause of one build while sand serves, added up.
    static let totalLimit: TimeInterval = 86_400

    enum Network: String, Codable, Sendable, CaseIterable {
        case nat
        case softnet

        var text: String {
            self == .nat ? "NAT" : "softnet"
        }
    }

    struct Key: Codable, Hashable, Sendable {
        var hostOSBuild: String
        var tartVersion: String
        var sandVersion: String
        var platform: GuestOS
        var devices: String = ToolCacheSuspension.devices
        var network: Network
        var daemon: Bool

        var subject: String {
            "\(platform == .linux ? "Linux" : "macOS") builders on \(network.text)"
        }

        func samePlace(_ other: Key) -> Bool {
            platform == other.platform && network == other.network
        }
    }

    struct Proven: Codable, Sendable, Equatable {
        var cycles: Int
        var suspendSeconds: [Double]
        var resumeSeconds: [Double]
        // From the start of the resume's tart run until the builder itself answered at its address.
        var answeredSeconds: [Double]
        var clockSetSeconds: [Double]
        var addressChanged: Bool
        var fallbackRenewal: Bool
        var shareRemounted: Bool
    }

    struct Entry: Codable, Sendable, Equatable {
        var key: Key
        var proven: Proven?
        var unavailable: String?
        var at: Date
    }

    enum Verdict: Sendable, Equatable {
        case proven
        case unavailable(String)
        case unknown
    }

    // Why a builder of this key may not be suspended, or nil when it may.
    static func blocker(_ verdict: Verdict, key: Key) -> String? {
        switch verdict {
        case .proven:
            nil
        case .unavailable(let reason):
            "suspension is unavailable on this Mac for \(key.subject): \(reason)"
        case .unknown:
            "suspension is not proven on this Mac for \(key.subject)"
        }
    }

    static func provenLine(_ key: Key, _ proven: Proven) -> String {
        let changed = proven.addressChanged ? "changed" : "kept"
        return "suspension proven on this Mac for \(key.subject) (\(proven.cycles) cycles, suspend \(seconds(proven.suspendSeconds.max()))s, resume \(seconds(proven.resumeSeconds.max()))s, address \(changed) \(seconds(proven.answeredSeconds.max()))s after the resume, clock set forward \(seconds(proven.clockSetSeconds.max()))s)"
    }

    static func unavailableLine(_ key: Key, _ reason: String) -> String {
        "suspension is unavailable on this Mac for \(key.subject): \(reason); builds run to their end and a job that needs their place waits"
    }

    static func seconds(_ value: Double?) -> String {
        String(format: "%.1f", value ?? 0)
    }

    // MARK: The record

    // ~/.local/state/sand/tool-cache/suspend.json: one entry per guest system and network mode, for the key it was
    // probed with.
    struct Store: Sendable {
        let path: URL

        static func standard(root: URL) -> Store {
            Store(path: root.appendingPathComponent("suspend.json"))
        }

        func entries() -> [Entry] {
            guard let data = try? Data(contentsOf: path) else {
                return []
            }
            return (try? OnDemandStateStore.decoder().decode([Entry].self, from: data)) ?? []
        }

        func verdict(for key: Key) -> Verdict {
            guard let entry = entries().first(where: { $0.key == key }) else {
                return .unknown
            }
            if let reason = entry.unavailable {
                return .unavailable(reason)
            }
            return entry.proven == nil ? .unknown : .proven
        }

        // An entry replaces the one of the same guest system and network mode, whatever key that was probed with.
        func record(_ entry: Entry) {
            write(entries().filter { !$0.key.samePlace(entry.key) } + [entry])
        }

        func markUnavailable(_ key: Key, reason: String, now: Date) {
            record(Entry(key: key, proven: nil, unavailable: reason, at: now))
        }

        // Every proven entry of a guest system, as a guard that holds for the whole Mac.
        func markUnavailable(platform: GuestOS, reason: String, now: Date) {
            write(entries().map { entry in
                guard entry.key.platform == platform, entry.unavailable == nil else {
                    return entry
                }
                return Entry(key: entry.key, proven: nil, unavailable: reason, at: now)
            })
        }

        private func write(_ entries: [Entry]) {
            guard let data = try? OnDemandStateStore.encoder().encode(entries.sorted { "\($0.key.platform)\($0.key.network)" < "\($1.key.platform)\($1.key.network)" }) else {
                return
            }
            try? StateFile.replace(path.path, with: data, in: path.deletingLastPathComponent(), calls: .system, fileMode: 0o644)
        }
    }

    // What a key reads from this Mac.
    actor Host {
        private let processRunner: ProcessRunning
        private let hostOSBuild: String
        private let sandVersion: String
        private let daemon: Bool
        private var tartVersion: String?

        init(
            processRunner: ProcessRunning, hostOSBuild: String = ToolCacheDisk.systemOSBuild, sandVersion: String = ImageFactsStore.runningSandVersion,
            daemon: Bool = getppid() == 1, tartVersion: String? = nil
        ) {
            self.processRunner = processRunner
            self.hostOSBuild = hostOSBuild
            self.sandVersion = sandVersion
            self.daemon = daemon
            self.tartVersion = tartVersion
        }

        func key(platform: GuestOS, softnet: Bool) async -> Key {
            if tartVersion == nil {
                tartVersion = await SSHVerifyCheck.tartVersion(processRunner) ?? "unknown"
            }
            return Key(
                hostOSBuild: hostOSBuild, tartVersion: tartVersion ?? "unknown", sandVersion: sandVersion, platform: platform, network: softnet ? .softnet : .nat,
                daemon: daemon
            )
        }
    }

    // The limits of the order, and the clocks they are counted on.
    struct Timing: Sendable {
        var addressWindow: Duration = .seconds(60)
        var fallbackWindow: Duration = .seconds(30)
        var renewWindow: Duration = .seconds(30)
        var shareWindow: Duration = .seconds(30)
        var lookupPause: Duration = .seconds(2)
        var sharePause: Duration = .seconds(1)
        var confirmPause: Duration = .seconds(1)
        var stopConfirm: Duration = .seconds(10)
        var suspendWait: Duration = .seconds(120)
        // Each SSH command of the order, and the fallback renewal through the guest agent.
        var command: TimeInterval = 10
        var clockTolerance: Double = 2
        var clock: @Sendable () -> ContinuousClock.Instant = { .now }
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        // The Mac's clock in seconds since 1970.
        var macClock: @Sendable () -> Double = { Date().timeIntervalSince1970 }
    }

    // What a sand run gives its builds to suspend them.
    struct Setup: Sendable {
        var store: Store
        var host: Host
        var timing = Timing()
        var tartHome: URL = GuestOSDetector().tartHome
        var refusals = Refusals()
    }

    // What Tart said when it refused to run a builder suspendable, by the image it boots from and the key, so later
    // builders of that image boot without asking while this sand runs.
    final class Refusals: Sendable {
        private struct Booted: Hashable {
            let source: String
            let key: Key
        }

        private let said = Mutex<[Booted: String]>([:])

        func reason(source: String, key: Key) -> String? {
            said.withLock { $0[Booted(source: source, key: key)] }
        }

        func record(_ reason: String, source: String, key: Key) {
            said.withLock { $0[Booted(source: source, key: key)] = reason }
        }
    }

    // MARK: Guest commands

    enum Scripts {
        // A group id of 0 or 1 would reach the SSH session's own group or every process of the guest.
        static func stoppable(_ pgid: Int32?) -> Bool {
            (pgid ?? 0) > 1
        }

        static func stop(_ pgid: Int32) -> String {
            "sudo -n kill -STOP -- -\(pgid)"
        }

        static func stopped(_ pgid: Int32) -> String {
            "ps -A -o pgid=,stat= | awk -v g=\(pgid) '$1 == g { n++; if ($2 !~ /^T/) r++ } END { if (n > 0 && r == 0) print \"stopped \" n; else print \"running \" r + 0 \" of \" n + 0 }'"
        }

        static func resume(_ pgid: Int32) -> String {
            "sudo -n kill -CONT -- -\(pgid)"
        }

        // How many established TCP connections the group's processes hold, as one number on the last line. The state
        // is filtered from the output, since lsof's -s TCP:<state> form is missing from some builds; and lsof exits 1
        // also when it finds nothing, which only its silence tells apart from a failure. The group was just confirmed
        // stopped, so a group with no process listed means the listing failed.
        static func connections(_ pgid: Int32, platform: GuestOS) -> String {
            if platform == .linux {
                return #"l=$(ps -A -o pid=,pgid=) || { echo 'ps failed' >&2; exit 1; }; p=$(printf '%s\n' "$l" | awk -v g=\#(pgid) '$2 == g { printf "%s ", $1 }'); [ -n "$p" ] || { echo 'ps listed no process in group \#(pgid)' >&2; exit 1; }; o=$(sudo -n ss -tnp state established 2>&1) || { printf '%s\n' "$o" >&2; exit 1; }; printf '%s\n' "$o" | awk -v p="$p" 'BEGIN { n = split(p, a, " "); for (i = 1; i <= n; i++) w["pid=" a[i] ","] = 1 } { for (k in w) if (index($0, k)) { c++; break } } END { print c + 0 }'"#
            }
            return #"o=$(sudo -n lsof -nP -a -g \#(pgid) -iTCP 2>&1); s=$?; [ $s -eq 0 ] || { [ $s -eq 1 ] && [ -z "$o" ]; } || { printf '%s\n' "${o:-lsof exited with $s}" >&2; exit 1; }; printf '%s\n' "$o" | awk '/\(ESTABLISHED\)/ { c++ } END { print c + 0 }'"#
        }

        // The builder's own copy of the share's check value, and its clock, which a resume sets forward.
        static let check = #"cat "$HOME/.sand-tcb/in/share-check" && date -u +%s"#

        static let renew = #"""
            d="$HOME/.sand-tcb"; rm -f "$d/renew.rc"
            i=$(ip -o -4 route show default | awk '{ print $5; exit }'); [ -n "$i" ] || i=$(ls /sys/class/net | grep -vx lo | head -n 1)
            nohup /bin/sh -c 'sudo -n networkctl renew "$1"; echo $? > "$2/renew.rc"' sand-renew "$i" "$d" < /dev/null > /dev/null 2>&1 &
            """#

        static let renewed = #"cat "$HOME/.sand-tcb/renew.rc""#

        // These texts ran in real guests with these exact bytes; a test pins their SHA-256.
        static let macOSClock = #"""
            zmodload zsh/datetime
            s=$EPOCHREALTIME
            sudo -n /bin/zsh -c '
              zmodload zsh/datetime
              if [[ $1 == add ]]; then t=$(( EPOCHREALTIME + $2 )); else t=$(( $2 + EPOCHREALTIME - $3 )); fi
              n=$(( ${t%.*} + 1 ))
              sleep $(printf "%.3f" $(( n - t )))
              date -u -f %s $n > /dev/null
            ' sand-clock "$1" "$2" "$s" || exit 9
            print $EPOCHREALTIME

            """#

        static let linuxClock = #"""
            s=$(date -u +%s.%N)
            sudo -n /bin/sh -c '
              n=$(date -u +%s.%N)
              if [ "$1" = add ]; then e="n + v"; else e="v + n - s"; fi
              date -u -s "@$(awk -v v="$2" -v s="$3" -v n="$n" "BEGIN { printf \"%.3f\", $e }")" > /dev/null
            ' sand-clock "$1" "$2" "$s" || exit 9
            date -u +%s.%N
            cat /sys/class/rtc/rtc0/since_epoch 2> /dev/null || true

            """#

        static let clockRefused: Int32 = 9

        static func clock(_ platform: GuestOS) -> String {
            platform == .linux ? linuxClock : macOSClock
        }

        // A login profile may print lines first, so the read-back is found from the end: the macOS command's last line,
        // and the Linux command's last line with a fraction, which the clock device's whole seconds may follow.
        static func readBack(_ answer: String, platform: GuestOS) -> (clock: Double?, device: Double?) {
            let lines = answer.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard platform == .linux else {
                return (lines.last.flatMap(Double.init), nil)
            }
            guard let at = lines.lastIndex(where: { $0.contains(".") && Double($0) != nil }) else {
                return (nil, nil)
            }
            return (Double(lines[at]), lines[(at + 1)...].first.flatMap(Double.init))
        }

        // The check value and, on the line after it, the guest's clock; a login profile may print lines before them.
        static func checked(_ answer: String, value: String) -> (found: Bool, clock: Double?) {
            let lines = answer.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let at = lines.lastIndex(of: value) else {
                return (false, nil)
            }
            return (true, lines[(at + 1)...].first.flatMap(Double.init))
        }

        static func clockCommand(_ platform: GuestOS, form: String, value: String) -> String {
            "\(platform == .linux ? "/bin/sh" : "/bin/zsh") -s \(form) \(value)"
        }

        static func shareRead(_ path: String) -> String {
            "cat \(quoted(path + "/" + ToolCacheBuilderGuest.shareName + "/" + ToolCacheBuilderGuest.shareCheck))"
        }

        // The plain mount was refused after an unmount on a real Mac, so the share is mounted again with sudo.
        static func remount(_ path: String, platform: GuestOS) -> String {
            let at = quoted(path)
            if platform == .linux {
                return "sudo -n umount -l \(at); sudo -n mount -t virtiofs -o ro com.apple.virtio-fs.automount \(at)"
            }
            return "sudo -n umount -f \(at); [ -d \(at) ] || sudo -n mkdir -p \(at); sudo -n mount_virtiofs -r com.apple.virtio-fs.automount \(at)"
        }

        static func quoted(_ text: String) -> String {
            "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        }

        // Where the prepare step found the share, as it printed it: an absolute path of plain characters.
        static func guestPath(_ text: String?) -> String? {
            guard let text, text.hasPrefix("/"), !text.contains(".."),
                  text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || " ._/-".unicodeScalars.contains($0) }), text.unicodeScalars.allSatisfy(\.isASCII) else {
                return nil
            }
            return text
        }

        static func interface(_ text: String?) -> String? {
            guard let text, !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else {
                return nil
            }
            return text
        }
    }

    // MARK: The order

    // One builder, or the probe's clone, as the order reaches it.
    struct Builder: Sendable {
        let vm: String
        let platform: GuestOS
        let softnet: Bool
        let ssh: Config.SSH
        var identity: SSHIdentity?
        var address: String
        let shareCheck: String
        let sharePath: String
        let interface: String?

        func client(_ processRunner: ProcessRunning, at address: String? = nil) -> SSHClient {
            var client = SSHClient(processRunner: processRunner, host: address ?? self.address, config: ssh)
            client.identity = identity
            return client
        }
    }

    enum Stop: Sendable, Equatable {
        case stopped
        case notStopped(String)
    }

    enum Connections: Sendable, Equatable {
        case none
        case held(Int)
        // The check failed, did not answer, or printed no count: as good as a connection held.
        case unknown(String)
    }

    struct SuspendFailure: Error, Sendable {
        let reason: String
    }

    struct Resumed: Sendable {
        let tartRun: ProcessHandle
        let builder: Builder
        let previousAddress: String
        let answeredSeconds: Double
        let resumeSeconds: Double
        let fallback: Bool
        let clockSetSeconds: Double
        let shareRemounted: Bool

        var addressChanged: Bool {
            builder.address != previousAddress
        }

        // The part of the resumed line after the time suspended.
        var text: String {
            let address = addressChanged ? "changed from \(previousAddress) to \(builder.address)" : "kept"
            return "address \(address) \(seconds(answeredSeconds))s after the resume\(fallback ? ", after a renewal through the guest agent" : ""), guest clock set forward \(seconds(clockSetSeconds))s, shared folder \(shareRemounted ? "mounted again" : "read correctly")"
        }
    }

    enum ResumeFailure: Error, Sendable, Equatable {
        // tart run ended before SSH answered; sand removed the saved state.
        case restore(String)
        // Apple's limit of running macOS VMs refused the resume's tart run, so the saved state was never tried and stays.
        case limit(String)
        // A stop of sand came during the resume.
        case cancelled
        case noAddress
        case noAddressAfterFallback
        case agentSilent
        case renewal
        case clock
        case share
        case other(String)

        var text: String {
            switch self {
            case .restore(let line): "the builder could not be resumed (\(line))"
            case .limit(let line): "Apple's limit of running macOS VMs refused the resume (\(line))"
            case .cancelled: "sand stopped during the resume"
            case .noAddress: "the builder did not answer at any address within 60s"
            case .noAddressAfterFallback: "the builder did not answer at any address within 60s, nor within 30s of a renewal through the guest agent"
            case .agentSilent: "the builder did not answer at any address within 60s, and the guest agent did not answer for a renewal"
            case .renewal: "the guest's address could not be renewed"
            case .clock: "the guest's clock could not be set"
            case .share: "the shared folder did not read correctly after it was mounted again"
            case .other(let reason): reason
            }
        }

        // A restore that failed is handled like a state Tart dropped, and a refusal at the limit or a stop says nothing of
        // the order: the key stays as it was.
        var marksUnavailable: Bool {
            switch self {
            case .restore, .limit, .cancelled: false
            default: true
            }
        }
    }

    struct Order: Sendable {
        let tart: Tart
        let setup: Setup
        let logger: Logger

        private var timing: Timing {
            setup.timing
        }

        private var processRunner: ProcessRunning {
            tart.processRunner
        }

        // MARK: Before a suspend

        // Stops the step's process group and confirms every process of it stopped; one that cannot be confirmed gets
        // SIGCONT and the builder is not suspended.
        func stop(_ builder: Builder, pgid: Int32) async -> Stop {
            guard Scripts.stoppable(pgid) else {
                return .notStopped(Self.noGroup)
            }
            let client = builder.client(processRunner)
            if let failure = await send(Scripts.stop(pgid), client) {
                _ = await send(Scripts.resume(pgid), client)
                return .notStopped("its step's process group could not be stopped (\(failure))")
            }
            let started = timing.clock()
            while true {
                if let answer = try? await output(Scripts.stopped(pgid), client), ToolCacheBuildCycle.lastLine(answer).hasPrefix("stopped") {
                    return .stopped
                }
                guard timing.clock() - started < timing.stopConfirm, !Task.isCancelled else {
                    break
                }
                try? await timing.sleep(timing.confirmPause)
            }
            _ = await send(Scripts.resume(pgid), client)
            return .notStopped("its step's processes could not be confirmed stopped within \(DoctorJobs.describe(timing.stopConfirm))")
        }

        static let noGroup = "its step has no process group sand can stop"

        // Read while the group is stopped, so that none of its processes can open a connection meanwhile.
        func connections(_ builder: Builder, pgid: Int32) async -> Connections {
            guard Scripts.stoppable(pgid) else {
                return .unknown(Self.noGroup)
            }
            let answer: String
            do {
                answer = ToolCacheBuildCycle.lastLine(try await output(Scripts.connections(pgid, platform: builder.platform), builder.client(processRunner)))
            } catch {
                return .unknown(Self.lastLine(error))
            }
            guard let count = Int(answer), count >= 0 else {
                return .unknown("it printed \(answer.isEmpty ? "nothing" : StepText.quoted(answer))")
            }
            return count == 0 ? .none : .held(count)
        }

        // A group stopped for a suspend that does not go ahead goes on. nil when the command ran, else why it did not.
        func proceed(_ builder: Builder, pgid: Int32) async -> String? {
            await send(Scripts.resume(pgid), builder.client(processRunner))
        }

        // tart suspend, then tart run's end and tart list showing the VM suspended. Returns the seconds it took.
        func suspend(_ builder: Builder, tartRun: ProcessHandle) async throws -> Double {
            let started = timing.clock()
            do {
                try await tart.suspend(name: builder.vm)
            } catch {
                throw SuspendFailure(reason: "tart suspend failed: \(Self.lastLine(error))")
            }
            while true {
                if await tartRun.hasEnded {
                    do {
                        _ = try await tartRun.waitAsync(terminateOnCancel: false)
                    } catch {
                        throw SuspendFailure(reason: "tart run ended without saving: \(Self.lastLine(error))")
                    }
                    if (try? await tart.status(name: builder.vm)) == .suspended {
                        return ToolCacheBuildCycle.seconds(timing.clock() - started)
                    }
                }
                guard timing.clock() - started < timing.suspendWait else {
                    throw SuspendFailure(reason: "tart list did not show \(builder.vm) suspended within \(DoctorJobs.describe(timing.suspendWait))")
                }
                try await timing.sleep(timing.confirmPause)
            }
        }

        // MARK: After a resume

        // tart run again, then the address, on Linux the renewal, the clock and the share, and only then SIGCONT to the
        // step's group. pin sets the SSH keys up again through the guest agent when no identity survived.
        func resume(
            _ builder: Builder, start: () throws -> ProcessHandle, pin: (@Sendable () async throws -> SSHIdentity?)? = nil, pgid: Int32?
        ) async -> Result<Resumed, ResumeFailure> {
            let outcome = await resumeOrder(builder, start: start, pin: pin, pgid: pgid)
            // Under a stop every command fails at once, which is no verdict on the order.
            if case .failure(let failure) = outcome, failure != .cancelled, Task.isCancelled {
                return .failure(.cancelled)
            }
            return outcome
        }

        private func resumeOrder(
            _ builder: Builder, start: () throws -> ProcessHandle, pin: (@Sendable () async throws -> SSHIdentity?)?, pgid: Int32?
        ) async -> Result<Resumed, ResumeFailure> {
            let resumeStarted = timing.clock()
            let tartRun: ProcessHandle
            do {
                tartRun = try start()
            } catch {
                return .failure(restoreFailed(builder, Self.output(error)))
            }
            var builder = builder
            let previous = builder.address
            if let pin {
                do {
                    builder.identity = try await pin()
                } catch {
                    if await tartRun.hasEnded {
                        return .failure(restoreFailed(builder, await Self.runOutput(tartRun)))
                    }
                    return .failure(.other("its SSH keys could not be set up again through the guest agent (\(Self.lastLine(error)))"))
                }
            }
            let windowStarted = timing.clock()
            var fallback = false
            var found: Found
            switch await look(builder, tartRun: tartRun, until: windowStarted + timing.addressWindow) {
            case .ended(let output):
                return .failure(restoreFailed(builder, output))
            case .cancelled:
                return .failure(.cancelled)
            case .found(let at):
                found = at
            case .none:
                guard builder.platform == .macos else {
                    return .failure(.noAddress)
                }
                guard await renewThroughAgent(builder) else {
                    return .failure(.agentSilent)
                }
                fallback = true
                switch await look(builder, tartRun: tartRun, until: timing.clock() + timing.fallbackWindow) {
                case .ended(let output):
                    return .failure(restoreFailed(builder, output))
                case .cancelled:
                    return .failure(.cancelled)
                case .found(let at):
                    found = at
                case .none:
                    return .failure(.noAddressAfterFallback)
                }
            }
            let answered = ToolCacheBuildCycle.seconds(timing.clock() - resumeStarted)
            builder.address = found.address
            if builder.platform == .linux {
                guard let renewed = await renew(builder, tartRun: tartRun) else {
                    return .failure(.renewal)
                }
                builder.address = renewed.address
                found = renewed
            }
            guard await setClock(builder) else {
                return .failure(.clock)
            }
            guard let remounted = await checkShare(builder) else {
                return .failure(.share)
            }
            if let pgid, Scripts.stoppable(pgid), let failure = await send(Scripts.resume(pgid), builder.client(processRunner)) {
                return .failure(.other("the step's process group could not be continued (\(failure))"))
            }
            return .success(Resumed(
                tartRun: tartRun, builder: builder, previousAddress: previous, answeredSeconds: answered,
                resumeSeconds: ToolCacheBuildCycle.seconds(timing.clock() - resumeStarted), fallback: fallback,
                clockSetSeconds: max(0, found.macAt - found.guestClock), shareRemounted: remounted
            ))
        }

        // Tart keeps reporting a VM suspended while its state file is there, and every later tart run of it fails the
        // same way, so sand removes the file itself; unless Apple's limit refused the run before it tried the state.
        private func restoreFailed(_ builder: Builder, _ output: String) -> ResumeFailure {
            let line = ToolCacheBuildCycle.lastLine(output)
            if output.contains(MacOSLimitRefusals.marker) {
                return .limit(line.isEmpty ? MacOSLimitRefusals.marker : line)
            }
            unlink(Self.stateFile(tartHome: setup.tartHome, vm: builder.vm).path)
            return .restore(line.isEmpty ? "tart run ended" : line)
        }

        static func stateFile(tartHome: URL, vm: String) -> URL {
            tartHome.appendingPathComponent("vms").appendingPathComponent(vm).appendingPathComponent("state.vzvmsave")
        }

        // An address at which this builder answered: its check value read there, and its clock then.
        struct Found: Sendable {
            let address: String
            let guestClock: Double
            let macAt: Double
        }

        private enum Look {
            case found(Found)
            case none
            // tart run ended, with what it printed.
            case ended(String)
            case cancelled
        }

        // The first address a lookup gives is not trusted: SSH must answer there and the builder's own check value must
        // be read there, or the address is looked up again after a pause, until the deadline.
        private func look(_ builder: Builder, tartRun: ProcessHandle, until deadline: ContinuousClock.Instant, renewed: Bool = false) async -> Look {
            while true {
                if Task.isCancelled {
                    return .cancelled
                }
                if await tartRun.hasEnded {
                    return .ended(await Self.runOutput(tartRun))
                }
                if let address = await lookup(builder) {
                    switch await reach(builder, at: address, renewed: renewed) {
                    case .found(let found):
                        return .found(found)
                    case .refused:
                        return .none
                    case .notThere:
                        break
                    }
                }
                guard timing.clock() < deadline else {
                    return .none
                }
                do {
                    try await timing.sleep(timing.lookupPause)
                } catch {
                    return .cancelled
                }
            }
        }

        // The guest agent asks the guest itself. On NAT Tart's default resolver is the fallback; on softnet it reads the
        // Mac's lease file, which holds no softnet guest, so it is never asked.
        private func lookup(_ builder: Builder) async -> String? {
            if let address = try? await tart.ip(name: builder.vm, wait: 1, viaGuestAgent: true) {
                return address
            }
            guard !builder.softnet else {
                return nil
            }
            return try? await tart.ip(name: builder.vm, wait: 1, viaGuestAgent: false)
        }

        private enum Reach {
            case found(Found)
            case notThere
            // The renewal said it failed.
            case refused
        }

        private func reach(_ builder: Builder, at address: String, renewed: Bool) async -> Reach {
            let client = builder.client(processRunner, at: address)
            guard let answer = try? await output(Scripts.check, client) else {
                return .notThere
            }
            let checked = Scripts.checked(answer, value: builder.shareCheck)
            guard checked.found else {
                logger.debug("tool cache build: \(address) answered, but not as \(builder.vm); sand runs nothing more there")
                return .notThere
            }
            let macAt = timing.macClock()
            if renewed {
                guard let rc = try? await output(Scripts.renewed, client) else {
                    return .notThere
                }
                if ToolCacheBuildCycle.lastLine(rc) != "0" {
                    return .refused
                }
            }
            return .found(Found(address: address, guestClock: checked.clock ?? macAt, macAt: macAt))
        }

        // The macOS fallback, once: Tart's guest agent needs no network in the guest. Its exit status is logged, not
        // relied on, since tart exec can exit 0 without the guest's own status.
        private func renewThroughAgent(_ builder: Builder) async -> Bool {
            let interface = builder.interface ?? "en0"
            let tart = tart
            do {
                let result = try await runWithTimeout(timing.command) {
                    try await tart.exec(name: builder.vm, command: ["/usr/bin/sudo", "-n", "/usr/sbin/ipconfig", "set", interface, "DHCP"])
                }
                logger.info("tool cache build: the renewal of \(builder.vm)'s address through the guest agent exited with \(result.exitCode)")
                return true
            } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) {
                let said = stderr.lowercased()
                if said.contains("agent") || said.contains("unknown subcommand") || said.contains("unexpected argument") {
                    logger.info("tool cache build: no renewal through the guest agent for \(builder.vm): \(ToolCacheBuildCycle.lastLine(stderr))")
                    return false
                }
                logger.info("tool cache build: the renewal of \(builder.vm)'s address through the guest agent exited with \(exitCode)")
                return true
            } catch {
                if !Task.isCancelled {
                    logger.info("tool cache build: the guest agent of \(builder.vm) did not answer for a renewal (\(error.localizedDescription))")
                }
                return false
            }
        }

        // Linux: networkctl renew, started detached because an answer with another address would end the session, then
        // the address looked up again until renew.rc reads 0. Tried twice; the second renewal goes only to an address at
        // which the builder itself was found again, since the first may have moved it.
        private func renew(_ builder: Builder, tartRun: ProcessHandle) async -> Found? {
            var builder = builder
            for attempt in 1...2 {
                if attempt > 1 {
                    guard case .found(let again) = await look(builder, tartRun: tartRun, until: timing.clock() + timing.renewWindow) else {
                        return nil
                    }
                    builder.address = again.address
                }
                _ = await send(Scripts.renew, builder.client(processRunner))
                switch await look(builder, tartRun: tartRun, until: timing.clock() + timing.renewWindow, renewed: true) {
                case .found(let found):
                    return found
                case .cancelled:
                    return nil
                case .none, .ended:
                    continue
                }
            }
            return nil
        }

        // at <mac> first; a read-back more than 2 s off is followed by add <the difference>, never by a fresh at. Exit 9
        // is tried once more in the same form.
        private func setClock(_ builder: Builder) async -> Bool {
            let client = builder.client(processRunner)
            var form = "at"
            var value = ""
            var refusals = 0
            var misses = 0
            while true {
                if form == "at" {
                    value = String(format: "%.3f", timing.macClock())
                }
                let answer: String
                do {
                    answer = try await input(Scripts.clockCommand(builder.platform, form: form, value: value), text: Scripts.clock(builder.platform), client)
                } catch {
                    if Task.isCancelled {
                        return false
                    }
                    refusals += 1
                    let refused = if case ProcessRunnerError.failed(Scripts.clockRefused, _, _, _) = error { "the set was refused" } else { Self.lastLine(error) }
                    logger.info("tool cache build: the clock of \(builder.vm) was not set (\(refused))")
                    guard refusals < 2 else {
                        return false
                    }
                    continue
                }
                let arrived = timing.macClock()
                let (readBack, device) = Scripts.readBack(answer, platform: builder.platform)
                if let device {
                    logger.info("tool cache build: \(builder.vm)'s clock device reads \(String(format: "%.0f", arrived - device))s behind the Mac")
                }
                // A read-back that cannot be read is a miss too, and a miss is never followed by a fresh at, whose value
                // would age the same way: add 0 sets nothing and reads the clock back.
                guard let readBack else {
                    misses += 1
                    logger.info("tool cache build: \(builder.vm)'s clock read back nothing sand can read after \(form) \(value)")
                    guard misses < 2 else {
                        return false
                    }
                    form = "add"
                    value = "0.000"
                    continue
                }
                let difference = arrived - readBack
                if abs(difference) <= timing.clockTolerance {
                    return true
                }
                misses += 1
                logger.info("tool cache build: \(builder.vm)'s clock read back \(String(format: "%.3f", difference))s off after \(form) \(value)")
                guard misses < 2 else {
                    return false
                }
                form = "add"
                value = String(format: "%.3f", difference)
            }
        }

        // One read; on a miss the share is mounted again at once, then read once a second. nil when it never reads right.
        private func checkShare(_ builder: Builder) async -> Bool? {
            let client = builder.client(processRunner)
            let read = Scripts.shareRead(builder.sharePath)
            if (try? await output(read, client)).map({ ToolCacheBuildCycle.lastLine($0) }) == builder.shareCheck {
                return false
            }
            _ = await send(Scripts.remount(builder.sharePath, platform: builder.platform), client)
            let started = timing.clock()
            while true {
                if (try? await output(read, client)).map({ ToolCacheBuildCycle.lastLine($0) }) == builder.shareCheck {
                    return true
                }
                guard timing.clock() - started < timing.shareWindow, !Task.isCancelled else {
                    return nil
                }
                try? await timing.sleep(timing.sharePause)
            }
        }

        // MARK: SSH

        private func output(_ command: String, _ client: SSHClient) async throws -> String {
            try await runWithTimeout(timing.command) {
                try await client.exec(command: command)?.stdout ?? ""
            }
        }

        // nil when the command ran, else why it did not.
        private func send(_ command: String, _ client: SSHClient) async -> String? {
            do {
                _ = try await output(command, client)
                return nil
            } catch {
                return Self.lastLine(error)
            }
        }

        private func input(_ command: String, text: String, _ client: SSHClient) async throws -> String {
            try await runWithTimeout(timing.command) {
                let handle = try client.start(command: command, lines: nil, standardInput: .data(Data(text.utf8)))
                return try await handle.waitAsync(terminateOnCancel: true).stdout
            }
        }

        static func lastLine(_ error: Error) -> String {
            if case ProcessRunnerError.failed(let exitCode, _, let stderr, _) = error {
                let line = ToolCacheBuildCycle.lastLine(stderr)
                return line.isEmpty ? "exit \(exitCode)" : line
            }
            return error.localizedDescription
        }

        // All that tart run printed on its standard error, or why it could not be read.
        static func runOutput(_ tartRun: ProcessHandle) async -> String {
            do {
                return try await tartRun.waitAsync(terminateOnCancel: false).stderr
            } catch {
                return output(error)
            }
        }

        static func output(_ error: Error) -> String {
            if case ProcessRunnerError.failed(let exitCode, _, let stderr, _) = error {
                return stderr.isEmpty ? "exit \(exitCode)" : stderr
            }
            return error.localizedDescription
        }
    }
}

// Between the placer, which asks a build to give its place to a job and later gives it back, and the build, which
// suspends at its next poll and resumes once given the place again.
final class ToolCacheSuspendControl: Sendable {
    enum Answer: Sendable, Equatable {
        case suspended(running: Double)
        case refused(String)
        // Refused for a reason that comes and goes, so the request is asked again at the next polls.
        case notNow(String)
        // The build stopped part way instead.
        case stopped(String)

        var isNotNow: Bool {
            if case .notNow = self {
                return true
            }
            return false
        }
    }

    private struct State {
        var blocker: String? = "the builder has not booted yet"
        var stopping = false
        var request: CheckedContinuation<Answer, Never>?
        var granted = false
        var suspended = false
        var ended = false
        var running: (@Sendable () -> Double)?
        var notNowSince: ContinuousClock.Instant?
        var sealing = false
    }

    private let state = Mutex(State())

    // Why the build cannot be suspended now, or nil when a request may be served.
    var blocker: String? {
        state.withLock { $0.ended ? "the build has ended" : $0.blocker }
    }

    // How long the builder has run, without the time it was suspended, once the build counts it.
    var runningSeconds: Double? {
        state.withLock { $0.running }?()
    }

    func countRunning(_ seconds: @escaping @Sendable () -> Double) {
        state.withLock { $0.running = seconds }
    }

    func setBlocker(_ reason: String?) {
        state.withLock { $0.blocker = reason }
    }

    // The build moved on to its sealing builder, which a request stops part way rather than suspends.
    func seals() {
        state.withLock { current in
            current.blocker = nil
            current.sealing = true
        }
    }

    var isSealing: Bool {
        state.withLock { $0.sealing }
    }

    var isSuspended: Bool {
        state.withLock { $0.suspended }
    }

    // A request whose task is cancelled is withdrawn; a suspend the build has begun for it still goes on.
    func requestSuspend() async -> Answer {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let refusal: Answer? = state.withLock { current in
                    if current.ended {
                        return .refused("the build has ended")
                    }
                    if current.request != nil || current.suspended {
                        return .refused(Self.underWay)
                    }
                    if Task.isCancelled {
                        return .refused(Self.withdrawn)
                    }
                    current.request = continuation
                    return nil
                }
                if let refusal {
                    continuation.resume(returning: refusal)
                }
            }
        } onCancel: {
            let waiting = state.withLock { current -> CheckedContinuation<Answer, Never>? in
                defer { current.request = nil }
                return current.request
            }
            waiting?.resume(returning: .refused(Self.withdrawn))
        }
    }

    static let withdrawn = "the request was withdrawn"
    static let underWay = "a suspend is already under way"

    var hasRequest: Bool {
        state.withLock { $0.request != nil }
    }

    func answer(_ answer: Answer) {
        let waiting = state.withLock { current -> CheckedContinuation<Answer, Never>? in
            if case .suspended = answer {
                current.suspended = true
                current.granted = false
                current.notNowSince = nil
            }
            defer { current.request = nil }
            return current.request
        }
        waiting?.resume(returning: answer)
    }

    // How long requests have been refused for a reason that comes and goes, counted from the first such refusal at or
    // before now, until a suspend or until no request waits any more.
    func refusedForNow(at now: ContinuousClock.Instant) -> Duration {
        state.withLock { current in
            let since = current.notNowSince ?? now
            current.notNowSince = since
            return now - since
        }
    }

    // What asked to suspend the build no longer waits for it, so a later request has its own quiet moment to wait for.
    func noRequestWaits() {
        state.withLock { $0.notNowSince = nil }
    }

    // The build is no longer suspended for anyone from the grant on, though it takes the grant only at its next look:
    // a pass meanwhile must not take it for a suspend it did not ask for and free the place it was just given.
    func grantResume() {
        state.withLock { current in
            current.granted = current.suspended
            current.suspended = false
        }
    }

    // The build takes the grant when it resumes.
    func takeGrant() -> Bool {
        state.withLock { current in
            defer { current.granted = false }
            return current.granted
        }
    }

    var hasEnded: Bool {
        state.withLock { $0.ended }
    }

    // A request waiting while the build cannot serve it is refused at once, rather than at the build's end.
    func refuseWaiting() {
        let waiting = state.withLock { current -> (request: CheckedContinuation<Answer, Never>, reason: String)? in
            guard let reason = current.blocker, let request = current.request else {
                return nil
            }
            current.request = nil
            return (request, reason)
        }
        if let waiting {
            waiting.request.resume(returning: .refused(waiting.reason))
        }
    }

    // A suspended build stops part way at its next look instead of resuming, even when a grant comes meanwhile. True
    // only for the first call, and only while the build is suspended and has not taken a grant.
    func stopSuspended() -> Bool {
        state.withLock { current in
            guard current.suspended, !current.granted, !current.ended, !current.stopping else {
                return false
            }
            current.stopping = true
            return true
        }
    }

    var stopRequested: Bool {
        state.withLock { $0.stopping }
    }

    // The build is over: a request still waiting is refused.
    func end() {
        let waiting = state.withLock { current -> CheckedContinuation<Answer, Never>? in
            current.ended = true
            current.suspended = false
            current.granted = false
            current.notNowSince = nil
            defer { current.request = nil }
            return current.request
        }
        waiting?.resume(returning: .refused("the build has ended"))
    }
}

// Boots Apple refused at its limit of running macOS VMs, which a suspended builder must not count against. A refusal
// while as many other macOS VMs ran as the limit allows, a VM sand did not start among them, says nothing of a suspend.
final class MacOSLimitRefusals: Sendable {
    static let shared = MacOSLimitRefusals()
    static let marker = "VirtualMachineLimitExceeded"

    private let count = Mutex(0)

    var seen: Int {
        count.withLock { $0 }
    }

    // othersRunning: the macOS VMs Tart listed running beside the refused one, or nil when it could not tell.
    func note(_ text: String, othersRunning: Int? = nil) {
        guard text.contains(Self.marker), othersRunning.map({ $0 < MacOSSlots.capacity }) ?? true else {
            return
        }
        count.withLock { $0 += 1 }
    }

    private let besideSuspended = Mutex<(@Sendable () async -> Void)?>(nil)

    // What a job's VM refused at the limit beside a suspended builder of sand's own sets off: the placer stops the build.
    func onRefusedBesideSuspendedBuilder(_ action: @escaping @Sendable () async -> Void) {
        besideSuspended.withLock { $0 = action }
    }

    func refusedBesideSuspendedBuilder() async {
        await besideSuspended.withLock { $0 }?()
    }
}

extension ToolCacheSuspension {
    // Proves the whole order twice in a row on a throwaway clone of a builder's base, with the devices a builder has:
    // one extra disk, one read-only share on the default tag, and a loop in a process group of its own whose counter
    // must go on with no line lost. Twice, because on a real Mac the share misread only on a guest's second resume.
    struct Probe: Sendable {
        let environment: ToolCacheBuildEnvironment
        let setup: Setup
        let root: URL

        struct Failure: Error {
            let reason: String
        }

        static func vmName(_ key: Key, source: String) -> String {
            probePrefix + ToolCacheBuildSpec.sha256Hex(Data("\(source) \(key.platform.rawValue) \(key.network.rawValue)".utf8)).prefix(12)
        }

        static let loop = "i=0\nwhile :; do i=$((i + 1)); echo \"$i\" >> \"$HOME/.sand-tcb/probe.count\"; sleep 1; done\n"
        static let loopID = "probe-loop"

        static let counted = #"""
            f="$HOME/.sand-tcb/probe.count"; [ -f "$f" ] || { echo "ok 0"; exit 0; }
            awk 'NR != $1 { b = 1 } END { if (b) print "gap " NR; else print "ok " NR }' "$f"
            """#

        // The check file copied onto the guest's own disk, as a builder's prepare step copies its share, and where the
        // share and the default route's interface were found.
        static let prepare = #"""
            S="/Volumes/My Shared Files"
            if [ ! -f "$S/sand-tool-cache-build/share-check" ]; then
              S="$HOME/.sand-tcb/share"; mkdir -p "$S"
              if [ "$(uname -s)" = Linux ]; then
                sudo -n mount -t virtiofs -o ro com.apple.virtio-fs.automount "$S"
              else
                mount_virtiofs -r com.apple.virtio-fs.automount "$S" 2> /dev/null || sudo -n mount_virtiofs -r com.apple.virtio-fs.automount "$S"
              fi
            fi
            mkdir -p "$HOME/.sand-tcb/in" && rm -f "$HOME/.sand-tcb/probe.count" && cp "$S/sand-tool-cache-build/share-check" "$HOME/.sand-tcb/in/share-check" || exit 7
            echo "share $S"
            if [ "$(uname -s)" = Linux ]; then
              echo "interface $(ip -o -4 route show default | awk '{ print $5; exit }')"
            else
              echo "interface $(route -n get default 2> /dev/null | awk '/interface:/ { print $2; exit }')"
            fi
            """#

        enum Outcome: Sendable, Equatable {
            case recorded(Entry)
            // Another sand probes this key now.
            case elsewhere
            case stopped
        }

        // Never throws: the entry is recorded and logged. nil when another sand probes this key now, or on a stop.
        @discardableResult
        func run(base: Config.RunnerConfig, key: Key) async -> Entry? {
            if case .recorded(let entry) = await probe(base: base, key: key) {
                return entry
            }
            return nil
        }

        // A stop records nothing: under it every command fails at once, which is no verdict on this Mac.
        func probe(base: Config.RunnerConfig, key: Key) async -> Outcome {
            let logger = environment.logger
            let vm = Self.vmName(key, source: base.vm.source.resolvedSource)
            guard let held = ImageFactsBootLock.acquire(root: root, vm: vm) else {
                return .elsewhere
            }
            defer { held.release() }
            let folder = root.appendingPathComponent("probe", isDirectory: true).appendingPathComponent(vm, isDirectory: true)
            let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: environment.tart, logger: logger, sshFiles: environment.sshFiles), logger: logger)
            var entry: Entry?
            do {
                let proven = try await prove(base: base, key: key, vm: vm, folder: folder, coordinator: coordinator)
                entry = Entry(key: key, proven: proven, unavailable: nil, at: environment.now())
                logger.info("\(provenLine(key, proven))")
            } catch is CancellationError {
            } catch where !Task.isCancelled {
                let reason = (error as? Failure)?.reason ?? error.localizedDescription
                entry = Entry(key: key, proven: nil, unavailable: reason, at: environment.now())
                logger.warning("\(unavailableLine(key, reason))")
            } catch {}
            await coordinator.cleanup(reason: "suspension probe ended")
            try? FileManager.default.removeItem(at: folder)
            guard let entry, !Task.isCancelled else {
                return .stopped
            }
            setup.store.record(entry)
            return .recorded(entry)
        }

        private func prove(base: Config.RunnerConfig, key: Key, vm: String, folder: URL, coordinator: VMShutdownCoordinator) async throws -> Proven {
            let share = folder.appendingPathComponent("share", isDirectory: true)
            let check = ToolCacheBuildCycle.randomHex()
            let disk = folder.appendingPathComponent("disk.img")
            do {
                try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
                try Data((check + "\n").utf8).write(to: share.appendingPathComponent(ToolCacheBuilderGuest.shareCheck))
                guard FileManager.default.createFile(atPath: disk.path, contents: nil), truncate(disk.path, 512 << 20) == 0 else {
                    throw Failure(reason: "cannot make the probe's disk \(disk.path)")
                }
            } catch let failure as Failure {
                throw failure
            } catch {
                throw Failure(reason: "cannot make the probe's files in \(folder.path): \(fileErrorReason(error))")
            }
            let lifecycle = environment.lifecycle(name: vm, base: base, coordinator: coordinator)
            var attachments: BootAttachments
            do {
                try await lifecycle.prepareSource(refresh: false)
                attachments = try await lifecycle.cloneFresh(name: vm, deleteLeftover: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure(reason: "cannot clone \(base.vm.source.resolvedSource) for the probe: \(error.localizedDescription)")
            }
            attachments.mounts = [Tart.DirectoryMount(hostPath: share.path, name: ToolCacheBuilderGuest.shareName, readOnly: true)]
            attachments.toolCaches = []
            attachments.builderDisk = disk.path
            attachments.suspendable = true
            guard case let .ready(tartRun, ip, ssh) = try await lifecycle.boot(name: vm, attachments: attachments) else {
                throw Failure(reason: "the probe's clone did not come up with --suspendable")
            }
            let found = try await command(Self.prepare, ssh, limit: 120, failing: "the probe could not copy its check file onto the guest's own disk")
            func value(_ name: String) -> String? {
                found.split(whereSeparator: \.isNewline).first { $0.hasPrefix("\(name) ") }.map { String($0.dropFirst(name.count + 1)) }
            }
            let pid: Int32
            do {
                let printed = ToolCacheBuildCycle.lastLine(try await output(ToolCacheBuilderGuest.startScript(id: Self.loopID, text: Self.loop), ssh, limit: setup.timing.command))
                guard let parsed = Int32(printed), Scripts.stoppable(parsed) else {
                    throw Failure(reason: "the probe's loop did not print a process group sand can stop (\(printed))")
                }
                pid = parsed
            } catch let failure as Failure {
                throw failure
            } catch let ProcessRunnerError.failed(exitCode, _, _, _) where exitCode == ToolCacheBuilderGuest.noGroupExit {
                throw Failure(reason: "the probe's loop did not get a process group of its own")
            } catch {
                throw Failure(reason: "the probe's loop did not start: \(Order.lastLine(error))")
            }
            guard let sharePath = Scripts.guestPath(value("share")) ?? ToolCacheBuildCycle.defaultSharePath(key.platform) else {
                throw Failure(reason: ToolCacheBuildCycle.noSharePath)
            }
            var builder = Builder(
                vm: vm, platform: key.platform, softnet: key.network == .softnet, ssh: base.vm.ssh, identity: ssh.identity, address: ip, shareCheck: check,
                sharePath: sharePath, interface: Scripts.interface(value("interface"))
            )
            let order = Order(tart: environment.tart, setup: setup, logger: environment.logger)
            var run = tartRun
            var proven = Proven(cycles: 0, suspendSeconds: [], resumeSeconds: [], answeredSeconds: [], clockSetSeconds: [], addressChanged: false, fallbackRenewal: false, shareRemounted: false)
            for cycle in 1...2 {
                let before = try await counted(builder)
                if case .notStopped(let reason) = await order.stop(builder, pgid: pid) {
                    throw Failure(reason: "cycle \(cycle): \(reason)")
                }
                do {
                    proven.suspendSeconds.append(try await order.suspend(builder, tartRun: run))
                } catch let failure as SuspendFailure {
                    throw Failure(reason: "cycle \(cycle): \(failure.reason)")
                }
                switch await order.resume(builder, start: { try lifecycle.startRun(name: vm, attachments: attachments) }, pgid: pid) {
                case .failure(let failure):
                    throw Failure(reason: "cycle \(cycle): after the resume, \(failure.text)")
                case .success(let resumed):
                    builder = resumed.builder
                    run = resumed.tartRun
                    proven.resumeSeconds.append(resumed.resumeSeconds)
                    proven.answeredSeconds.append(resumed.answeredSeconds)
                    proven.clockSetSeconds.append(resumed.clockSetSeconds)
                    proven.addressChanged = proven.addressChanged || resumed.addressChanged
                    proven.fallbackRenewal = proven.fallbackRenewal || resumed.fallback
                    proven.shareRemounted = proven.shareRemounted || resumed.shareRemounted
                }
                try await setup.timing.sleep(setup.timing.lookupPause)
                guard try await counted(builder) > before else {
                    throw Failure(reason: "cycle \(cycle): the probe's loop did not go on after the resume")
                }
                proven.cycles = cycle
            }
            guard ToolCacheBuildCycle.lastLine(try await command("echo ok", builder.client(environment.processRunner), limit: setup.timing.command, failing: "the probe's clone did not answer at the end")) == "ok" else {
                throw Failure(reason: "the probe's clone did not answer at the end")
            }
            return proven
        }

        // The loop's counter: every line one more than the last, or the probe fails.
        private func counted(_ builder: Builder) async throws -> Int {
            let answer = ToolCacheBuildCycle.lastLine(try await command(Self.counted, builder.client(environment.processRunner), limit: setup.timing.command, failing: "the probe could not read its loop's counter"))
            guard answer.hasPrefix("ok "), let count = Int(answer.dropFirst(3)) else {
                throw Failure(reason: "the probe's loop lost a line across a suspend (\(answer))")
            }
            return count
        }

        private func command(_ script: String, _ ssh: SSHClient, limit: TimeInterval, failing: String) async throws -> String {
            do {
                return try await output(script, ssh, limit: limit)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure(reason: "\(failing) (\(Order.lastLine(error)))")
            }
        }

        private func output(_ script: String, _ ssh: SSHClient, limit: TimeInterval) async throws -> String {
            try await runWithTimeout(limit) {
                try await ssh.exec(command: script)?.stdout ?? ""
            }
        }
    }
}

extension ToolCacheSuspension {
    // sand doctor and sand validate: what the record says of each guest system and network mode the config's builders
    // use, proven or unavailable. An entry of another key than a build would ask for is proven again first; the Tart
    // version is compared only when the caller read it.
    static func statusLines(
        config: Config, guest: (Config.VM) -> GuestOS?, store: Store, hostOSBuild: String = ToolCacheDisk.systemOSBuild,
        sandVersion: String = ImageFactsStore.runningSandVersion, tartVersion: String? = nil
    ) -> [String] {
        var places: [(platform: GuestOS, network: Network)] = []
        for platform in [GuestOS.macos, .linux] {
            for vm in config.runners.map(\.vm) + config.resolvedRunnerTypes.compactMap(\.vm) where (guest(vm) ?? .macos) == platform && vm.resolvedToolCaches.contains(where: \.builds) {
                let network: Network = vm.run.softnet ? .softnet : .nat
                if !places.contains(where: { $0 == (platform, network) }) {
                    places.append((platform, network))
                }
            }
        }
        let entries = store.entries()
        return places.compactMap { platform, network in
            guard let entry = entries.first(where: { $0.key.platform == platform && $0.key.network == network }) else {
                return nil
            }
            let same = entry.key.hostOSBuild == hostOSBuild && entry.key.sandVersion == sandVersion && entry.key.devices == devices
                && tartVersion.map { $0 == entry.key.tartVersion } ?? true
            let again = same ? "" : " (recorded under another sand, Tart or macOS, so sand proves it again before a build relies on it)"
            if let reason = entry.unavailable {
                return unavailableLine(entry.key, reason) + again
            }
            return entry.proven.map { provenLine(entry.key, $0) + again }
        }
    }
}
