import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders) struct ConfigChangeTests {
    private func change(_ old: String, _ new: String) -> ConfigChange {
        ConfigChange.between(old: Data(old.utf8), new: Data(new.utf8))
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
              - { name: slot, stopAfter: 1 }
              - { stopAfter: 1 }
            """
        let new = """
            runners:
              - { name: slot, stopAfter: 2 }
              - { stopAfter: 2 }
            """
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

    @Test func defaultsAndPollIntervalAreNoticed() {
        let found = change("pollInterval: 30s\ndefaults: { warm: 1 }\n", "pollInterval: 1m\ndefaults: { warm: 2 }\n")
        #expect(found.defaults)
        #expect(found.pollInterval)
        #expect(found.summary == "defaults changed. pollInterval changed.")
    }

    @Test func aCommentOrALayoutChangeIsNoChange() {
        let old = "runners:\n  - name: slot\n    stopAfter: 1\n"
        let new = "# the slot runner\nrunners:\n  - { name: \"slot\", stopAfter: 1 } # one run\n"
        #expect(change(old, new).isEmpty)
        #expect(change(old, new).summary == "no change to runner types, runners entries, servers or defaults")
    }

    @Test func anEmptyFileReadsAsAnEmptyConfig() {
        #expect(change("", "runners:\n  - name: slot\n").runners.added == ["slot"])
        #expect(change("runners: [\n", "runners: []\n").summary == "the content changed")
    }
}
