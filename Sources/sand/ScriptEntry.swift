import Foundation

extension Config {
    // A value a script entry's command gets as an environment variable, read on the Mac from a file or a command.
    struct ScriptSecret: Decodable, Sendable, Equatable {
        let path: String?
        let command: [String]?

        init(path: String? = nil, command: [String]? = nil) {
            self.path = path
            self.command = command
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decodeIfPresent(String.self, forKey: .path)
            command = try GitHubAppKeySource.decodeCommand(container, forKey: .command)
        }

        private enum CodingKeys: String, CodingKey {
            case path, command
        }

        var setting: String {
            command == nil ? "path" : "command"
        }

        var location: String {
            command.map { $0.first ?? "" } ?? path ?? ""
        }
    }

    // Fresh VMs of a runner type that each run the operator's command over SSH in place of an Actions runner, and
    // are replaced when it exits.
    struct ScriptEntry: Decodable, Equatable, Sendable {
        static let defaultWarm = 1

        let name: String
        let runnerType: String
        let run: String
        let warm: Int?
        let secrets: [String: ScriptSecret]
        let drain: String?

        init(name: String, runnerType: String, run: String, warm: Int? = nil, secrets: [String: ScriptSecret] = [:], drain: String? = nil) {
            self.name = name
            self.runnerType = runnerType
            self.run = run
            self.warm = warm
            self.secrets = secrets
            self.drain = drain
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                name: try container.decodeIfPresent(String.self, forKey: .name) ?? "",
                runnerType: try container.decodeIfPresent(String.self, forKey: .runnerType) ?? "",
                run: try container.decodeIfPresent(String.self, forKey: .run) ?? "",
                warm: try container.decodeIfPresent(Int.self, forKey: .warm),
                secrets: try container.decodeIfPresent([String: ScriptSecret].self, forKey: .secrets) ?? [:],
                drain: try container.decodeIfPresent(String.self, forKey: .drain)
            )
        }

        private enum CodingKeys: String, CodingKey {
            case name, runnerType, run, warm, secrets, drain
        }

        var resolvedWarm: Int {
            warm ?? Self.defaultWarm
        }

        // The order in which the command reads the values from its standard input.
        var secretNames: [String] {
            secrets.keys.sorted()
        }

        var label: String {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "script <unnamed>" : "script \(trimmed)"
        }

        func vmName(_ number: Int) -> String {
            "\(name)-\(number)"
        }

        func expanded() -> ScriptEntry {
            ScriptEntry(
                name: name,
                runnerType: runnerType,
                run: run,
                warm: warm,
                secrets: secrets.mapValues { ScriptSecret(path: $0.path.map(Config.expandPath), command: $0.command.map(Config.expandProgram)) },
                drain: drain
            )
        }
    }

    func scriptRunnerType(_ entry: ScriptEntry) -> Int? {
        runnerTypeIndex(named: entry.runnerType.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // Each VM of each script entry, in config order, run by the warm loop with the type's VM and stages.
    func scriptRunners() -> [ScriptRunner] {
        let types = resolvedRunnerTypes
        var runners: [ScriptRunner] = []
        for (index, entry) in script.enumerated() {
            guard entry.resolvedWarm > 0, let typeIndex = scriptRunnerType(entry), let vm = types[typeIndex].vm else {
                continue
            }
            let type = types[typeIndex]
            let provisioner = Provisioner(
                type: .script,
                script: .init(run: entry.run, secretNames: entry.secretNames, drain: entry.drain, pipesInput: true),
                github: nil
            )
            for number in 1...entry.resolvedWarm {
                runners.append(ScriptRunner(
                    entryIndex: index,
                    typeName: type.name,
                    config: RunnerConfig(
                        name: entry.vmName(number),
                        vm: vm,
                        provisioner: provisioner,
                        preRun: type.preRun,
                        postRun: type.postRun,
                        stopAfter: type.stopAfter,
                        healthCheck: type.healthCheck,
                        parkAfter: type.parkAfter,
                        parkFor: type.parkFor
                    )
                ))
            }
        }
        return runners
    }
}

struct ScriptRunner: Sendable {
    let entryIndex: Int
    let typeName: String
    let config: Config.RunnerConfig

    var vmName: String {
        config.name
    }
}
