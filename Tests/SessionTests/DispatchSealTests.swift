import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import Work

// VOI-72's first acceptance line: "each verb is reachable only through
// ConfirmationGate — grep the construction sites and prove it". The seal is
// two `fileprivate`/single-site facts about SOURCE TEXT, so — like the
// design lint — the honest instrument is a scan of the sources, not a
// runtime probe that can only show the paths it thought to exercise.

@Suite("The dispatch seal — one construction site, for every verb")
struct DispatchSealTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources", isDirectory: true)

    private static func swiftFiles() throws -> [URL] {
        var out: [URL] = []
        let e = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = e?.nextObject() as? URL {
            if url.pathExtension == "swift" { out.append(url) }
        }
        return out
    }

    private static func files(containing needle: String) throws -> [String] {
        try swiftFiles().filter { try String(contentsOf: $0, encoding: .utf8).contains(needle) }
            .map { $0.lastPathComponent }.sorted()
    }

    @Test("DispatchFrame is constructed in ConfirmationGate.swift and nowhere else under Sources/")
    func dispatchFrameHasOneConstructionSite() throws {
        // `DispatchFrame(` also appears in its own declaration file as a
        // type name in doc comments; the constructor call is what matters,
        // so the declaration is excluded and everything else must be the gate.
        let sites = try Self.files(containing: "DispatchFrame(brief:").filter { $0 != "Frames.swift" }
        #expect(sites == ["ConfirmationGate.swift"], "construction sites: \(sites)")
    }

    @Test("ConfirmedBrief is minted in DispatchSink.swift and nowhere else")
    func confirmedBriefHasOneMint() throws {
        let sites = try Self.files(containing: "ConfirmedBrief(confirmed:")
        #expect(sites == ["DispatchSink.swift"], "mint sites: \(sites)")
    }

    /// VOI-228: Canvas builds the `send_to_session` input in one place,
    /// `TaskEvent.dispatchInput`, so a field added to a dispatch (the task
    /// proposal) cannot be missing from one of its paths.
    @Test("the send_to_session input is built by TaskEvent.dispatchInput and nowhere else")
    func dispatchInputHasOneBuilder() throws {
        let sites = try Self.files(containing: #""understood": "#)
        #expect(sites == ["TaskEvent+Dispatch.swift"], "builder sites: \(sites)")
    }

    @Test("the gate reads the agent through the one mapping, so no agent can bypass it by being unknown")
    func gateKnowsEveryVerb() throws {
        // An agent the gate could not resolve would be a brief with nowhere
        // to go: no DispatchFrame, no outcome, I3 broken — the exact failure
        // OutcomeGate's header records for the second tool. Since VOI-123 the
        // agent is a FIELD rather than a tool name, and `VoiceTool.verb(in:)`
        // is the one reader of it: it resolves anything unrecognised to the
        // board's own agent rather than to nothing at all.
        let gate = try String(contentsOf: Self.sources.appendingPathComponent("Decide/Processors/ConfirmationGate.swift"), encoding: .utf8)
        #expect(gate.contains("VoiceTool.verb(in:"), "the gate resolves the agent through the one mapping, not a name list")
    }
}
