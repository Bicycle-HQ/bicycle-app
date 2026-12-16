import Foundation
import Testing
@testable import Base
@testable import Decide

// VOI-55: compile-time assertions that the comprehension seams are usable.
//
// Each fake below conforms to one of the new protocols and is exercised
// through it — so if a protocol's shape changes (a parameter, a throws, an
// associated value), this FILE fails to build, which is the point. These
// tests deliberately do NOT assert what the shipped stubs return: the stubs
// are placeholders, and pinning their values would be testing theatre.

private struct FakeEvidenceReader: EvidenceReading {
    func gather(for anchor: EvidenceBundle.Anchor) async throws -> EvidenceBundle {
        EvidenceBundle(anchor: anchor,
                       what: ["renamed the seam"],
                       how: "one commit",
                       why: [Deliberation(decision: "kept the old name public",
                                          rejected: ["hard break"],
                                          constraint: "downstream callers")],
                       verified: ["build"],
                       notVerified: ["UI"])
    }
}

private struct FakeBriefComposer: BriefComposing {
    func compose(from bundle: EvidenceBundle) async throws -> BriefDocument {
        BriefDocument(title: "Fake brief", blocks: [
            .prose(bundle.what.joined(separator: "; ")),
            .code(language: "swift", text: "let x = 1"),
            .callout(kind: .verified, text: bundle.verified.joined(separator: "; ")),
            .callout(kind: .notVerified, text: bundle.notVerified.joined(separator: "; ")),
            .callout(kind: .risk, text: "none"),
            .question(id: "q1", stem: "why?", options: ["a", "b"]),
        ])
    }
}

private struct FakeRouter: RenderRouting {
    func channel(for gap: String, session: String) async -> Channel {
        gap.isEmpty ? .none : .canvas
    }
}

// `StubRenderRouter` is gone — VOI-53 shipped `GatedGapRouter`, which is
// exercised through the seam below alongside the fake. What it ANSWERS is
// pinned in `ComprehensionCheckTests`; what matters here is the same thing
// this file has always been for: that the shipped conformer still satisfies
// the protocol, so a change to the seam's shape fails to build.

@Suite struct ComprehensionSeamsTests {

    @Test func seamsAreUsableThroughTheirProtocols() async throws {
        // Held AS the protocol types, so the exercise below goes through the
        // seam, not the concrete fake.
        let reader: any EvidenceReading = FakeEvidenceReader()
        let composer: any BriefComposing = FakeBriefComposer()
        let router: any RenderRouting = FakeRouter()
        let shippedRouter: any RenderRouting = GatedGapRouter(trace: { _ in })

        let bundle = try await reader.gather(for: .session("abc"))
        #expect(bundle.anchor == .session("abc"))
        // All four anchor kinds must stay constructible — `topic` included,
        // since a topic with no repo footprint is a first-class subject.
        _ = try await reader.gather(for: .ticket("VOI-55"))
        _ = try await reader.gather(for: .pullRequest("https://example.com/pr/1"))
        _ = try await reader.gather(for: .topic("Swift actor reentrancy"))

        let brief = try await composer.compose(from: bundle)
        #expect(!brief.blocks.isEmpty)

        _ = await router.channel(for: "seams", session: "abc")
        // Held AS the protocol, for the same reason the other three are: the
        // router Canvas actually ships has to keep fitting the seam.
        #expect(await shippedRouter.channel(for: "merge", session: "abc") == .voice)
        #expect(await shippedRouter.channel(for: "seams", session: "abc") == Channel.none)
    }

    @Test func everyComprehensionSignalRoundTripsThroughCodable() throws {
        // A signal rides on a canvas event, and that event log is durable by
        // design — a signal that cannot survive encode/decode cannot be
        // recorded. Every case is exercised because a Codable enum with
        // associated values breaks per-case, not all at once.
        let signals: [ComprehensionSignal] = [
            .askedAbout(location: "block:q1"),
            .chose(option: "share one TTL constant", because: "no migration window this quarter"),
            .chose(option: "leave them separate", because: nil),
            .answered(correctly: true),
            .corrected(what: "the middleware order in the diagram"),
        ]
        for signal in signals {
            let decoded = try JSONDecoder().decode(
                ComprehensionSignal.self,
                from: JSONEncoder().encode(signal))
            #expect(decoded == signal)
        }
    }

}
