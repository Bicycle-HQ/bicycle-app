import Foundation
import Synchronization

/// The one stderr sink and one monotonic clock for the audio path. Gated on `CANVAS_TRACE=1`, read once.
public enum SpeechTrace {
    private static let stderrEnabled = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"

    /// stderr, or a tracer attached to `Trace`. With none attached, one atomic load.
    public static var enabled: Bool { stderrEnabled || Trace.isForwarding }

    private static let origin = uptimeNanoseconds()

    /// Milliseconds since the first read of this type. Read `origin` before the current time, or the subtraction wraps.
    public static func now() -> Double {
        let base = origin
        return Double(uptimeNanoseconds() &- base) / 1_000_000
    }

    public static func since(_ mark: Double) -> Double { now() - mark }

    /// Long enough to see whether an id or path survived; short enough that a log stays a log.
    public static func clamp(_ text: String, to limit: Int = 160) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    /// `[canvas voice] <ms> <message>` to stderr under `CANVAS_TRACE`, and to tracers on channel `voice`.
    public static func emit(_ message: String) {
        let forwarding = Trace.isForwarding
        guard stderrEnabled || forwarding else { return }
        let line = String(format: "[canvas voice] %9.1fms %@\n", now(), message)
        if stderrEnabled { FileHandle.standardError.write(Data(line.utf8)) }
        if forwarding { Trace.forward(line, channel: .voice) }
    }

    // MARK: Said lines

    private static let board = Mutex<String?>(nil)

    /// First eight characters of the board id, or nil. Set with the log sink's context so a line names its log's board.
    public static func setBoard(_ id: UUID?) {
        let tag = id.map { String($0.uuidString.lowercased().prefix(8)) }
        board.withLock { $0 = tag }
    }

    private static var boardTag: String {
        board.withLock { $0 ?? "-" }
    }

    /// The full text handed to speech, always to stderr and to tracers on `voice`.
    /// `said source=<source> owner=<owner> board=<id8>[ extra] text="<text>"`
    public static func said(source: String, owner: String?, text: String, extra: String = "") {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        let message = "said source=\(source) owner=\(owner ?? "-") board=\(boardTag)\(extra) text=\"\(flat)\""
        MicChainDiag.event("tts_line_start", [("source", source), ("text", flat),
                                              ("note", "text handed to speech; audio starts shortly after")])
        let line = String(format: "[canvas voice] %9.1fms %@\n", now(), message)
        FileHandle.standardError.write(Data(line.utf8))
        if Trace.isForwarding { Trace.forward(line, channel: .voice) }
    }

    // MARK: Playback reports

    /// Boxed: a bare closure in the generic `Mutex` crashed through reabstraction thunks; a class field is called directly.
    private final class PlaybackObserver: Sendable {
        let body: @Sendable (UtterancePlayback) -> Void
        init(_ body: @escaping @Sendable (UtterancePlayback) -> Void) { self.body = body }
    }

    private static let observer = Mutex<PlaybackObserver?>(nil)

    /// Emits the `UTTERANCE` line and calls the observer (`GuideTourTrace` reads frame counts here).
    public static func played(_ playback: UtterancePlayback) {
        emit(playback.traceLine)
        MicChainDiag.event("tts_line_end", [
            ("outcome", playback.outcome == .complete ? "complete" : "cut"), ("text", playback.text),
            ("frames_played", String(playback.framesPlayed)),
        ])
        let current = observer.withLock { $0 }
        current?.body(playback)
    }

    /// Called from any thread; the observer must return quickly.
    public static func observePlayback(_ body: (@Sendable (UtterancePlayback) -> Void)?) {
        let boxed = body.map(PlaybackObserver.init)
        observer.withLock { $0 = boxed }
    }
}
