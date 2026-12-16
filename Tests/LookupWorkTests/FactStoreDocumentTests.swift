import Foundation
import Testing
@testable import KnowledgeBase

/// `FactStoreDocument.swift` shipped with zero tests. This covers AC11:
/// per-entry character caps, the `shortened` flag `FactStoreDocument.capped`
/// hands back, and that `keyDecisionEntry` -- the field retirement records
/// accumulate in -- is deliberately the tightest of the metadata caps.
struct FactStoreDocumentTests {

    /// One 100,000-character summary alongside five ordinary ones: all five
    /// ordinary entries must survive with their exact original text, and the
    /// oversized one must be present -- not dropped -- capped to
    /// `Caps.summaryEntry` and flagged `shortened == true`. An implementation
    /// that drops the oversized entry fails presence; one that caps without
    /// setting the flag fails the flag assertion.
    @Test("one oversized entry is capped and flagged while others survive")
    func oneOversizedEntryIsCappedAndFlaggedWhileOthersSurvive() {
        let ordinaryTexts = (1...5).map { "ordinary summary #\($0): a perfectly normal length turn account." }

        var summaries: [Summary] = []
        for (index, text) in ordinaryTexts.enumerated() {
            let (cappedText, shortened) = FactStoreDocument.capped(text, to: FactStoreDocument.Caps.summaryEntry)
            summaries.append(
                Summary(turnID: "ordinary-\(index)", at: "2024-01-01T00:00:00Z", kind: .typed, text: cappedText, shortened: shortened)
            )
        }

        let oversizedRaw = String(repeating: "z", count: 100_000)
        let (oversizedCapped, oversizedShortened) = FactStoreDocument.capped(oversizedRaw, to: FactStoreDocument.Caps.summaryEntry)
        summaries.append(
            Summary(turnID: "oversized", at: "2024-01-01T00:00:01Z", kind: .typed, text: oversizedCapped, shortened: oversizedShortened)
        )

        let doc = FactStoreDocument(sessionID: "s1", repoPath: "/repo", summaries: summaries)

        // All five ordinary entries survive with their EXACT original text,
        // untouched and unflagged.
        for index in 0..<5 {
            #expect(doc.summaries[index].text == ordinaryTexts[index], "ordinary entry \(index) was altered by capping")
            #expect(doc.summaries[index].shortened == false, "ordinary entry \(index) was wrongly flagged shortened")
        }

        // The oversized entry is PRESENT (not dropped), capped, and flagged.
        guard let oversizedEntry = doc.summaries.first(where: { $0.turnID == "oversized" }) else {
            Issue.record("the oversized entry was dropped entirely rather than capped")
            return
        }
        #expect(oversizedEntry.text.count <= FactStoreDocument.Caps.summaryEntry, "the oversized entry was not capped to Caps.summaryEntry")
        #expect(oversizedEntry.shortened == true, "the oversized entry must be flagged shortened")

        // Separately: keyDecisionEntry must be the TIGHTEST metadata cap --
        // reordering the cap constants fails this on its own, independent
        // of everything above.
        let otherMetadataCaps = [
            FactStoreDocument.Caps.invariantEntry,
            FactStoreDocument.Caps.openQuestionEntry,
            FactStoreDocument.Caps.architectureEntry,
            FactStoreDocument.Caps.productIntent
        ]
        #expect(
            FactStoreDocument.Caps.keyDecisionEntry < otherMetadataCaps.min()!,
            "Caps.keyDecisionEntry must be the tightest of the metadata caps"
        )
    }
}
