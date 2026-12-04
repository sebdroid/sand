import Foundation

struct AppIdentity: Sendable, Hashable {
    let apiURL: String
    let appId: Int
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
        return Set(keys.compactMap { key in key.appId.map { AppIdentity(apiURL: key.apiURL, appId: $0) } })
    }

    static func registrationApps(config: Config, logger: Logger) -> [RegistrationApp] {
        ((try? GitHubDemandClient.clientKeys(config: config)) ?? []).compactMap { key in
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
                return RegistrationApp(host: try GitHubHost(serverUrl: serverUrl), auth: try DoctorJobs.appAuth(credential))
            } catch {
                logger.error("cannot use App \(key.appId.map(String.init) ?? "?") on \(key.apiURL): \(error.localizedDescription)")
                return nil
            }
        }
    }

    static func app(of record: OnDemandRecord) -> AppIdentity {
        AppIdentity(apiURL: record.apiURL, appId: record.appId)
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

    // A record with no name whose VM is missing, written so recently that a tart clone left by a killed sand
    // may still create the VM.
    static func mayStillBeCloned(_ record: OnDemandRecord, listed: [Tart.ListedVM]?, now: Date) -> Bool {
        guard record.runnerName == nil, !record.registrationGone, let listed, !listed.contains(where: { $0.name == record.vm }) else {
            return false
        }
        return now.timeIntervalSince(record.phaseSince) < missingCloneRecheck.seconds
    }

    static func missingApp(_ record: OnDemandRecord) -> String {
        "record \(record.vm) needs App \(record.appId) on \(record.apiURL), which this config does not name"
    }
}

struct SilentRunnerDelegate: TrackedRunnerDelegate {
    func runner(_ vm: String, reported report: RunnerReport) async {}
}
