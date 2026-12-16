import Foundation
import Testing
@testable import KnowledgeBase
@testable import Stage

// VOI-87 S5 — `IslandHostModel`, the WebKit-free lifecycle state machine
// behind every web island (Excalidraw now, OpenUI in M6).
//
// Everything here drives the model through its injected seams — the
// send-to-page closure and the change sink — never through a real WKWebView.
// The wire shapes are the real ones: the readiness test decodes the page's
// actual `{"type":"ready","v":1}` JSON (what `main.jsx` posts, commit
// 59803be) through `IslandInbound`, which has no `.ready` case yet and so
// yields `.unknown(type: "ready")` — the model must recognise that, because
// that IS what arrives in production today.

// MARK: - Recorders

/// Collects every outbound message the model hands to the page transport.
@MainActor
private final class SentLog {
    var messages: [IslandOutbound] = []
}

/// Collects every change batch the model forwards to its sink.
@MainActor
private final class ChangeLog {
    var batches: [(elements: [IslandElement], appStateVersion: Int?)] = []
}

@MainActor
private func makeModel(
    sent: SentLog,
    changes: ChangeLog = ChangeLog()
) -> IslandHostModel {
    IslandHostModel(
        sendToPage: { sent.messages.append($0) },
        changeSink: { batch in
            changes.batches.append((batch.elements, batch.appStateVersion))
        }
    )
}

/// The page's literal ready message (posted by `main.jsx` the moment
/// Excalidraw hands over its imperative API ref — commit 59803be), decoded
/// through the real codec so the test exercises the actual wire path.
private func decodedReadyMessage() throws -> IslandInbound {
    try JSONDecoder().decode(IslandInbound.self, from: Data(#"{"type":"ready","v":1}"#.utf8))
}

// MARK: - Lifecycle

@Suite("IslandHostModel")
@MainActor
struct IslandHostModelTests {

    @Test("the happy path walks unloaded → loading → mounted → ready → snapshotted")
    func happyPathStateWalk() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        #expect(model.state == .unloaded)

        model.beginLoad()
        #expect(model.state == .loading)

        model.handleLoadFinished()
        #expect(model.state == .mounted)

        try model.handle(inbound: decodedReadyMessage())
        #expect(model.state == .ready)

        model.requestSnapshot(requestID: "walk-1") { _ in }
        model.handle(inbound: .snapshot(requestID: "walk-1", dataURL: "data:image/png;base64,AAAA"))
        #expect(model.state == .snapshotted)
        #expect(model.lastSnapshotDataURL == "data:image/png;base64,AAAA")
    }

    @Test("a load error lands in failed(reason:) and later sends keep queueing, undelivered")
    func loadErrorEntersFailed() {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()
        model.handleLoadFailed(reason: "WebKit process crashed")
        #expect(model.state == .failed(reason: "WebKit process crashed"))

        model.send(.updateScene(elementsJSON: "[]"))
        #expect(sent.messages.isEmpty)
    }

    // MARK: - Outbound queue

    @Test("sends before ready buffer; ready flushes them FIFO; later sends go straight through")
    func queueUntilReadyFlushOrder() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()

        model.send(.updateScene(elementsJSON: #"[{"first":1}]"#))
        model.send(.setTheme(dark: true))
        model.send(.updateScene(elementsJSON: #"[{"second":2}]"#))
        #expect(sent.messages.isEmpty, "nothing may reach the page before ready (probe F3)")

        model.handleLoadFinished()
        #expect(sent.messages.isEmpty, "didFinish is not readiness (probe F3)")

        try model.handle(inbound: decodedReadyMessage())
        #expect(sent.messages == [
            .updateScene(elementsJSON: #"[{"first":1}]"#),
            .setTheme(dark: true),
            .updateScene(elementsJSON: #"[{"second":2}]"#),
        ])

        model.send(.updateScene(elementsJSON: #"[{"third":3}]"#))
        #expect(sent.messages.count == 4)
        #expect(sent.messages.last == .updateScene(elementsJSON: #"[{"third":3}]"#))
    }

    @Test("onReady fires once per ready transition, after the flush, and again after a reset")
    func onReadyFiresOnEveryReadyTransitionAfterTheFlush() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        // Recorded as a marker in the same log, so the ORDER of the flush and
        // the hook is asserted, not just the count: the hook's push must land
        // last, or a stale queued scene would overwrite the fresh one.
        var readyCount = 0
        model.onReady = {
            readyCount += 1
            sent.messages.append(.setTheme(dark: false))
        }

        model.beginLoad()
        model.send(.updateScene(elementsJSON: #"[{"queued":1}]"#))
        model.handleLoadFinished()
        #expect(readyCount == 0)

        try model.handle(inbound: decodedReadyMessage())
        #expect(readyCount == 1)
        #expect(sent.messages == [
            .updateScene(elementsJSON: #"[{"queued":1}]"#),
            .setTheme(dark: false),
        ])

        // A straggling repeat of ready on the same page is not a transition.
        try model.handle(inbound: decodedReadyMessage())
        #expect(readyCount == 1)

        // Going cold and remounting IS a transition — the hook fires again,
        // which is the only thing that can redraw a page whose queue is empty.
        model.reset()
        model.beginLoad()
        model.handleLoadFinished()
        try model.handle(inbound: decodedReadyMessage())
        #expect(readyCount == 2)
    }

    // MARK: - Readiness via .unknown("ready")

    @Test("the page's ready message arrives as unknown(type: \"ready\") and still transitions state")
    func readyArrivesAsUnknownType() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()
        model.handleLoadFinished()

        let inbound = try decodedReadyMessage()
        guard case .unknown(let type, _) = inbound else {
            Issue.record("precondition: IslandInbound grew a typed .ready case — move this test to it")
            return
        }
        #expect(type == "ready")

        try model.handle(inbound: inbound)
        #expect(model.state == .ready)
    }

    @Test("an unknown message that is not ready changes nothing")
    func unrelatedUnknownIsIgnored() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()
        model.handleLoadFinished()

        let inbound = try JSONDecoder().decode(
            IslandInbound.self,
            from: Data(#"{"type":"telemetry","v":1}"#.utf8)
        )
        try model.handle(inbound: inbound)
        #expect(model.state == .mounted)
        #expect(sent.messages.isEmpty)
    }

    // MARK: - Change forwarding

    @Test("a change batch is forwarded to the injected sink, elements and version intact")
    func changeForwardsToSink() throws {
        let sent = SentLog()
        let changes = ChangeLog()
        let model = makeModel(sent: sent, changes: changes)
        model.beginLoad()
        model.handleLoadFinished()
        try model.handle(inbound: decodedReadyMessage())

        let element = IslandElement(
            id: "node-1", type: "rectangle", x: 100, y: 50, width: 200, height: 80,
            customData: ["kind": "note", "author": "model"]
        )
        model.handle(inbound: .change(elements: [element], appStateVersion: 7))

        #expect(changes.batches.count == 1)
        #expect(changes.batches[0].elements == [element])
        #expect(changes.batches[0].appStateVersion == 7)
    }

    // MARK: - Snapshot request/response matching

    @Test("snapshot responses resolve their own request by requestID, not arrival order")
    func snapshotMatchesByRequestID() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()
        model.handleLoadFinished()
        try model.handle(inbound: decodedReadyMessage())

        var resolved: [(id: String, dataURL: String)] = []
        model.requestSnapshot(requestID: "A") { resolved.append((id: "A", dataURL: $0)) }
        model.requestSnapshot(requestID: "B") { resolved.append((id: "B", dataURL: $0)) }
        #expect(sent.messages == [
            .exportSnapshot(requestID: "A"),
            .exportSnapshot(requestID: "B"),
        ])

        model.handle(inbound: .snapshot(requestID: "B", dataURL: "data:image/png;base64,BBBB"))
        #expect(resolved.map(\.id) == ["B"], "B's reply must not resolve A")
        #expect(resolved.first?.dataURL == "data:image/png;base64,BBBB")

        model.handle(inbound: .snapshot(requestID: "A", dataURL: "data:image/png;base64,AAAA"))
        #expect(resolved.map(\.id) == ["B", "A"])
    }

    @Test("a snapshot reply with no requestID resolves the oldest pending request")
    func snapshotWithoutRequestIDResolvesOldest() throws {
        // The page does not thread requestID back yet (see the deviation
        // note in IslandMessageTests) — a nil-ID reply is the current
        // production shape, and FIFO is the only defensible match.
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()
        model.handleLoadFinished()
        try model.handle(inbound: decodedReadyMessage())

        var resolved: [String] = []
        model.requestSnapshot(requestID: "old") { _ in resolved.append("old") }
        model.requestSnapshot(requestID: "new") { _ in resolved.append("new") }

        model.handle(inbound: .snapshot(requestID: nil, dataURL: "data:image/png;base64,CCCC"))
        #expect(resolved == ["old"])
    }

    // MARK: - Live-mount policy

    @Test("shouldMountLive: focused always mounts; unfocused needs zoom ≥ 0.75")
    func shouldMountLiveMatrix() {
        // (zoom, focused) → expected
        let matrix: [(zoom: Double, focused: Bool, live: Bool)] = [
            (0.10, true, true),   // focused wins at any zoom
            (5.00, true, true),
            (0.75, false, true),  // threshold is inclusive
            (2.00, false, true),
            (0.7499, false, false),
            (0.10, false, false),
        ]
        for row in matrix {
            #expect(
                IslandHostModel.shouldMountLive(zoom: row.zoom, focused: row.focused) == row.live,
                "zoom \(row.zoom), focused \(row.focused) should be \(row.live ? "live" : "cold")"
            )
        }
    }

    // MARK: - Detail level (VOI-153 semantic zoom)

    @Test("detailLevel: live above the live threshold, snapshot in the middle band, placard below it")
    func detailLevelMatrix() {
        let matrix: [(zoom: Double, focused: Bool, hasSnapshot: Bool, level: IslandDetailLevel)] = [
            // Focused is live at any zoom, with or without a snapshot.
            (0.10, true, false, .live),
            (0.10, true, true, .live),
            (0.49, true, true, .live),
            // The live threshold is inclusive, and stays where it was.
            (0.75, false, true, .live),
            (0.75, false, false, .live),
            (2.00, false, false, .live),
            // The snapshot band: cold, at or above the placard threshold,
            // with a snapshot to show.
            (0.60, false, true, .snapshot),
            (0.65, false, true, .snapshot),
            (0.74, false, true, .snapshot),
            // No snapshot at any cold zoom reads by name instead.
            (0.50, false, false, .placard),
            (0.60, false, false, .placard),
            (0.74, false, false, .placard),
            // Below the placard threshold the island reads by name even
            // when a snapshot exists — that is the whole point of VOI-153.
            (0.59, false, true, .placard),
            (0.50, false, true, .placard),
            (0.45, false, true, .placard),
            (0.15, false, true, .placard),
            (0.10, false, false, .placard),
        ]
        for row in matrix {
            #expect(
                IslandHostModel.detailLevel(
                    zoom: row.zoom, focused: row.focused, hasSnapshot: row.hasSnapshot
                ) == row.level,
                "zoom \(row.zoom), focused \(row.focused), hasSnapshot \(row.hasSnapshot) should be \(row.level)"
            )
        }
    }

    @Test("the placard threshold is 0.6 and sits below the live threshold")
    func placardThresholdValue() {
        #expect(IslandHostModel.placardZoomThreshold == 0.6)
        #expect(IslandHostModel.placardZoomThreshold < IslandHostModel.liveZoomThreshold)
    }

    @Test("shouldMountLive agrees with detailLevel == .live everywhere")
    func shouldMountLiveAgreesWithDetailLevel() {
        let zooms: [Double] = [0.1, 0.15, 0.25, 0.49, 0.5, 0.6, 0.74, 0.75, 1.0, 4.0]
        for zoom in zooms {
            for focused in [true, false] {
                for hasSnapshot in [true, false] {
                    let live = IslandHostModel.detailLevel(
                        zoom: zoom, focused: focused, hasSnapshot: hasSnapshot
                    ) == .live
                    #expect(
                        IslandHostModel.shouldMountLive(zoom: zoom, focused: focused) == live,
                        "zoom \(zoom), focused \(focused), hasSnapshot \(hasSnapshot)"
                    )
                }
            }
        }
    }

    // MARK: - Reset (going cold)

    @Test("reset returns to unloaded, keeps the snapshot and the outbound queue, drops pending snapshot callbacks")
    func resetKeepsQueueAndSnapshot() throws {
        let sent = SentLog()
        let model = makeModel(sent: sent)
        model.beginLoad()
        model.handleLoadFinished()
        try model.handle(inbound: decodedReadyMessage())
        model.requestSnapshot(requestID: "pre") { _ in }
        model.handle(inbound: .snapshot(requestID: "pre", dataURL: "data:image/png;base64,DDDD"))

        model.reset()
        #expect(model.state == .unloaded)
        #expect(model.lastSnapshotDataURL == "data:image/png;base64,DDDD",
                "the cold view renders from this — reset must not clear it")

        // Sends during the cold spell buffer, and a fresh mount flushes them.
        model.send(.updateScene(elementsJSON: #"[{"cold":1}]"#))
        let before = sent.messages.count
        model.beginLoad()
        model.handleLoadFinished()
        try model.handle(inbound: decodedReadyMessage())
        #expect(sent.messages.count == before + 1)
        #expect(sent.messages.last == .updateScene(elementsJSON: #"[{"cold":1}]"#))
    }
}
