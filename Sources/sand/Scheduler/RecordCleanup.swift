import Foundation

struct AppIdentity: Sendable, Hashable {
    let apiURL: String
    let app: GitHubApp
}

// How a record found in the state file at start is handled, by sand run's cleanup and by sand destroy alike.
// A running VM is never destroyed before its registration is gone, since without a session sand cannot tell
// whether its runner holds a job.
enum RecordCleanup {
    static let missingCloneRecheck: Duration = .seconds(300)
    static let missingAppRepeat: Duration = .seconds(600)

    // Every github entry and runners entry with a GitHub provisioner, served or not, gives its App.
    static func apps(config: Config) -> Set<AppIdentity> {
        let keys = (try? GitHubDemandClient.clientKeys(config: config)) ?? []
        return Set(keys.compactMap { key in key.app.map { AppIdentity(apiURL: key.apiURL, app: $0) } })
    }

    private static func keyUses(config: Config, clientKeys: [DemandClientKey]) -> [GitHubAppKeys.Use] {
        let sources = Set(clientKeys.compactMap { GitHubDemandClient.credential(for: $0, config: config)?.keySource })
        return GitHubAppKeys.uses(in: config).filter { sources.contains($0.source) }
    }

    // A recorded runner can need the key of an App that nothing here serves, so the keys not loaded yet are loaded
    // too, or only those of the Apps in `only`. One that cannot be loaded is logged, and the runners recorded for its
    // App are kept until it can.
    static func registrationApps(config: Config, loaded: GitHubAppKeys, only: Set<AppIdentity>? = nil, logger: Logger) async -> [RegistrationApp] {
        let clientKeys = ((try? GitHubDemandClient.clientKeys(config: config)) ?? []).filter { key in
            guard let only else {
                return true
            }
            return key.app.map { only.contains(AppIdentity(apiURL: key.apiURL, app: $0)) } ?? false
        }
        let keys = await loaded.adding(keyUses(config: config, clientKeys: clientKeys)) { logger.error($0) }
        return clientKeys.compactMap { key in
            guard let credential = GitHubDemandClient.credential(for: key, config: config) else {
                return nil
            }
            let serverUrl: String?
            switch credential {
            case .server(let server):
                serverUrl = server.serverUrl
            case .runner(let github):
                serverUrl = github.serverUrl
            }
            do {
                let label = "App \(key.app?.description ?? "?") on \(key.apiURL)"
                return RegistrationApp(host: try GitHubHost(serverUrl: serverUrl), auth: try DoctorJobs.appAuth(credential, keys: keys)) { level, message in
                    logger.log(level, "\(label): \(message)")
                }
            } catch {
                logger.error("cannot use App \(key.app?.description ?? "?") on \(key.apiURL): \(error.localizedDescription)")
                return nil
            }
        }
    }

    static func app(of record: OnDemandRecord) -> AppIdentity {
        AppIdentity(apiURL: record.apiURL, app: record.app)
    }

    static func needsRequest(_ record: OnDemandRecord) -> Bool {
        record.runnerName != nil && !record.registrationGone
    }

    // `listed` is nil when Tart's list could not be read, and then the VM is taken to run.
    static func startPhase(_ record: OnDemandRecord, listed: [Tart.ListedVM]?) -> RunnerPhase {
        guard needsRequest(record) else {
            return .destroying
        }
        if record.phase == "vmGone", let listed, !listed.contains(where: { $0.name == record.vm }) {
            return .vmGone
        }
        return .kept
    }

    static func runs(_ record: OnDemandRecord, listed: [Tart.ListedVM]?) -> Bool {
        guard let listed else {
            return true
        }
        return listed.first { $0.name == record.vm }?.running == true
    }

    // Recorded VMs that run and are not Linux hold a slot before any warm entry reserves one.
    static func keptSlots(state: OnDemandState, listed: [Tart.ListedVM]?) -> [String] {
        state.runners.filter { $0.guest != GuestOS.linux.rawValue && runs($0, listed: listed) }.map(\.vm)
    }

    // Every recorded VM that runs, Linux too, at the size in its own config.json, which is the size it runs with.
    static func keptMemory(state: OnDemandState, listed: [Tart.ListedVM]?, detector: GuestOSDetector, logger: Logger) -> [(vm: String, mb: Int)] {
        state.runners.filter { runs($0, listed: listed) }.map { ($0.vm, keptMemory(of: $0.vm, detector: detector, logger: logger)) }
    }

    static func keptMemory(of vm: String, detector: GuestOSDetector, logger: Logger) -> Int {
        if let mb = detector.memoryMb(vmNamed: vm) {
            return MemoryLimit.counted(mb)
        }
        logger.warning("cannot read the memory size of \(vm), which sand kept from before the restart; it is counted as 0")
        return 0
    }

    // A record with no name whose VM is missing, written so recently that a tart clone left by a killed sand
    // may still create the VM.
    static func mayStillBeCloned(_ record: OnDemandRecord, listed: [Tart.ListedVM]?, now: Date) -> Bool {
        guard record.runnerName == nil, !record.registrationGone, let listed, !listed.contains(where: { $0.name == record.vm }) else {
            return false
        }
        return now.timeIntervalSince(record.phaseSince) < missingCloneRecheck.seconds
    }

    static func missingApp(_ record: OnDemandRecord) -> String {
        "record \(record.vm) needs App \(record.app) on \(record.apiURL), which this config does not name"
    }
}

struct SilentRunnerDelegate: TrackedRunnerDelegate {
    func runner(_ vm: String, reported report: RunnerReport) async {}
}
