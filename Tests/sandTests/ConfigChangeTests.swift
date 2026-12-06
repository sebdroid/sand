import Foundation
import Testing
import Yams
@testable import sand

@Suite(.removesTemporaryFolders) struct ConfigChangeTests {
    private func change(_ old: String, _ new: String) -> ConfigChange {
        ConfigChange.between(old: Data(old.utf8), new: Data(new.utf8))
    }

    private static func type(_ name: String, _ body: String) -> String {
        "  - name: \(name)\n    vm: { source: { type: local, name: golden } }\n" + body
    }

    @Test func runnerTypesAddedRemovedAndChangedAreNamed() {
        let old = """
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden } } }
              - { name: linux, vm: { source: { type: local, name: ubuntu } } }
            """
        let new = """
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden-2 } } }
              - { name: xl, vm: { source: { type: local, name: golden } } }
            """
        let found = change(old, new)
        #expect(found.runnerTypes == ConfigChange.Group(added: ["xl"], removed: ["linux"], changed: ["mac"]))
        #expect(found.summary == "runner types added xl; removed linux; changed mac.")
    }

    @Test func runnersEntriesAreNamedAndUnnamedOnesByPosition() {
        let old = """
            runners:
              - { name: slot, vm: { source: { type: local, name: golden } }, provisioner: { type: script, config: { run: "true" } }, stopAfter: 1 }
              - { name: "", vm: { source: { type: local, name: golden } }, provisioner: { type: script, config: { run: "true" } }, stopAfter: 1 }
            """
        let new = old.replacingOccurrences(of: "stopAfter: 1", with: "stopAfter: 2")
        #expect(change(old, new).runners.changed == ["slot", "runner2"])
    }

    @Test func serversAreNamedByNameThenServerUrlThenGithubDotCom() {
        let old = """
            github:
              - { name: work, appId: 1 }
              - { serverUrl: "https://example.ghe.com", appId: 2 }
              - { appId: 3 }
            """
        let new = """
            github:
              - { name: work, appId: 10 }
              - { serverUrl: "https://example.ghe.com", appId: 20 }
              - { appId: 30 }
            """
        #expect(change(old, new).servers.changed == ["work", "https://example.ghe.com", "github.com"])
        #expect(change(old, new).summary == "servers changed work, https://example.ghe.com, github.com.")
    }

    @Test func aMoveIsAChangeSinceRouteOrderNumbersTheWarmVMs() {
        let old = "github:\n  - { name: a, appId: 1 }\n  - { name: b, appId: 2 }\n"
        let new = "github:\n  - { name: b, appId: 2 }\n  - { name: a, appId: 1 }\n"
        #expect(change(old, new).servers == ConfigChange.Group(reordered: true))
        #expect(change(old, new).summary == "servers order changed.")
    }

    @Test func defaultsCountOnlyThroughTheTypesTheyResolveInto() {
        let inDefaults = "defaults: { preRun: echo hi, idleTimeout: 7m }\nrunnerTypes:\n" + Self.type("mac", "") + Self.type("linux", "")
        let inTypes = "runnerTypes:\n" + Self.type("mac", "    preRun: echo hi\n    idleTimeout: 7m\n") + Self.type("linux", "    preRun: echo hi\n    idleTimeout: 7m\n")
        #expect(change(inDefaults, inTypes).isEmpty)

        let overridden = "defaults: { preRun: echo hi }\nrunnerTypes:\n" + Self.type("mac", "    preRun: echo mine\n")
        #expect(change(overridden, overridden.replacingOccurrences(of: "echo hi", with: "echo bye")).isEmpty)

        let found = change(inDefaults, inDefaults.replacingOccurrences(of: "7m", with: "8m"))
        #expect(found.runnerTypes == ConfigChange.Group(changed: ["mac", "linux"]))
        #expect(found.summary == "runner types changed mac, linux.")
    }

    @Test func pollIntervalIsNoticed() {
        let found = change("pollInterval: 30s\n", "pollInterval: 1m\n")
        #expect(found.pollInterval)
        #expect(found.summary == "pollInterval changed.")
    }

    @Test func theHostSectionIsNoticed() {
        let reserve = change("pollInterval: 30s\n", "pollInterval: 30s\nhost: { memory: { reserve: 4GB } }\n")
        #expect(!reserve.isEmpty)
        #expect(reserve.summary == "host changed.")
        #expect(change("host: { memory: { reserve: 4GB } }\n", "host: { memory: unlimited }\n").summary == "host changed.")
        #expect(change("host: { memory: unlimited }\n", "host: { memory: unlimited }\n").isEmpty)
        #expect(change("host: { disk: { reserve: 10GB } }\n", "host: { disk: { reserve: 10GB }, cores: { use: 6 } }\n").summary == "host changed.")
    }

    // The section holds each value as written, so a reload sees what the operator wrote, not the figure it gives.
    @Test func aHostValueCountsAsWrittenAndOnlyLayoutQuotingOrTheCaseOfUnlimitedIsNoChange() {
        #expect(change("pollInterval: 30s\n", "pollInterval: 30s\nhost: {}\n").isEmpty)
        #expect(change("host: { memory: { reserve: 2GB } }\n", "host:\n  memory:\n    reserve: \"2GB\" # the default\n").isEmpty)
        #expect(change("host: { memory: unlimited }\n", "host: { memory: Unlimited }\n").isEmpty)

        #expect(change("host: { memory: { reserve: 2GB } }\n", "host: { memory: { reserve: 2048MB } }\n").summary == "host changed.")
        #expect(change("host: { memory: { use: 8GB } }\n", "host: { memory: { use: 50% } }\n").summary == "host changed.")
        #expect(change("host: { memory: {} }\n", "host: { memory: unlimited }\n").summary == "host changed.")
    }

    @Test func aCommentALayoutChangeOrAnXKeyIsNoChange() {
        let old = "runnerTypes:\n  - name: box\n    vm: { source: { type: local, name: golden } }\nscript:\n  - name: slot\n    runnerType: box\n    run: \"true\"\n"
        let new = """
            # the slot runner
            x-note: { anything: [1, 2] }
            runnerTypes:
              - { vm: { source: { name: golden, type: local } }, name: "box" }
            script:
              - { run: "true", runnerType: box, name: "slot" } # one run

            """
        #expect(change(old, new).isEmpty)
        #expect(change(old, new).summary == "no change to what sand serves")
    }

    static let script = """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
        script:
          - name: pool
            runnerType: agent
            run: exec agent start
            warm: 2
            secrets:
              A_TOKEN: { path: /tmp/a-token }
              B_TOKEN: { command: [/usr/local/bin/secret, b] }
            drain: pkill -TERM agent
          - { name: other, runnerType: agent, run: exec agent start }

        """

    @Test(arguments: [
        ("name: pool", "name: pool2"),
        ("runnerType: agent\n", "runnerType: agent2\n"),
        ("run: exec agent start\n", "run: exec agent start --debug\n"),
        ("warm: 2", "warm: 3"),
        ("drain: pkill -TERM agent", "drain: pkill -INT agent"),
        ("A_TOKEN: { path", "C_TOKEN: { path"),
        ("path: /tmp/a-token", "path: /tmp/a-token-2"),
        ("[/usr/local/bin/secret, b]", "[/usr/local/bin/secret, c]"),
        ("A_TOKEN: { path: /tmp/a-token }", "A_TOKEN: { command: [/bin/cat, /tmp/a-token] }"),
    ])
    func everyKeyOfAScriptEntryCountsAsAChangeToIt(_ edit: (String, String)) {
        let found = change(Self.script, Self.script.replacingOccurrences(of: edit.0, with: edit.1))
        #expect(!found.isEmpty)
        #expect(found.runnerTypes.isEmpty && found.runners.isEmpty && found.servers.isEmpty)
        #expect(found.script.changed == ["pool"] || found.script.added == ["pool2"], "\(found)")
    }

    // Script VMs take the slots after every other warm VM, in entry order, so a move alone is a change.
    @Test func aScriptEntryAddedRemovedChangedOrMovedIsNamed() {
        let moved = Self.script.replacingOccurrences(of: "  - { name: other, runnerType: agent, run: exec agent start }\n", with: "")
            .replacingOccurrences(of: "script:\n", with: "script:\n  - { name: other, runnerType: agent, run: exec agent start }\n")
        #expect(change(Self.script, moved).script == ConfigChange.Group(reordered: true))
        #expect(change(Self.script, moved).summary == "script entries order changed.")

        let edited = Self.script.replacingOccurrences(of: "name: other", with: "name: fresh").replacingOccurrences(of: "warm: 2", with: "warm: 1")
        #expect(change(Self.script, edited).summary == "script entries added fresh; removed other; changed pool.")
    }

    @Test func commentsLayoutQuotingAndTheOrderOfSecretsInTheScriptSectionAreNoChange() {
        let rewritten = """
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden } } }
            # the agents of another CI system
            script:
              - { name: "pool", runnerType: 'agent', run: "exec agent start", warm: 2, drain: "pkill -TERM agent", secrets: { B_TOKEN: { command: ["/usr/local/bin/secret", "b"] }, A_TOKEN: { path: "/tmp/a-token" } } }   # two VMs
              - name: other
                run: exec agent start
                runnerType: agent

            """
        #expect(change(Self.script, rewritten).isEmpty, "\(change(Self.script, rewritten))")
    }

    // One count for all of a type's warm loops, so it is the type that changes.
    @Test func stopAfterOnARunnerTypeIsAChangeToTheType() {
        let old = "runnerTypes:\n" + Self.type("agent", "    stopAfter: 50\n")
        let found = change(old, old.replacingOccurrences(of: "stopAfter: 50", with: "stopAfter: 51"))
        #expect(found.runnerTypes == ConfigChange.Group(changed: ["agent"]))
        #expect(!change(old, "runnerTypes:\n" + Self.type("agent", "")).isEmpty)
    }

    // A cache is compared by its name and value, so a rewrite of the map is no change, and a change to a cache also
    // changes the runner types that take it.
    @Test func toolCachesCountByNameAndValueNotByLayout() {
        let old = "runnerTypes:\n" + Self.type("mac", "") + "toolCaches:\n  legacy: { tools: { add: { python: [\"3.10.*\"] } }, refresh: 7d }\n  github: false\ndefaults:\n  vm:\n    toolCaches: [legacy]\n"
        let rewritten = """
            runnerTypes:
              - { name: mac, vm: { source: { name: golden, type: local } } }
            toolCaches:
              github: false
              # built by sand
              legacy:
                refresh: "7d"
                tools:
                  add:
                    python: ['3.10.*']
            defaults:
              vm: { toolCaches: ["legacy"] }

            """
        #expect(change(old, rewritten).isEmpty, "\(change(old, rewritten))")
        let found = change(old, old.replacingOccurrences(of: "refresh: 7d", with: "refresh: 1d"))
        #expect(found.toolCaches == ConfigChange.Group(changed: ["legacy"]))
        #expect(found.runnerTypes == ConfigChange.Group(changed: ["mac"]))
        #expect(change(old, old.replacingOccurrences(of: "3.10.*", with: "3.11.*")).summary == "runner types changed mac. tool caches changed legacy.")
    }

    // The built-in github is in every config: an entry for it changes it, false takes it away, and only a cache of the
    // operator's own is added or removed by its entry.
    @Test(arguments: [
        ("", "toolCaches:\n  github: { tools: { add: { python: [\"3.12.*\"] } } }\n", "tool caches changed github."),
        ("toolCaches:\n  github: { tools: { add: { python: [\"3.12.*\"] } } }\n", "", "tool caches changed github."),
        ("", "toolCaches:\n  github: {}\n", "no change to what sand serves"),
        ("", "toolCaches:\n  github: false\n", "tool caches removed github."),
        ("toolCaches:\n  github: false\n", "", "tool caches added github."),
        ("toolCaches:\n  github: false\n", "toolCaches:\n  github: { tools: { add: { python: [\"3.12.*\"] } } }\n", "tool caches added github."),
        ("", "toolCaches:\n  legacy: { image: /tmp/legacy.img }\n", "tool caches added legacy."),
        ("toolCaches:\n  legacy: { image: /tmp/legacy.img }\n", "", "tool caches removed legacy."),
    ])
    func theBuiltInCacheIsChangedOrTurnedOffAndAnOwnCacheIsAddedOrRemoved(old: String, new: String, summary: String) {
        #expect(change("pollInterval: 1m\n" + old, "pollInterval: 1m\n" + new).summary == summary)
    }

    @Test func aConfigThatDoesNotLoadIsAChange() {
        #expect(change("script: [\n", "script: []\n").summary == "the content changed")
        #expect(!change("script: [\n", "script: []\n").isEmpty)
    }
}

// Every key a config can hold, changed one at a time, must count as a change. The keys come from ConfigKeys, which a
// reload needs to know a key by, since it refuses a config with a key that is not there. So a key added to the config
// later is walked here too, and this fails until ConfigChange sees it, or until the base below gets the mapping the
// key needs to load.
@Suite struct ConfigChangeCompletenessTests {
    // In a map whose keys the operator names, such as a script entry's secrets, the nth pair's value or its key.
    enum Step: CustomStringConvertible {
        case key(String)
        case index(Int)
        case entry(Int)
        case entryName(Int)

        var description: String {
            switch self {
            case .key(let key):
                return ".\(key)"
            case .index(let index):
                return "[\(index)]"
            case .entry(let index):
                return ".<entry \(index)>"
            case .entryName(let index):
                return ".<name of entry \(index)>"
            }
        }
    }

    static let vm = """
        source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-xcode:latest, name: golden, refresh: 1h }
        guest: macos
        hardware: { ramGb: 8, cpuCores: 4, display: { width: 1280, height: 720, unit: px, refit: true }, audio: false }
        mounts: [{ host: /tmp/gha-cache, name: gha-cache, mode: ro }]
        cache: { host: /tmp/actions-runner, name: runner }
        runnerCache: copy
        run: { noGraphics: true, noClipboard: false, nested: false, rootDiskOpts: sync=none, softnet: true, softnetAllow: [10.0.0.0/8], softnetBlock: [192.168.0.0/16], softnetBlockHost: true }
        diskSizeGb: 100
        ssh: { user: admin, password: admin, port: 22, connectMaxRetries: 10, verify: auto, agentTimeout: 2m }
        toolCaches: [dotnet, github]
        """

    static func vm(indent: Int) -> String {
        vm.split(separator: "\n").map { String(repeating: " ", count: indent) + $0 }.joined(separator: "\n")
    }

    static let healthCheck = "{ command: pgrep -fl Runner.Listener, interval: 30, delay: 60 }"

    static let base = """
        pollInterval: 1m
        host:
          memory: { use: 20GB, reserve: 2GB, liveCheck: onDemand }
          cores: { use: 6, reserve: 2 }
          disk: { use: 40%, reserve: 5GB }
          caches: { runner: /tmp/actions-runner, tools: /tmp/tool-cache, dotComTokenPath: /tmp/github-com-token }
        toolCaches:
          dotnet:
            from: github
            tools: { add: { python: ["3.10.*"] }, remove: { go: ["*"] } }
            actions: { add: [ruby/setup-ruby@v1], remove: [github/codeql-action] }
            steps: [{ uses: actions/setup-dotnet@v4, with: { dotnet-version: 8.0.x } }]
            script: echo built
            env: { DOTNET_ROOT: "${volume}/dotnet" }
            commands: { dotnet: "${volume}/dotnet/dotnet" }
            refresh: 7d
            buildTimeout: 90m
            image: /tmp/tool-cache.img
          github: {}
        defaults:
          vm:
        \(vm(indent: 4))
          preRun: echo defaults
          postRun: echo defaults done
          healthCheck: \(healthCheck)
          extraLabels: [office]
          idleTimeout: 5m
          parkAfter: 4
          parkFor: 1h
        runnerTypes:
          - name: macos
            runnerName: mac-1-macos
            vm:
        \(vm(indent: 6))
            preRun: echo macos
            postRun: echo macos done
            healthCheck: \(healthCheck)
            extraLabels: [xcode]
            maxRunners: 2
            idleTimeout: 10m
            stopAfter: 50
            parkAfter: 2
            parkFor: 30m
          - name: ubuntu
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
            maxRunners: 4
        github:
          - name: dotcom
            serverUrl: https://github.com
            appId: 111111
            clientId: Iv1.abc
            privateKeyPath: /tmp/dotcom.pem
            privateKeyCommand: [/usr/local/bin/key, dotcom]
            organizations: [my-org]
            repositories: [someone/tool]
            runnerGroup: macos
            extraLabels: [dotcom]
            maxRunners: 3
            pollInterval: 30s
            registration: jit
            offers: [macos, ubuntu]
            overrides:
              - runnerType: macos
                organizations: [my-org]
                repositories: []
                runnerGroup: macos-release
                extraLabels: [release]
                warm: 1
                maxRunners: 2
                idleTimeout: 15m
                registration: jit
          - name: work
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyCommand: [/usr/local/bin/key, work]
            organizations: [ios]
        runners:
          - name: mac-burst
            vm:
        \(vm(indent: 6))
            provisioner:
              type: github
              config:
                appId: 7
                clientId: Iv1.def
                organization: other-org
                repository: tool
                privateKeyPath: /tmp/other.pem
                privateKeyCommand: [/usr/local/bin/key, other]
                runnerName: mac-burst
                extraLabels: [burst]
                runnerGroup: burst
                serverUrl: https://github.com
                registration: jit
            preRun: echo burst
            postRun: echo burst done
            stopAfter: 3
            healthCheck: \(healthCheck)
            warm: 1
            maxRunners: 2
            idleTimeout: 5m
            parkAfter: 5
            parkFor: 2h
          - name: scripted
            vm:
        \(vm(indent: 6))
            provisioner: { type: script, config: { run: echo hello } }
            preRun: echo scripted
            postRun: echo scripted done
            stopAfter: 1
            healthCheck: \(healthCheck)
            warm: 1
            maxRunners: 1
            idleTimeout: 5m
            parkAfter: never
            parkFor: reload
        script:
          - name: pool
            runnerType: ubuntu
            run: exec agent start --name "$SAND_VM_NAME"
            warm: 2
            secrets:
              AGENT_TOKEN: { path: /tmp/agent-token }
              CACHE_TOKEN: { command: [/usr/local/bin/secret, cache] }
            drain: pkill -TERM -f '^agent start'
          - name: other
            runnerType: macos
            run: exec agent start
        """

    static func leaves(_ schema: ConfigKeys, _ prefix: [Step]) -> [[Step]] {
        switch schema {
        case .value:
            return [prefix]
        case .retired:
            return []
        case .list(let element):
            return leaves(element, prefix + [.index(0)])
        case .dictionary(let element):
            return [prefix + [.entryName(0)]] + leaves(element, prefix + [.entry(0)])
        case .map(let keys):
            return keys.sorted { $0.key < $1.key }.flatMap { leaves($0.value, prefix + [.key($0.key)]) }
        }
    }

    // The sections as ConfigKeys.issues walks them.
    static let sections: [String: [[Step]]] = [
        "pollInterval": [[.key("pollInterval")]],
        "defaults": leaves(ConfigKeys.defaults, [.key("defaults")]),
        "runnerTypes": leaves(ConfigKeys.runnerType, [.key("runnerTypes"), .index(0)]),
        "github": leaves(ConfigKeys.githubServer, [.key("github"), .index(0)]).filter { $0.last?.description != ".overrides" }
            + leaves(ConfigKeys.override, [.key("github"), .index(0), .key("overrides"), .index(0)]),
        "runners": leaves(ConfigKeys.runnerEntry(provisionerType: "github"), [.key("runners"), .index(0)])
            + leaves(ConfigKeys.runnerEntry(provisionerType: "script"), [.key("runners"), .index(1)]),
        "script": leaves(ConfigKeys.scriptEntry, [.key("script"), .index(0)]),
        "host": leaves(ConfigKeys.host, [.key("host")]) + hostResources.map { [.key("host"), .key($0)] },
        "toolCaches": leaves(.dictionary(ConfigKeys.toolCache), [.key("toolCaches")]),
    ]

    // Each can be the word unlimited in place of its map.
    static let hostResources = ["memory", "cores", "disk"]

    static func node(at path: ArraySlice<Step>, in node: Node?) -> Node? {
        guard let step = path.first else {
            return node
        }
        switch step {
        case .key(let key):
            return Self.node(at: path.dropFirst(), in: node?.mapping?[key])
        case .index(let index):
            guard let items = node?.sequence, index < items.count else {
                return nil
            }
            return Self.node(at: path.dropFirst(), in: items[index])
        case .entry(let index), .entryName(let index):
            guard let pairs = node?.mapping, index < pairs.count else {
                return nil
            }
            let pair = pairs[pairs.index(pairs.startIndex, offsetBy: index)]
            if case .entryName = step {
                return pair.key
            }
            return Self.node(at: path.dropFirst(), in: pair.value)
        }
    }

    // A missing mapping on the way is made; nil removes the key.
    static func setting(_ path: ArraySlice<Step>, to value: Node?, in node: Node?) -> Node? {
        guard let step = path.first else {
            return value
        }
        switch step {
        case .key(let key):
            var mapping = node?.mapping ?? Node.Mapping([])
            mapping[key] = setting(path.dropFirst(), to: value, in: mapping[key])
            return .mapping(mapping)
        case .index(let index):
            guard var items = node?.sequence, index < items.count else {
                return node
            }
            items[index] = setting(path.dropFirst(), to: value, in: items[index]) ?? items[index]
            return .sequence(items)
        case .entry(let index), .entryName(let index):
            guard var pairs = node?.mapping, index < pairs.count else {
                return node
            }
            let at = pairs.index(pairs.startIndex, offsetBy: index)
            if case .entryName = step {
                pairs[at] = (key: value ?? pairs[at].key, value: pairs[at].value)
            } else {
                pairs[at] = (key: pairs[at].key, value: setting(path.dropFirst(), to: value, in: pairs[at].value) ?? pairs[at].value)
            }
            return .mapping(pairs)
        }
    }

    // A default under defaults shows only in a type that does not set the key itself, and vm keys are overlaid whole.
    static func withoutTypeOverrides(of path: [Step], in root: Node) -> Node {
        guard path.first?.description == ".defaults", path.count > 1 else {
            return root
        }
        let typeKey = path[1].description == ".vm" && path.count > 2 ? Array(path[1...2]) : [path[1]]
        var root: Node? = root
        for index in 0..<(node(at: [.key("runnerTypes")], in: root)?.sequence?.count ?? 0) {
            root = setting(ArraySlice([.key("runnerTypes"), .index(index)] + typeKey), to: nil, in: root)
        }
        return root!
    }

    static func scalars(_ node: Node) -> [String] {
        switch node {
        case .scalar(let scalar):
            return [scalar.string]
        case .mapping(let mapping):
            return mapping.flatMap { scalars($0.key) + scalars($0.value) }
        case .sequence(let sequence):
            return sequence.flatMap(scalars)
        case .alias:
            return []
        }
    }

    // A value that needs another shape around it, such as another provisioner type, is tried by taking the mapping
    // around it from the other elements of the list it is in.
    static func shapes(for path: [Step], in root: Node) -> [(path: [Step], value: Node)] {
        guard let listAt = path.lastIndex(where: { if case .index = $0 { return true } else { return false } }), path.count > listAt + 2,
              case .index(let own) = path[listAt] else {
            return []
        }
        let parent = Array(path[(listAt + 1)..<(path.count - 1)])
        let count = node(at: ArraySlice(path[..<listAt]), in: root)?.sequence?.count ?? 0
        return (0..<count).filter { $0 != own }.compactMap { other in
            node(at: ArraySlice(path[..<listAt] + [.index(other)] + parent), in: root).map { (Array(path[...listAt] + parent), $0) }
        }
    }

    // An operator's name is a new scalar: a list, or a name another pair of the map already has, would lose a pair,
    // which is a change for another reason.
    static func fits(_ candidate: Node, at path: [Step], in root: Node) -> Bool {
        guard case .entryName? = path.last else {
            return true
        }
        let names = node(at: ArraySlice(path.dropLast()), in: root)?.mapping?.keys.compactMap(\.string) ?? []
        return candidate.scalar.map { !names.contains($0.string) } ?? false
    }

    static func candidates(for value: Node?, pool: [String]) -> [Node] {
        var found: [Node] = []
        switch value {
        case .scalar(let scalar)?:
            let text = scalar.string
            if let number = Int(text) {
                found.append(Node(String(number + 1)))
            }
            if text == "true" || text == "false" {
                found.append(Node(text == "true" ? "false" : "true"))
            }
            found.append(Node(text + "x"))
        case .sequence(let items)?:
            found.append(.sequence(Node.Sequence(Array(items) + [Node("x")])))
            if !items.isEmpty {
                found.append(.sequence(Node.Sequence(Array(items.dropFirst()))))
            }
        case .mapping(let pairs)?:
            // A map of operator's names, such as the tools of toolCaches.<name>.tools.add, gains a pair or loses its first.
            found.append(.mapping(Node.Mapping(Array(pairs) + [(key: Node("x"), value: .sequence(Node.Sequence([Node("x")])))])))
            if !pairs.isEmpty {
                found.append(.mapping(Node.Mapping(Array(pairs.dropFirst()))))
            }
        default:
            break
        }
        return found + pool.map { Node($0) } + [.sequence(Node.Sequence([Node("x")]))]
    }

    static let enumWords = Config.VMSource.SourceType.allCases.map(\.rawValue) + Config.Display.Unit.allCases.map(\.rawValue)
        + Config.DirectoryMount.Mode.allCases.map(\.rawValue) + Config.SSH.Verify.allCases.map(\.rawValue)
        + Config.Provisioner.ProvisionerType.allCases.map(\.rawValue) + GitHubProvisionerConfig.Registration.allCases.map(\.rawValue)
        + RunnerCacheMode.allCases.map(\.configText) + LiveCheck.allCases.map(\.rawValue) + [HostResource<HostConfig.Memory>.unlimitedText]
        + ["7", "true", "false", "x", "45s"]

    @Test func theWalkCoversEveryTopLevelKey() {
        #expect(Set(Self.sections.keys) == Set(ConfigKeys.topLevel))
    }

    @Test func theBaseLoadsWithNoUnknownKey() throws {
        #expect(ConfigKeys.issues(yaml: Self.base).isEmpty)
        _ = try Config.load(data: Data(Self.base.utf8))
    }

    @Test func theBaseSetsEveryToolCacheKey() throws {
        let config = try Config.load(data: Data(Self.base.utf8))
        let every = Config.ToolCacheDefinition(
            from: "github",
            tools: .init(add: ["python": ["3.10.*"]], remove: ["go": ["*"]]),
            actions: .init(add: ["ruby/setup-ruby@v1"], remove: ["github/codeql-action"]),
            steps: [.init(uses: "actions/setup-dotnet@v4", with: ["dotnet-version": "8.0.x"])],
            script: "echo built",
            env: ["DOTNET_ROOT": "${volume}/dotnet"],
            commands: ["dotnet": "${volume}/dotnet/dotnet"],
            refresh: "7d",
            buildTimeout: "90m",
            image: "/tmp/tool-cache.img"
        )
        #expect(config.toolCaches.entries == ["dotnet": .defined(every), "github": .empty])
        #expect(config.defaults?.vm?.toolCaches == ["dotnet", "github"])
        #expect(config.runnerTypes.first?.vm?.toolCaches == ["dotnet", "github"])
        #expect(config.runners.map(\.vm.toolCaches) == [["dotnet", "github"], ["dotnet", "github"]])
        #expect(Self.sections["toolCaches"]?.count == 14)
    }

    @Test func theBaseSetsEveryKeyUnderHost() throws {
        let host = try #require(try Config.load(data: Data(Self.base.utf8)).host)
        #expect(host == HostConfig(
            memory: .limited(.init(use: "20GB", reserve: "2GB", liveCheck: "onDemand")),
            cores: .limited(.init(use: "6", reserve: "2")),
            disk: .limited(.init(use: "40%", reserve: "5GB")),
            caches: .init(runner: "/tmp/actions-runner", tools: "/tmp/tool-cache", dotComTokenPath: "/tmp/github-com-token")
        ))
        #expect(Self.sections["host"]?.count == 13)
    }

    @Test(arguments: ConfigChangeCompletenessTests.hostResources)
    func theWordUnlimitedCountsAsAChangeToEachHostResource(resource: String) throws {
        let root = try #require(try Yams.compose(yaml: Self.base))
        func config(_ word: String) throws -> Config {
            let node = try #require(Self.setting(ArraySlice([.key("host"), .key(resource)]), to: Node(word), in: root))
            return try Config.load(data: Data(try Yams.serialize(node: node).utf8))
        }
        let limited = try Config.load(data: Data(Self.base.utf8))
        let unlimited = try config(HostResource<HostConfig.Memory>.unlimitedText)

        #expect(ConfigChange.between(old: limited, new: unlimited).summary == "host changed.")
        #expect(ConfigChange.between(old: unlimited, new: limited).summary == "host changed.")
        #expect(ConfigChange.between(old: unlimited, new: try config("Unlimited")).isEmpty)
    }

    @Test(arguments: ConfigKeys.topLevel)
    func everyKeyCountsAsAChange(section: String) throws {
        let root = try #require(try Yams.compose(yaml: Self.base))
        let pool = Array(Set(Self.scalars(root) + Self.enumWords)).sorted()
        for path in Self.sections[section] ?? [] {
            let name = path.map(\.description).joined()
            let base = Self.withoutTypeOverrides(of: path, in: root)
            let baseConfig = try Config.load(data: Data(try Yams.serialize(node: base).utf8))
            let current = Self.node(at: ArraySlice(path), in: base)
            var loaded = 0
            var seen = false
            let tries = Self.candidates(for: current, pool: pool).filter { $0 != current && Self.fits($0, at: path, in: base) }.map { (path: path, value: $0) } + Self.shapes(for: path, in: base)
            for (at, candidate) in tries {
                guard let changed = Self.setting(ArraySlice(at), to: candidate, in: base),
                      let config = try? Config.load(data: Data(try Yams.serialize(node: changed).utf8)) else {
                    continue
                }
                loaded += 1
                if !ConfigChange.between(old: baseConfig, new: config).isEmpty {
                    seen = true
                    break
                }
            }
            #expect(loaded > 0, "no value tried for \(name) loads; give the base the mapping it needs")
            #expect(seen || loaded == 0, "a change to \(name) is no change to ConfigChange, so a reload would skip it")
        }
    }
}
