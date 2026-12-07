import Foundation
import Testing
@testable import sand

// More than half a million folders that tests made under the user's temp folder had piled up on a Mac.
@Suite(.removesTemporaryFolders)
struct TemporaryFoldersTests {
    // Only what this part made is counted, so the tests that run beside it cannot change the count.
    @Test func aPartOfTheSuiteThatUsesEveryKindOfFolderLeavesNoneBehind() async throws {
        let made = try await TemporaryFolders.removingAfterwards {
            try ConfigTests().parsesConfigAndExpandsPaths()
            try LogSafetyTests().writeAppendsLineToHandle()
            try OnDemandStateStoreTests().aLeftoverTemporaryFileIsIgnored()
            try await ReloadCheckTests().aMissingKeyFileIsAnEnvironmentProblemThatComesRightOnceTheKeyLands()
            await ChildValidateTests().aPassingValidateIsNoProblemAndItsFileIsGone()
            try await RunnerObserverTests().aWarmRunnerReportsBootingStartedBothMarkersAndFinishedWithTheExitCode()
            try await OnDemandSchedulerTests().aClientPollsNoSoonerThanItsInterval()
            try await StopRuleTests().anIdleRemovalDeletesFirstWaitsTheVetoThenDestroysAndReleases()
        }
        #expect(made.count >= 8)
        let left = made.filter { FileManager.default.fileExists(atPath: $0.path) }
        #expect(left.isEmpty, "left in the temp folder: \(left.map(\.lastPathComponent))")
    }

    @Test func aFolderLeftReadOnlyIsRemovedAndSoIsOneFromATestThatFailed() async throws {
        struct Failed: Error {}
        var made: [URL] = []
        await #expect(throws: Failed.self) {
            try await TemporaryFolders.removingAfterwards {
                let folder = try TemporaryFolders.make("read-only")
                let inner = folder.appendingPathComponent("inner")
                try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
                try Data("kept".utf8).writeUnsynced(to: inner.appendingPathComponent("file"))
                chmod(inner.path, 0o500)
                chmod(folder.path, 0o500)
                made.append(folder)
                throw Failed()
            }
        }

        #expect(made.count == 1)
        #expect(made.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func noTestMakesATemporaryFolderAnyOtherWay() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let exempt: Set = ["TemporaryFolders.swift", URL(fileURLWithPath: #filePath).lastPathComponent]
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") && !exempt.contains($0) }
        #expect(files.count > 50)
        let ways = ["FileManager.default.temporaryDirectory", "NSTemporaryDirectory", "itemReplacementDirectory", "mkdtemp", "mkstemp"]
        for file in files {
            let text = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            for way in ways where text.contains(way) {
                Issue.record("\(file) uses \(way); make the folder with TemporaryFolders so its test removes it")
            }
        }
    }
}
