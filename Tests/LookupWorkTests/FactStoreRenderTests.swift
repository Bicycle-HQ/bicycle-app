import Foundation
import Testing

@testable import KnowledgeBase

/// `FactStoreRenderer` shipped with no tests at all. AC8's byte-prefix
/// guarantee — that the metadata half (`metadata(_:)`) can be trusted to be
/// exactly the leading bytes of the full render (`render(_:)`), with
/// nothing from the volatile summaries half ever interleaved into it — is
/// the property every other fact-store promise about a "cacheable prompt
/// prefix" rests on. This is the only test that checks it directly, against
/// the real renderer rather than an assumption about how `render(_:)`
/// happens to be implemented.
struct FactStoreRenderTests {

    /// A document whose metadata half and summaries half are BOTH
    /// non-empty and each carry their own distinct sentinel, so a bug that
    /// interleaves the two halves (a heading or a count folded in between
    /// them) is caught rather than masked by an empty half making the
    /// check vacuous.
    static func documentWithBothHalvesPopulated() -> FactStoreDocument {
        let metadata = MetadataBlock(
            productIntent: "METADATA-SENTINEL-c9a1: a fixture project used only by FactStoreRenderTests.",
            architecture: [
                Entry(id: "arch-1", text: "single CanvasCore library target", source: "Package.swift", addedAt: "2026-01-01T00:00:00Z"),
            ],
            keyDecisions: [
                Entry(id: "dec-1", text: "METADATA-SENTINEL-c9a1 also appears here, at the tail of the metadata half", source: "inferred", addedAt: "2026-01-01T00:00:00Z"),
            ],
            invariants: [],
            openQuestions: []
        )
        let summaries = [
            Summary(turnID: "t2", at: "2026-01-02T00:00:00Z", kind: .dispatched, text: "SUMMARY-SENTINEL-77fe: the newer turn, first in stored (newest-first) order"),
            Summary(turnID: "t1", at: "2026-01-01T12:00:00Z", kind: .typed, text: "an older turn carrying no sentinel of its own"),
        ]
        return FactStoreDocument(
            sessionID: "render-tests-session",
            repoPath: "/tmp/render-tests-repo",
            metadata: metadata,
            summaries: summaries,
            metadataOrigin: .cache
        )
    }

    /// VOI-221 removed the fact seed, so nothing extracts project metadata
    /// any more. A document still pending (a board whose first knowledge
    /// base failed, or a legacy board) says what is true now.
    @Test("a pending document says there is no project summary yet, not that metadata awaits extraction")
    func pendingLineNamesTheKnowledgeBase() {
        let doc = FactStoreDocument(
            sessionID: "render-tests-pending",
            repoPath: "/tmp/render-tests-repo",
            metadata: MetadataBlock(productIntent: "", architecture: [], keyDecisions: [], invariants: [],
                                    openQuestions: []),
            summaries: [],
            metadataOrigin: .pending
        )
        #expect(FactStoreRenderer.metadata(doc)
                == "# PROJECT\n(no project summary yet; the knowledge base is still being built or could not be written)\n\n")
    }

    @Test("the rendered metadata half is a strict byte prefix of the full render, with nothing volatile interleaved")
    func renderedMetadataIsAStrictBytePrefixOfTheFullRender() {
        let doc = Self.documentWithBothHalvesPopulated()

        let fullText = FactStoreRenderer.render(doc)
        let metadataText = FactStoreRenderer.metadata(doc)
        let summariesText = FactStoreRenderer.summaries(doc)

        #expect(!metadataText.isEmpty, "precondition: the metadata half must be non-empty for this check to mean anything")
        #expect(!summariesText.isEmpty, "precondition: the summaries half must be non-empty for this check to mean anything")

        // AC8's actual guarantee: the full render's BYTES must start with
        // exactly the metadata half's bytes.
        let fullBytes = Data(fullText.utf8)
        let metadataBytes = Data(metadataText.utf8)
        #expect(fullBytes.starts(with: metadataBytes),
               "render(_:) must begin with exactly metadata(_:)'s bytes — that is the entire cacheable-prefix guarantee")

        // Restated directly against the documented reduction, independent
        // of the byte-prefix check above: render(_:) must be exactly
        // metadata(_:) concatenated with summaries(_:), with no separator,
        // heading, or count of its own injected in between.
        #expect(fullText == metadataText + summariesText,
               "render(_:) must be exactly metadata(_:) + summaries(_:), nothing else")

        // A second, independent check that does not rely on the two halves
        // being called in isolation: inside the COMBINED render, the LAST
        // occurrence of a metadata sentinel must land strictly before the
        // FIRST occurrence of a summary sentinel. This would catch an
        // implementation that emitted a heading or a summary count between
        // the two halves even if that stray text happened to land inside
        // whatever `metadata(_:)` itself returns.
        guard let lastMetadataSentinelRange = fullText.range(of: "METADATA-SENTINEL-c9a1", options: .backwards) else {
            Issue.record("the metadata sentinel did not appear anywhere in the full render")
            return
        }
        guard let firstSummarySentinelRange = fullText.range(of: "SUMMARY-SENTINEL-77fe") else {
            Issue.record("the summary sentinel did not appear anywhere in the full render")
            return
        }
        #expect(lastMetadataSentinelRange.upperBound <= firstSummarySentinelRange.lowerBound,
               "no summary content may appear before the metadata half has fully ended")
    }
}
