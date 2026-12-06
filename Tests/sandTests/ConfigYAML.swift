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

    private static func flow(_ keys: [String]) -> String {
        "{ " + keys.joined(separator: ", ") + " }"
    }
}
