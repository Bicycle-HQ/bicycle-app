import Base
import Foundation

// The text lives in `_layers/example-writer.md`; Swift fills the limits and picks the sections.
// The writer gets no voice reply, so it can start alongside the voice.

extension CollaborationPrompt {
    static let exampleWriterFile = "example-writer"

    /// Split at `<!-- name -->` lines: the body before the first marker under "".
    static func exampleWriterSections(_ text: String) -> [String: String] {
        var sections: [String: String] = [:]
        var name = ""
        var lines: [String] = []
        func close() { sections[name] = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("<!--"), trimmed.hasSuffix("-->") {
                close()
                name = trimmed.dropFirst(4).dropLast(3).trimmingCharacters(in: .whitespaces)
                lines = []
            } else {
                lines.append(line)
            }
        }
        close()
        return sections
    }

    public static func examplePrimitivesSystem(_ explanation: Decide.Explanation) -> String {
        guard let file = PresentationSkill.sharedFile(exampleWriterFile) else {
            Trace.line("example writer: no _layers/\(exampleWriterFile).md in the skill packs")
            return ""
        }
        let sections = exampleWriterSections(file)
        func section(_ name: String) -> String { sections[name] ?? "" }
        var text = section("")
            .replacingOccurrences(of: "{max_things}", with: "\(ExampleForm.maxThingsPerState)")
            .replacingOccurrences(of: "{max_focus}", with: "\(ExampleForm.maxFocus)")
        text += "\n" + section(explanation.forced ? "forced" : "not-forced")
        if wantsCode(explanation) { text += "\n" + section("code") }
        // Each step and check once, a link back per repeat, one labelled link per answer, so retries are not drawn as a straight path.
        if explanation.main == .flowchart, !section("flowchart").isEmpty {
            text += "\n\n" + section("flowchart")
        }
        let lines = explanation.instructions
        if !lines.isEmpty { text += "\n\n" + section("walk") + "\n" + lines }
        return text
    }
}
