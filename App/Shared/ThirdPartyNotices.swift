import Foundation

/// The bundled THIRD_PARTY_NOTICES.md as each app shows it (Mac About > Acknowledgements, iOS
/// Acknowledgements). Sparkle's section is for the GitHub (Developer ID) Mac build only: the App
/// Store apps, Mac and iOS, don't include Sparkle, so they leave it out (`withoutSparkle`).
enum ThirdPartyNotices {
    /// The heading line of Sparkle's notice.
    static let sparkleHeading = "## Sparkle (GitHub build only)"

    /// `text` without Sparkle's section.
    static func withoutSparkle(_ text: String) -> String {
        withoutSection(sparkleHeading, in: text)
    }

    /// `text` without the section under the line `heading`, up to the next heading of the same
    /// level or higher ("# " or "## " for a "## " heading), or the end. The heading line matches
    /// exactly, but for trailing whitespace (an editor's stray space must not keep the section).
    /// A heading-like line inside a ``` or ~~~ fence is license text, not a heading. CRLF and CR
    /// line endings come back as LF; a text without the heading comes back as it is.
    static func withoutSection(_ heading: String, in text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { withoutTrailingWhitespace($0) == heading }),
              let level = headingLevel(heading) else { return text }
        var fence: (mark: Character, count: Int)?
        var end = lines.endIndex
        for index in (start + 1)..<lines.endIndex {
            let line = lines[index]
            if let open = fence {
                if let close = fenceMark(line), close.mark == open.mark, close.count >= open.count,
                   line.drop(while: { $0 == " " }).drop(while: { $0 == open.mark }).allSatisfy(\.isWhitespace) {
                    fence = nil
                }
            } else if let mark = fenceMark(line) {
                fence = mark
            } else if let other = headingLevel(line), other <= level {
                end = index
                break
            }
        }
        let isLast = end == lines.endIndex
        lines.removeSubrange(start..<end)
        // A last section takes the file's final newline with it: the text before it keeps its own.
        if isLast, start > 0 { lines.append("") }
        return lines.joined(separator: "\n")
    }

    private static func withoutTrailingWhitespace(_ line: String) -> Substring {
        var trimmed = line[...]
        while trimmed.last?.isWhitespace == true { trimmed.removeLast() }
        return trimmed
    }

    /// A Markdown ATX heading's level: up to three spaces, 1-6 "#", then a space or the line's end.
    private static func headingLevel(_ line: String) -> Int? {
        let body = line.drop { $0 == " " }
        guard line.count - body.count <= 3 else { return nil }
        let hashes = body.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = body.dropFirst(hashes)
        return rest.isEmpty || rest.first == " " || rest.first == "\t" ? hashes : nil
    }

    /// A code fence line's mark and length: up to three spaces, then three or more ` or ~.
    private static func fenceMark(_ line: String) -> (mark: Character, count: Int)? {
        let body = line.drop { $0 == " " }
        guard line.count - body.count <= 3, let mark = body.first, mark == "`" || mark == "~" else { return nil }
        let count = body.prefix { $0 == mark }.count
        return count >= 3 ? (mark, count) : nil
    }
}
