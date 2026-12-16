import Foundation
import Testing
@testable import Base

@Suite("Document kinds registry")
struct DocumentKindTests {
    @Test("the shipped kinds are brief, note, blog post and tweet, and only brief sends")
    func shipped() {
        #expect(DocumentKinds.shipped.all.map(\.id) == ["brief", "note", "blog_post", "tweet"])
        #expect(DocumentKind.brief.sections == ["Task", "Context", "Done when"])
        #expect(DocumentKind.brief.send == .dispatchToAgent)
        #expect(DocumentKind.note.send == nil)
    }

    @Test("a kind declared only here seeds, lists and labels with no other change")
    func secondKindNeedsNoOtherChange() {
        let memo = DocumentKind(id: "memo", displayName: "Memo", spokenDescription: "a short memo",
                                sections: ["Summary", "Details"],
                                draft: .init(instructions: "Write a memo.", reads: [.conversation]),
                                send: nil, sendLabel: nil)
        let kinds = DocumentKinds([.brief, .note, memo])
        #expect(kinds.kind("memo") == memo)
        #expect(kinds.options.map(\.key) == ["brief", "note", "memo"])
        let doc = EditableDocument.seeded(kind: memo, title: "Release memo")
        #expect(doc.blocks.map(\.markdown) == ["## Summary", "", "## Details", ""])
        #expect(doc.partOptions.map(\.label) == ["Summary: (empty)", "Details: (empty)"])
    }

    @Test("no code outside a kind's own file compares a kind id")
    func noKindIDComparisons() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let pattern = try Regex(#"(kindID|\.id)\s*==\s*"(brief|note)""#)
        var offenders: [String] = []
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
            guard url.pathExtension == "swift", !url.path.contains("/Board/Kinds/") else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(pattern) { offenders.append(url.lastPathComponent) }
        }
        #expect(offenders.isEmpty, "kind-specific checks belong in the kind's declaration: \(offenders)")
    }
}
