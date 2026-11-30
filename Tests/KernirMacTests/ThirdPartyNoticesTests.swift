import Foundation
import Testing
@testable import Kernir

/// THIRD_PARTY_NOTICES.md's Sparkle section is for the GitHub build only: the App Store apps (Mac
/// About, iOS Acknowledgements) show the notices without it (ThirdPartyNotices.withoutSparkle).
/// Also run without the app host by a shared-code test harness.
@Suite struct ThirdPartyNoticesTests {
    /// The repository's THIRD_PARTY_NOTICES.md (next to Fixtures/, KERNIR_FIXTURES in the harness),
    /// else the copy in the host app's bundle (a sandboxed hosted run can't reach the repository).
    static var noticesURL: URL? {
        let candidates = [
            Fixture.root.deletingLastPathComponent().appendingPathComponent("THIRD_PARTY_NOTICES.md"),
            Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    @Test func realNoticesLoseOnlyTheSparkleSection() throws {
        let url = try #require(Self.noticesURL, "THIRD_PARTY_NOTICES.md not found")
        let notices = try String(contentsOf: url, encoding: .utf8)
        try #require(notices.contains(ThirdPartyNotices.sparkleHeading + "\n"))
        let stripped = ThirdPartyNotices.withoutSparkle(notices)
        #expect(!stripped.contains("Sparkle"))
        #expect(!stripped.contains("Andy Matuschak"))
        // Every other section stays, with its license text whole.
        for heading in ["# Third-party notices", "## libarchive", "## zstd", "## xz liblzma", "## System libraries"] {
            #expect(stripped.contains(heading + "\n"), "\(heading)")
        }
        #expect(stripped.components(separatedBy: "```\n").count == notices.components(separatedBy: "```\n").count - 2)
        // Nothing but the section's lines went: the rest is the original, in order.
        let start = try #require(notices.range(of: ThirdPartyNotices.sparkleHeading + "\n"))
        let next = try #require(notices.range(of: "\n## ", range: start.upperBound..<notices.endIndex))
        #expect(stripped == String(notices[..<start.lowerBound]) + String(notices[notices.index(after: next.lowerBound)...]))
    }

    @Test func removesOnlyThatSection() {
        let text = "# T\n\n## A\n\na\n\n## Sparkle (GitHub build only)\n\ns\n```\nlicense\n```\n\n## B\n\nb\n"
        #expect(ThirdPartyNotices.withoutSparkle(text) == "# T\n\n## A\n\na\n\n## B\n\nb\n")
        #expect(ThirdPartyNotices.withoutSection("## Missing", in: text) == text)
    }

    @Test func removesTheFirstSection() {
        let text = "## Sparkle (GitHub build only)\n\ns\n\n## B\n\nb\n"
        #expect(ThirdPartyNotices.withoutSparkle(text) == "## B\n\nb\n")
    }

    @Test func removesTheLastSection() {
        #expect(ThirdPartyNotices.withoutSparkle("## A\n\na\n\n## Sparkle (GitHub build only)\n\ns\n```\nl\n```\n")
            == "## A\n\na\n\n")
        #expect(ThirdPartyNotices.withoutSparkle("## A\n\na\n\n## Sparkle (GitHub build only)") == "## A\n\na\n\n")
    }

    /// A "## " line inside a license's code fence is license text, not the next section.
    @Test func headingLikeLinesInAFenceDontEndTheSection() {
        let text = "## A\n\na\n\n## Sparkle (GitHub build only)\n\n```\n## not a heading\nx\n```\n\n## B\n\nb\n"
        #expect(ThirdPartyNotices.withoutSparkle(text) == "## A\n\na\n\n## B\n\nb\n")
    }

    /// A ~~~ fence is a fence too, and only its own kind of line closes it: a ``` line inside is text.
    @Test func tildeFencesHideHeadingLikeLines() {
        let text = "## A\n\n## Sparkle (GitHub build only)\n\n~~~\n```\n## not a heading\n~~~\n\n## B\n\nb\n"
        #expect(ThirdPartyNotices.withoutSparkle(text) == "## A\n\n## B\n\nb\n")
        let backticks = "## Sparkle (GitHub build only)\n\n```\n~~~\n## not a heading\n```\n\n## B\n"
        #expect(ThirdPartyNotices.withoutSparkle(backticks) == "## B\n")
    }

    /// The section ends at the next heading of its level or higher ("# " too), not at a subheading.
    @Test func endsAtAHeadingOfTheSameLevelOrHigher() {
        let top = "## A\n\n## Sparkle (GitHub build only)\n\n### Its license\n\ns\n\n# Other\n\no\n"
        #expect(ThirdPartyNotices.withoutSparkle(top) == "## A\n\n# Other\n\no\n")
        let bare = "## Sparkle (GitHub build only)\n\ns\n##\n\nb\n"
        #expect(ThirdPartyNotices.withoutSparkle(bare) == "##\n\nb\n")
        let hashtag = "## Sparkle (GitHub build only)\n\n#hashtag\n##nospace\n\n## B\n"
        #expect(ThirdPartyNotices.withoutSparkle(hashtag) == "## B\n")
    }

    /// A file saved with CRLF (or CR) line endings loses the section too; the result has LF endings.
    @Test func handlesCRLFLineEndings() {
        let text = "# T\n\n## A\n\na\n\n## Sparkle (GitHub build only)\n\ns\n```\n## x\n```\n\n## B\n\nb\n"
        let expected = "# T\n\n## A\n\na\n\n## B\n\nb\n"
        #expect(ThirdPartyNotices.withoutSparkle(text.replacingOccurrences(of: "\n", with: "\r\n")) == expected)
        #expect(ThirdPartyNotices.withoutSparkle(text.replacingOccurrences(of: "\n", with: "\r")) == expected)
        let last = "## A\r\n\r\n## Sparkle (GitHub build only)\r\n\r\ns\r\n"
        #expect(ThirdPartyNotices.withoutSparkle(last) == "## A\n\n")
    }

    /// A heading line with trailing spaces or a tab is still Sparkle's heading: whitespace an editor
    /// leaves after it can't put Sparkle's notice in the App Store apps.
    @Test func trailingWhitespaceAfterTheHeadingStillMatches() {
        for tail in [" ", "  ", "\t", " \t "] {
            let text = "## A\n\na\n\n## Sparkle (GitHub build only)\(tail)\n\ns\n\n## B\n\nb\n"
            #expect(ThirdPartyNotices.withoutSparkle(text) == "## A\n\na\n\n## B\n\nb\n", "\(tail.debugDescription)")
            let crlf = text.replacingOccurrences(of: "\n", with: "\r\n")
            #expect(ThirdPartyNotices.withoutSparkle(crlf) == "## A\n\na\n\n## B\n\nb\n", "\(tail.debugDescription)")
        }
        // Other words after it still make it a different heading.
        let other = "## A\n\n## Sparkle (GitHub build only) extra\n\ns\n"
        #expect(ThirdPartyNotices.withoutSparkle(other) == other)
    }

    /// Only the heading line itself starts the section: a mention in prose doesn't.
    @Test func aMentionInProseIsNotTheHeading() {
        let text = "## A\n\nSee ## Sparkle (GitHub build only) below.\n"
        #expect(ThirdPartyNotices.withoutSparkle(text) == text)
    }
}
