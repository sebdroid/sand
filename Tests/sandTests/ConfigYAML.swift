import Foundation
@testable import sand

// Each argument is flow YAML text, such as "stopAfter: 1", placed inside the matching { ... }.
enum ConfigYAML {
    static let golden = "{ source: { type: local, name: golden } }"

    // A script entry that keeps VMs of one type running: <entry>-1, <entry>-2, ...
    static func script(
        _ entry: String = "slot",
        type: String = "box",
        vm: String = golden,
        run: String = "true",
        typeKeys: [String] = [],
        entryKeys: [String] = []
    ) -> String {
        """
        runnerTypes:
          - \(flow(["name: \(type)", "vm: \(vm)"] + typeKeys))
        script:
          - \(flow(["name: \(entry)", "runnerType: \(type)", "run: \"\(run)\""] + entryKeys))

        """
    }

    // A github entry for organization acme that keeps `warm` VMs of the type warm: <type>-warm1, ...
    static func githubWarm(
        _ type: String = "box",
        vm: String = golden,
        warm: Int = 1,
        key: String = "privateKeyPath: /dev/null",
        typeKeys: [String] = [],
        serverKeys: [String] = [],
        lineKeys: [String] = []
    ) -> String {
        let line = flow(["runnerType: \(type)", "warm: \(warm)"] + lineKeys)
        return """
        runnerTypes:
          - \(flow(["name: \(type)", "vm: \(vm)"] + typeKeys))
        github:
          - \(flow(["appId: 1", key, "organizations: [acme]"] + serverKeys + ["overrides: [\(line)]"]))

        """
    }

    // A github entry for organization acme whose type boots VMs only for queued jobs: <type>-od1, ...
    static func githubOnDemand(
        _ type: String = "box",
        vm: String = golden,
        maxRunners: Int = 1,
        key: String = "privateKeyPath: /dev/null",
        typeKeys: [String] = [],
        serverKeys: [String] = []
    ) -> String {
        """
        runnerTypes:
          - \(flow(["name: \(type)", "vm: \(vm)", "maxRunners: \(maxRunners)"] + typeKeys))
        github:
          - \(flow(["appId: 1", key, "organizations: [acme]"] + serverKeys))

        """
    }

    // Two github entries on two hosts, github work and github other, that name the App's key with the same text.
    static func githubPair(key: String) -> String {
        """
        runnerTypes:
          - \(flow(["name: box", "vm: \(golden)"]))
        github:
          - \(flow(["name: work", "appId: 1", key, "organizations: [acme]"]))
          - \(flow(["name: other", "serverUrl: https://example.ghe.com", "appId: 1", key, "organizations: [acme]"]))

        """
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // A flow list of double-quoted strings, such as a privateKeyCommand.
    static func list(_ items: [String]) -> String {
        "[" + items.map(quoted).joined(separator: ", ") + "]"
    }

    static func load(_ yaml: String) throws -> Config {
        try Config.load(data: Data(yaml.utf8))
    }

    private static func flow(_ keys: [String]) -> String {
        "{ " + keys.joined(separator: ", ") + " }"
    }
}
