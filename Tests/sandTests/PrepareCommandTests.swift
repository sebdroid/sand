import ArgumentParser
import Testing
@testable import sand

@Suite struct PrepareCommandTests {
    @Test func prepareTakesTheConfigTheOnlyNamesAndTheLogOptions() throws {
        let prepare = try Prepare.parse(["--config", "/x/sand.yml", "--only", "mac", "--only", "linux", "--log-level", "debug"])

        #expect(prepare.config == "/x/sand.yml")
        #expect(prepare.only == ["mac", "linux"])
        #expect(prepare.logLevel.resolvedLevel() == .debug)
        #expect(throws: (any Error).self) { try Prepare.parse(["--dry-run"]) }
    }

    @Test func theRootHelpListsPrepareAndRunsHelpHidesTheDryRun() throws {
        #expect(Sand.helpMessage().contains("prepare"))
        #expect(!Run.helpMessage().contains("--dry-run"))
        #expect(try Run.parse(["--dry-run"]).dryRun)
    }

    @Test func prepareHelpFitsIn80Columns() {
        let help = Sand.helpMessage(for: Prepare.self, columns: 80)
        #expect(help.contains("USAGE: sand prepare"))
        // The parser never wraps the usage line, which is as long as every other command's.
        for line in help.split(separator: "\n") where !line.hasPrefix("USAGE:") {
            #expect(line.count <= 80, "\(line)")
        }
        for line in (Prepare.configuration.discussion).split(separator: "\n") {
            #expect(line.count <= 80, "\(line)")
        }
    }
}
