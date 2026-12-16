import Foundation
import Base

/// Decided before any artifact format. `.voice` answers aloud and renders nothing; `.none` (the most common) produces nothing.
public enum Channel: Sendable, Equatable { case voice, canvas, none }

public protocol RenderRouting: Sendable {
    func channel(for gap: String, session: String) async -> Channel
}

/// The two settings are read here only, so a switched-off check traces `channel=none`; the trace precedes any spoken question.
public struct GatedGapRouter: RenderRouting {
    private let mergeEnabled: Bool
    private let implementEnabled: Bool
    private let trace: @Sendable (String) -> Void

    public init(
        mergeEnabled: Bool = true,
        implementEnabled: Bool = true,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        self.mergeEnabled = mergeEnabled
        self.implementEnabled = implementEnabled
        self.trace = trace
    }

    public func channel(for gap: String, session: String) async -> Channel {
        // Exact match only: routing another feature's gap to voice would make this node speak about something it does not know.
        let channel: Channel = switch ComprehensionGap(rawValue: gap) {
        case .merge: mergeEnabled ? .voice : Channel.none
        case .implement: implementEnabled ? .voice : Channel.none
        case nil: Channel.none
        }
        trace("channel=\(Self.name(channel)) gap=\(gap) session=\(session)")
        return channel
    }

    private static func name(_ channel: Channel) -> String {
        switch channel {
        case .voice: "voice"
        case .canvas: "canvas"
        case .none: "none"
        }
    }
}
