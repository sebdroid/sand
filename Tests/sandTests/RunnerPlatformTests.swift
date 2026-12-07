import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RunnerPlatformTests {
    @Test func readsUnameOutput() {
        #expect(Runner.runnerPlatform(unameOutput: "Darwin\narm64\n") == "osx-arm64")
        #expect(Runner.runnerPlatform(unameOutput: "Linux\nx86_64\n") == "linux-x64")
    }

    @Test func ignoresLinesPrintedByTheLoginProfile() {
        let output = "welcome to the build vm\nlast login: today\nLinux\naarch64\n"
        #expect(Runner.runnerPlatform(unameOutput: output) == "linux-arm64")
    }

    @Test func ignoresBlankLinesAroundTheOutput() {
        #expect(Runner.runnerPlatform(unameOutput: "motd\n\nDarwin\r\narm64\r\n\n") == "osx-arm64")
    }

    @Test func rejectsIncompleteOrUnknownOutput() {
        #expect(Runner.runnerPlatform(unameOutput: "") == nil)
        #expect(Runner.runnerPlatform(unameOutput: "Darwin\n") == nil)
        #expect(Runner.runnerPlatform(unameOutput: "FreeBSD\namd64\n") == nil)
    }
}
