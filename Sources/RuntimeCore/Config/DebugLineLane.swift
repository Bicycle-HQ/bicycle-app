import Foundation

/// Pure text, free of SwiftUI; the renderers in `CanvasMac` add the colour.
public enum DebugLineLane: String, Sendable, CaseIterable {
    case voice
    case model
    case speech
    case dispatch
    case authoring
    case memory
    case error
    case cancelled
}

extension DebugLineLane {
    /// Keyed on the wording the emitters actually use; text-carrying lines match by prefix only, so a transcript saying "failed" stays uncoloured.
    public static func classify(_ line: String) -> DebugLineLane? {
        let body = stripTimestamp(line)
        for (prefix, lane) in contentPrefixes where body.hasPrefix(prefix) {
            return lane
        }

        let text = body.lowercased()

        if text.contains("error") || text.contains("failed") || text.contains("failure") {
            return .error
        }
        if text.contains("interrupted") || text.contains("cancelled")
            || text.contains("canceled") || text.contains("dropped") {
            return .cancelled
        }
        if text.contains("asr") || text.contains("turn ended")
            || text.contains("stopped speaking") || text.contains("turn detector") {
            return .voice
        }
        if text.contains("llm") || text.contains("turn outcome") {
            return .model
        }
        if text.contains("tts") || text.contains("spoken") || text.contains("pocket")
            || text.contains("speaking") || text.contains("speaker") {
            return .speech
        }
        if text.contains("confirmation") || text.contains("dispatch")
            || text.contains("gate") || text.contains("sheet") {
            return .dispatch
        }
        if text.contains("authoring") || text.contains("island") {
            return .authoring
        }
        if text.contains("memory") {
            return .memory
        }
        return nil
    }

    private static let contentPrefixes: [(String, DebugLineLane)] = [
        ("ASR partial:", .voice),
        ("ASR final:", .voice),
        ("LLM delta:", .model),
        ("TTS input:", .speech),
        ("Audio device began speaking:", .speech)
    ]

    private static func stripTimestamp(_ line: String) -> String {
        guard line.hasPrefix("+"), let range = line.range(of: " ms  ") else { return line }
        return String(line[range.upperBound...])
    }
}
