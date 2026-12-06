import Foundation

// The units that running sand run processes parked, read from their park files whatever the config, so a warm-only
// config, which has no on-demand state, shows them too. A file of a process that no longer runs is left out.
struct DoctorParks {
    let files: [ParkFile.Contents]
    let now: Date

    init(stateDirectory: URL, isRunning: (Int32) -> Bool = DoctorJobs.isRunning, now: Date = Date()) {
        files = ParkFile.readLive(directory: ParkFile.directory(stateDirectory: stateDirectory), isRunning: isRunning).filter { !$0.parks.isEmpty }
        self.now = now
    }

    var lines: [String] {
        guard !files.isEmpty else {
            return ["- parked runner types: none"]
        }
        return files.flatMap { file in
            ["- parked runner types, from sand run pid \(file.pid):"] + file.parks.map { park in
                let until = park.until.map { "until \(moment($0))" } ?? ParkText.untilReload
                return DoctorJobs.printable("    \(Self.label(park)): since \(moment(park.since)) after \(ParkText.failedVMs(park.failures)), \(until); last \(park.lastVM), \(park.lastError)")
            }
        }
    }

    // Warnings, which leave the exit status alone: a park is sand run working as it should.
    var issues: [ConfigValidationIssue] {
        files.flatMap { file in
            file.parks.map { park in
                let until = park.until.map { " until \(moment($0))" } ?? ""
                return ConfigValidationIssue(
                    severity: .warning,
                    message: DoctorJobs.printable("\(Self.label(park)) is parked by sand run pid \(file.pid)\(until) after \(ParkText.failedVMs(park.failures)); reload the config (pkill -HUP -x sand) or restart sand to try again.")
                )
            }
        }
    }

    // "; type macos-26 is parked by sand run pid 4242 since 14:02Z after 3 failed VMs in a row: ..." for a job whose
    // route boots nothing while its type, or its type on that route's server, is parked. The pid names the process,
    // since another sand run on this Mac can serve the same type.
    func note(for route: RunnerRoute) -> String {
        let units: [(ParkUnit, String)]
        switch route.source {
        case .runnerType:
            units = [(.runnerType(named: route.name), "type \(route.name)"), (.route(typeNamed: route.name, server: route.server), "type \(route.name) on \(route.server)")]
        case .runner:
            units = [(.runner(route.name), "type \(route.name)")]
        }
        for (unit, subject) in units {
            for file in files {
                if let park = file.parks.first(where: { $0.unit == unit }) {
                    let until = park.until.map { ", until \(moment($0))," } ?? ""
                    return "; \(subject) is parked by sand run pid \(file.pid) since \(moment(park.since))\(until) after \(ParkText.failedVMs(park.failures)): \(park.lastError)"
                }
            }
        }
        return ""
    }

    private func moment(_ date: Date) -> String {
        ParkText.moment(date, now: now)
    }

    private static func label(_ park: ParkFile.Entry) -> String {
        park.unit?.label ?? "\(park.kind) \(park.name)"
    }
}
