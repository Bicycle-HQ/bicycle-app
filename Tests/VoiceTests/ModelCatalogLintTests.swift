import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Work

// Model ids are written in one file, `Sources/CanvasCore/ModelCatalog.swift`.

enum ModelIDLint {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // VoiceTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo root

    /// The one file allowed to spell a model id.
    static let catalogueFile = "Sources/Base/Settings/ModelCatalog.swift"

    /// Literals exempt from the rule, keyed `file|literal`, each with the reason.
    static let allowlist: [String: String] = [
        "Sources/Work/WorkingMemory/WorkingMemoryModelChoice.swift|\"gpt-sol\"":
            "a stored setting from before the id was corrected; read, never sent",
    ]

    /// A string literal that starts like a model id: `"claude-…"`, `"gpt-…"`, or an OpenAI `o`-series id
    /// (`"o3"`, `"o4-mini"`).
    static let pattern = try! NSRegularExpression(pattern: #""(claude-|gpt-|o[134](-|"))"#)

    struct Violation: CustomStringConvertible, Equatable {
        let file: String
        let line: Int
        let text: String
        let literal: String
        var key: String { "\(file)|\(literal)" }
        var description: String { "\(file):\(line)  \(text.trimmingCharacters(in: .whitespaces))" }
    }

    /// Every line of `source` that spells a model id literal.
    static func violations(in source: String, file: String) -> [Violation] {
        var found: [Violation] = []
        for (index, line) in source.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") { continue }
            let code = line.range(of: " // ").map { String(line[..<$0.lowerBound]) } ?? line
            let range = NSRange(code.startIndex..., in: code)
            guard let match = pattern.firstMatch(in: code, range: range),
                  let start = Range(match.range, in: code) else { continue }
            let rest = code[start.lowerBound...].dropFirst()
            let literal = "\"" + (rest.firstIndex(of: "\"").map { String(rest[..<$0]) } ?? String(rest)) + "\""
            found.append(Violation(file: file, line: index + 1, text: line, literal: literal))
        }
        return found
    }

    static func sourceFiles() -> [String] {
        let sources = repoRoot.appendingPathComponent("Sources", isDirectory: true)
        guard let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) else { return [] }
        var files: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            files.append(String(url.path.dropFirst(repoRoot.path.count + 1)))
        }
        return files.sorted()
    }
}

@Suite("ModelCatalogLint")
struct ModelCatalogLintTests {

    @Test("the scanner flags a model id literal outside the catalogue")
    func scannerFlagsSample() {
        let sample = """
        let a = "claude-haiku-4-5"
        let b = ModelCatalog.Role.boardNamer
        /// Doc comment naming "gpt-5.6-terra" is fine.
        let c = "gpt-5.6-sol" // trailing
        let d = "o3"
        """
        let lines = ModelIDLint.violations(in: sample, file: "X.swift").map(\.line)
        #expect(lines == [1, 4, 5])
    }

    @Test("no source file outside ModelCatalog.swift spells a model id")
    func treeIsClean() throws {
        let files = ModelIDLint.sourceFiles()
        #expect(files.contains(ModelIDLint.catalogueFile))
        var violations: [ModelIDLint.Violation] = []
        for file in files where file != ModelIDLint.catalogueFile {
            let source = try String(contentsOf: ModelIDLint.repoRoot.appendingPathComponent(file), encoding: .utf8)
            violations += ModelIDLint.violations(in: source, file: file)
                .filter { ModelIDLint.allowlist[$0.key] == nil }
        }
        #expect(violations.isEmpty, "model id literals outside ModelCatalog.swift:\n\(violations.map(\.description).joined(separator: "\n"))")
    }

    /// Every id the picker ever wrote still reads as the same choice.
    @Test("stored gpt-sol, gpt-5.6-sol and gpt-6-sol all read as the GPT-Sol choice")
    func storedSolIDs() {
        #expect(WorkingMemoryModelChoice(stored: "gpt-sol") == .gptSol)
        #expect(WorkingMemoryModelChoice(stored: "gpt-5.6-sol") == .gptSol)
        #expect(WorkingMemoryModelChoice(stored: "gpt-6-sol") == .gptSol)
        #expect(WorkingMemoryModelChoice.gptSol.stored == "gpt-6-sol")
        #expect(ModelCatalog.Role.memoryManagerCodex == "gpt-6-sol")
        #expect(ModelCatalog.Role.memoryManagerClaude == "claude-opus-5-5")
    }
}
