import Foundation
import Testing
@testable import KnowledgeBase
@testable import Compose

/// The per-turn dump of what the voice model was actually given.
struct VoiceContextTraceTests {

    /// `stable` is the whole cacheable half — preamble, repository state and the memory, in that order — and
    /// `memory` is the memory's own text inside it, which is what the trace prints as its own section.
    static func assembled(stable: String, volatile: String, memoryVersion: Int? = 3,
                          memory: String? = nil) -> VoiceContext.Assembled {
        var out = VoiceContext.Assembled(
            prompt: stable + volatile, cacheablePrefixLength: stable.count, hasFacts: true)
        out.memoryVersion = memoryVersion
        out.memoryText = memory ?? (memoryVersion == nil ? nil : stable)
        out.memoryCharacters = out.memoryText?.count ?? 0
        return out
    }

    @Test("the headline counts the two halves and both sections are labelled")
    func headlineAndSections() {
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "MEMORY-BODY", volatile: "VOLATILE-BODY"),
            previousPrefixHash: nil)

        #expect(rendered.text.hasPrefix("llm context detail: stable=11 chars volatile=13 chars"))
        #expect(rendered.text.contains("--- preamble and repository state ---"))
        #expect(rendered.text.contains("--- working memory v=3 ---\nMEMORY-BODY"))
        #expect(rendered.text.contains("--- volatile ---\nVOLATILE-BODY"))
    }

    /// A prefix that changed between turns is the whole reason to look at this trace: it means the cache
    /// missed and nothing on the `llm usage:` line would say why.
    @Test("an unchanged prefix and a changed one are named differently")
    func fingerprintComparesWithThePreviousTurn() {
        let first = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "STABLE", volatile: "one"), previousPrefixHash: nil)
        let same = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "STABLE", volatile: "two"),
            previousPrefixHash: first.hash)
        let moved = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "STABLE-PLUS", volatile: "two"),
            previousPrefixHash: first.hash)

        #expect(same.hash == first.hash, "the volatile half must not move the prefix hash")
        #expect(same.text.contains("prefix sha=\(first.hash) (unchanged)"))
        #expect(moved.hash != first.hash)
        #expect(moved.text.contains("prefix sha=\(moved.hash) (CHANGED)"))
    }

    @Test("the fingerprint is twelve hex characters and stable across calls")
    func fingerprintShape() {
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "STABLE", volatile: ""), previousPrefixHash: nil)
        #expect(rendered.hash.count == 12)
        #expect(rendered.hash.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        let again = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "STABLE", volatile: ""), previousPrefixHash: nil)
        #expect(again.hash == rendered.hash)
    }

    /// The first turn has nothing to compare against, and saying "unchanged" there would read as a cache hit
    /// nobody observed.
    @Test("the first turn on a board says so rather than claiming unchanged")
    func firstTurnHasNoComparison() {
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "STABLE", volatile: ""), previousPrefixHash: nil)
        #expect(rendered.text.contains("(first turn)"))
        #expect(!rendered.text.contains("unchanged"))
    }

    /// A whole context is tens of thousands of characters.
    @Test("each section is capped and reports what it cut")
    func sectionsAreTruncated() {
        let long = String(repeating: "x", count: VoiceContextTrace.sectionCap + 250)
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: long, volatile: long), previousPrefixHash: nil)

        #expect(rendered.text.contains("… (+250 chars)"))
        #expect(!rendered.text.contains(long))
        // Both halves, each cut to the cap, plus the headers and the two truncation notes — nowhere near the
        // uncapped size.
        #expect(rendered.text.count < 2 * VoiceContextTrace.sectionCap + 500)
        // The counts describe what was ASSEMBLED, not what survived the cap.
        #expect(rendered.text.contains("stable=\(long.count) chars volatile=\(long.count) chars"))
    }

    /// The pre- layout, and a board whose memory has never been saved.
    @Test("a turn with no working memory and no volatile half still renders")
    func emptyMemoryAndVolatile() {
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "", volatile: "", memoryVersion: nil),
            previousPrefixHash: nil)

        #expect(rendered.text.contains("stable=0 chars volatile=0 chars"))
        #expect(rendered.text.contains("--- working memory none ---"))
        #expect(rendered.text.contains("--- volatile ---"))
        #expect(!rendered.text.contains("v=nil"))
        #expect(rendered.hash.count == 12, "an empty prefix still has a fingerprint")
    }

    /// The bug this section exists to fix: the preamble alone is longer than the cap, so a single capped dump
    /// of the stable half showed three paragraphs of preamble and cut away the memory — the one part of the
    /// prompt this trace is read to judge.
    @Test("the memory is shown even when the preamble alone exceeds the cap")
    func memorySurvivesALongPreamble() {
        let preamble = String(repeating: "p", count: VoiceContextTrace.sectionCap + 4_000)
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: preamble + "MEMORY-BODY", volatile: "V", memory: "MEMORY-BODY"),
            previousPrefixHash: nil)

        #expect(rendered.text.contains("--- working memory v=3 ---\nMEMORY-BODY"))
        #expect(rendered.text.contains("--- preamble and repository state ---\nppp"))
        #expect(rendered.text.contains("… (+4000 chars)"), "the preamble is still capped")
    }

    /// The memory's own section is capped too — a long memory would bury every other trace line just as the
    /// whole prefix did.
    @Test("a memory longer than the cap is cut and says how much it dropped")
    func memorySectionIsCapped() {
        let memory = String(repeating: "m", count: VoiceContextTrace.sectionCap + 70)
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: memory, volatile: "", memory: memory),
            previousPrefixHash: nil)
        #expect(rendered.text.contains("… (+70 chars)"))
        #expect(!rendered.text.contains(memory))
    }

    /// A turn with no memory says so where the memory would have been, rather than leaving the reader to
    /// guess whether it was cut.
    @Test("a turn with no working memory prints none for its section body")
    func noMemorySection() {
        let rendered = VoiceContextTrace.render(
            assembled: Self.assembled(stable: "PREAMBLE", volatile: "", memoryVersion: nil),
            previousPrefixHash: nil)
        #expect(rendered.text.contains("--- working memory none ---\nnone"))
        #expect(rendered.text.contains("--- preamble and repository state ---\nPREAMBLE"))
    }
}
