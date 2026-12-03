import Testing
@testable import sand

struct BoundedOutputTests {
    @Test func invalidUTF8ByteKeepsTheRestOfStdout() async throws {
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "printf 'before \\377 after\\nSAND_EXIT=0\\n'"],
            wait: true
        )
        let stdout = try #require(result?.stdout)
        #expect(stdout == "before \u{FFFD} after\nSAND_EXIT=0\n")
    }

    @Test func invalidUTF8ByteKeepsStderr() async throws {
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "printf 'oops \\377' >&2"],
            wait: true
        )
        #expect(result?.stderr == "oops \u{FFFD}")
    }
}
