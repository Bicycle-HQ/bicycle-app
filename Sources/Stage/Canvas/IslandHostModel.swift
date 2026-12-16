import Foundation
import Base

/// Lifecycle state of a web island. Outbound messages buffer until the page posts `ready`. A live
/// island costs ~65–95 MB of WebKit, so live is earned.
public enum IslandHostState: Equatable, Sendable {
    case unloaded
    case loading
    /// `didFinish` arrived but not `ready`: `updateScene` calls can vanish here, so traffic still buffers.
    case mounted
    case ready
    /// Ready with at least one snapshot resolved: what the cold view renders from.
    case snapshotted
    /// Outbound traffic keeps buffering (a reload can recover it); nothing is delivered.
    case failed(reason: String)
}

public enum IslandDetailLevel: Equatable, Sendable {
    case live
    case snapshot
    /// The island's name and kind, readable at the current zoom.
    case placard
}

/// Main actor: driven by WebKit delegate callbacks and SwiftUI updates.
@MainActor
public final class IslandHostModel {

    // MARK: - Live-mount policy

    /// Every live island costs ~65–95 MB of WebKit, so live has to be earned.
    public static let liveZoomThreshold: Double = 0.75

    /// Below 60% a snapshot carries nothing actionable; the placard shows the name.
    public static let placardZoomThreshold: Double = 0.6

    /// Screen points.
    public nonisolated static let placardTitleScreenSize: Double = 22
    /// Screen points.
    public nonisolated static let placardMinimumScreenSize: Double = 11

    /// Placard title size in canvas units: 22 screen points, at most a tenth of the island's width,
    /// never below 11 screen points.
    public nonisolated static func placardTitlePointSize(canvasWidth: Double, zoom: Double) -> Double {
        guard zoom > 0 else { return placardTitleScreenSize }
        let screenWidth = canvasWidth * zoom
        let screenSize = min(placardTitleScreenSize, max(placardMinimumScreenSize, screenWidth / 10))
        return screenSize / zoom
    }

    /// A cold island with no snapshot shows its placard.
    public static func detailLevel(
        zoom: Double, focused: Bool, hasSnapshot: Bool
    ) -> IslandDetailLevel {
        if focused || zoom >= liveZoomThreshold { return .live }
        if zoom >= placardZoomThreshold && hasSnapshot { return .snapshot }
        return .placard
    }

    public static func shouldMountLive(zoom: Double, focused: Bool) -> Bool {
        detailLevel(zoom: zoom, focused: focused, hasSnapshot: false) == .live
    }

    // MARK: - State

    public private(set) var state: IslandHostState = .unloaded

    private(set) var pageGeneration: UInt64 = 0

    /// Survives `reset()`: the cold view renders from it.
    public private(set) var lastSnapshotDataURL: String?

    /// FIFO until `ready`; kept across `handleLoadFailed` and `reset()` so a remount replays it.
    private var queue: [IslandOutbound] = []

    /// Ordered: the page does not thread `requestID` back yet, so a nil-ID reply resolves the oldest request.
    private var pendingSnapshots: [(requestID: String, completion: (String) -> Void)] = []

    // MARK: - Injected seams

    private let sendToPage: (IslandOutbound) -> Void

    private let changeSink: (IslandChangeBatch) -> Void

    /// Fires on every transition into `.ready`, after the queue flush; the owner re-renders the
    /// whole scene here.
    public var onReady: (() -> Void)?

    /// Page messages that are not lifecycle events.
    public var onInbound: ((IslandInbound) -> Void)?

    public init(
        sendToPage: @escaping (IslandOutbound) -> Void,
        changeSink: @escaping (IslandChangeBatch) -> Void
    ) {
        self.sendToPage = sendToPage
        self.changeSink = changeSink
    }

    // MARK: - Lifecycle events (driven by the WebKit wrapper)

    public func beginLoad() {
        state = .loading
    }

    /// Not readiness: the page posts `ready` separately.
    public func handleLoadFinished() {
        state = .mounted
    }

    public func handleLoadFailed(reason: String) {
        state = .failed(reason: reason)
    }

    /// Goes cold. Keeps the snapshot and the outbound queue; drops pending snapshot completions (their page is gone).
    public func reset() {
        pageGeneration &+= 1
        state = .unloaded
        pendingSnapshots.removeAll()
    }

    // MARK: - Outbound

    /// Anything delivered before `ready` can be a silent no-op.
    public func send(_ message: IslandOutbound) {
        switch state {
        case .ready, .snapshotted:
            if case let .updateScene(elementsJSON, _) = message {
                Trace.line("island push: host sent updateScene now, state=\(state) bytes=\(elementsJSON.utf8.count)")
            }
            sendToPage(message)
        case .unloaded, .loading, .mounted, .failed:
            // Nothing is dropped; traced so "sat in the queue" is distinct from "sent and nothing painted".
            if case let .updateScene(elementsJSON, _) = message {
                Trace.line("island push: host queued updateScene, state=\(state) bytes=\(elementsJSON.utf8.count)")
            }
            queue.append(message)
        }
    }

    /// Matched by `requestID` when the reply carries one, else FIFO.
    public func requestSnapshot(requestID: String, completion: @escaping (String) -> Void) {
        pendingSnapshots.append((requestID: requestID, completion: completion))
        send(.exportSnapshot(requestID: requestID))
    }

    // MARK: - Inbound

    /// `ready` arrives as `.unknown(type: "ready")` and is matched by its type string.
    public func handle(inbound: IslandInbound) {
        switch inbound {
        case let .change(elements, appStateVersion, appState, elementsJSON):
            changeSink(IslandChangeBatch(
                elements: elements, appStateVersion: appStateVersion,
                appState: appState, elementsJSON: elementsJSON
            ))

        case .snapshot(let requestID, let dataURL):
            lastSnapshotDataURL = dataURL
            resolveSnapshot(requestID: requestID, dataURL: dataURL)
            if state == .ready {
                state = .snapshotted
            }

        case .debug:
            onInbound?(inbound)

        case .action, .documentError, .scenarioChanged, .contentSize:
            onInbound?(inbound)

        case .docSaved, .docCaret, .docUndoBlock, .docAction, .docEscape, .docTyping, .docImage:
            onInbound?(inbound)

        case .selection, .sketchSelection:
            onInbound?(inbound)

        case .unknown(let type, _):
            if type == "ready" {
                markReady()
            } else {
                // Unknown types still go to the owner, the only party that can know what they mean.
                onInbound?(inbound)
            }
        }
    }

    /// Flushes everything said before `ready`, in order, then the owner re-renders once.
    private func markReady() {
        switch state {
        case .ready, .snapshotted, .failed:
            // A straggling `ready` from a torn-down page must not resurrect it.
            return
        case .unloaded, .loading, .mounted:
            state = .ready
            let buffered = queue
            queue.removeAll()
            for message in buffered {
                sendToPage(message)
            }
            onReady?()
        }
    }

    private func resolveSnapshot(requestID: String?, dataURL: String) {
        let index: Int?
        if let requestID {
            index = pendingSnapshots.firstIndex { $0.requestID == requestID }
        } else {
            // No ID on the reply: the oldest pending request. main.jsx does not thread the ID back.
            index = pendingSnapshots.isEmpty ? nil : 0
        }
        guard let index else { return }
        let pending = pendingSnapshots.remove(at: index)
        pending.completion(dataURL)
    }
}
