import Foundation
import Testing

// Enforces DESIGN.md by reading the view sources as TEXT.
//
// A `CanvasCore` test target cannot import `CanvasMac` — it is an executable
// target, and
// executables cannot be imported by test targets at all. That looked like a
// reason these rules could not be tested. It is not: every rule here is a
// property of source text ("no view spells .orange"), not of runtime behaviour,
// so scanning the files is the correct instrument rather than a substitute for
// a better one.
//
// The allowlist is the design of it, not a concession. It ships POPULATED, with
// every not-yet-migrated view in it, which is what lets the lint land before the
// migration finishes instead of after. It shrinks as screens migrate, so it
// reads as a debt list. A rule with no escape hatch gets the whole test disabled
// the first time it is inconvenient — so every entry carries a reason, and an
// entry without one fails.

private enum Lint {
    /// The repo root, four levels up from this file.
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // CanvasIslandTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo root

    static var viewsDirectory: URL {
        repoRoot.appendingPathComponent("Sources/CanvasMac/Views", isDirectory: true)
    }

    static var tokensFile: URL {
        repoRoot.appendingPathComponent("Sources/CanvasMac/Design/Tokens.swift")
    }

    static var allowlistFile: URL {
        repoRoot.appendingPathComponent("Tests/CanvasIslandTests/design-lint-allow.txt")
    }

    struct Violation: CustomStringConvertible, Hashable {
        let file: String
        let line: Int
        let rule: String
        let text: String

        var key: String { "\(file):\(line)" }
        var description: String { "\(file):\(line)  [\(rule)]  \(text.trimmingCharacters(in: .whitespaces))" }
    }

    /// The spacing scale, parsed from `Tokens.swift` rather than duplicated.
    ///
    /// Duplicating it would create exactly the two-sources-that-can-disagree
    /// problem the tokens exist to remove.
    static func spacingScale() throws -> Set<Double> {
        let source = try String(contentsOf: tokensFile, encoding: .utf8)
        guard let start = source.range(of: "enum Space {"),
              let end = source.range(of: "\n}", range: start.upperBound..<source.endIndex)
        else { return [] }

        var values: Set<Double> = []
        for line in source[start.upperBound..<end.lowerBound].split(separator: "\n") {
            // Tokens.swift declares the scale as CGFloat; Double is accepted too.
            guard line.contains("static let"), line.contains("CGFloat") || line.contains("Double") else { continue }
            guard let equals = line.lastIndex(of: "=") else { continue }
            let literal = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let value = Double(literal) { values.insert(value) }
        }
        return values
    }

    static func viewFiles() throws -> [URL] {
        try FileManager.default
            .contentsOfDirectory(at: viewsDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// `file:line` keys that are exempt, and the reason each gives.
    static func allowlist() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: allowlistFile.path) else { return [:] }
        let source = try String(contentsOf: allowlistFile, encoding: .utf8)
        var entries: [String: String] = [:]
        for raw in source.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            let key = String(parts[0])
            let reason = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            entries[key] = reason
        }
        return entries
    }

    // `\b` after each name: without it `.white` matches inside `.whitespaces`
    // and `.red` inside `.redacted`. Found the first time a view used
    // `trimmingCharacters(in: .whitespaces)`.
    static let rawRoleColours = ["\\.orange\\b", "\\.green\\b", "\\.red\\b", "\\.yellow\\b", "\\.white\\b"]
    static let bareFonts = [
        "\\.font\\(\\.caption2", "\\.font\\(\\.caption", "\\.font\\(\\.callout",
        "\\.font\\(\\.headline", "\\.font\\(\\.body", "\\.font\\(\\.title2",
        "\\.font\\(\\.title3", "\\.font\\(\\.largeTitle",
    ]
    static let spacingSites = [
        "\\.padding\\((-?[0-9.]+)\\)",
        "\\.padding\\(\\.[a-zA-Z]+, (-?[0-9.]+)\\)",
        "spacing: (-?[0-9.]+)",
        "cornerRadius: (-?[0-9.]+)",
    ]

    static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            let group = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
            guard let r = Range(group, in: text) else { return nil }
            return String(text[r])
        }
    }

    static func scan() throws -> [Violation] {
        let scale = try spacingScale()
        var found: [Violation] = []

        for file in try viewFiles() {
            let name = file.lastPathComponent
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)

            for (index, rawLine) in lines.enumerated() {
                let line = String(rawLine)
                let number = index + 1

                for pattern in rawRoleColours where !matches(pattern, in: line).isEmpty {
                    found.append(Violation(file: name, line: number, rule: "raw-colour", text: line))
                }
                for pattern in bareFonts where !matches(pattern, in: line).isEmpty {
                    found.append(Violation(file: name, line: number, rule: "bare-font", text: line))
                }
                for pattern in spacingSites {
                    for value in matches(pattern, in: line) {
                        guard let number0 = Double(value) else { continue }
                        // 0 is always allowed: it means "no spacing", not a
                        // value chosen off the rhythm.
                        guard number0 != 0, !scale.contains(number0) else { continue }
                        found.append(Violation(file: name, line: number, rule: "off-scale-\(value)", text: line))
                    }
                }
            }
        }
        return found
    }
}

@Suite("Design lint")
struct DesignLintTests {

    @Test("the spacing scale is parsed from Tokens.swift, not duplicated here")
    func scaleIsParsed() throws {
        let scale = try Lint.spacingScale()
        #expect(scale == [2, 4, 6, 8, 10, 12, 16, 24],
                "Tokens.swift's Space scale changed, or its shape stopped being parseable: \(scale.sorted())")
    }

    @Test("every allowlist entry gives a reason")
    func allowlistEntriesGiveReasons() throws {
        let entries = try Lint.allowlist()
        let unreasoned = entries.filter { $0.value.isEmpty }.keys.sorted()
        #expect(unreasoned.isEmpty,
                "allowlist entries with no reason (a reason is what stops the list becoming a dumping ground): \(unreasoned)")
    }

    @Test("no view uses a raw role colour, off-scale spacing, or a bare system font")
    func viewsUseTokens() throws {
        let allowed = try Lint.allowlist()
        let violations = try Lint.scan().filter { allowed[$0.key] == nil }
        #expect(violations.isEmpty,
                "\(violations.count) design-lint violations:\n\(violations.map(\.description).joined(separator: "\n"))")
    }

    @Test("the allowlist has no stale entries")
    func allowlistHasNoStaleEntries() throws {
        let allowed = try Lint.allowlist()
        let live = Set(try Lint.scan().map(\.key))
        let stale = allowed.keys.filter { !live.contains($0) }.sorted()
        #expect(stale.isEmpty,
                "allowlist entries that no longer match a violation — the line moved or was fixed, so delete them: \(stale)")
    }
}
