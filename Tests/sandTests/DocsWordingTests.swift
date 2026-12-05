import Foundation
import Testing

// A link to a section reads as the thing its heading names, so "as [GitHub App](#github-app) describes" says the App
// describes something. A page title or a file name may be the subject, and a section is named as a section instead.
@Suite struct DocsWordingTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func pages() throws -> [String] {
        let docs = try #require(FileManager.default.subpaths(atPath: root.appendingPathComponent("docs").path))
        return ["README.md"] + docs.filter { $0.hasSuffix(".md") }.sorted().map { "docs/" + $0 }
    }

    static func text(_ page: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(page), encoding: .utf8)
    }

    @Test func noSectionLinkIsTheSubjectOfASentence() throws {
        let titles = Set(try Self.pages().compactMap { try Self.text($0).components(separatedBy: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) } })
        let pattern = /(?:^|\. |, )(?:as |which |that )?(?:[Tt]he )?\[([^\]]+)\]\((?!http)[^)]*#[^)]+\) (?:describes|explains|says|shows?|covers|has|lists|gives|sets up)\b/
        #expect(titles.contains("How sand works"))
        #expect(try Self.pages().contains("docs/notes/sizing-measurements.md"))
        for page in try Self.pages() {
            for line in try Self.text(page).components(separatedBy: "\n") {
                for match in line.matches(of: pattern) where !titles.contains(String(match.1)) && !match.1.contains(".md") && !match.1.hasSuffix(" section") {
                    Issue.record("\(page): \(match.0)")
                }
            }
        }
    }

    @Test func theQuickStartSendsTheReaderToTheGitHubAppSection() throws {
        let readme = try Self.text("README.md")

        #expect(readme.contains("generate a private key. The [GitHub App](#github-app) section has the steps."))
        #expect(!readme.contains("as [GitHub App](#github-app) describes"))
    }
}
