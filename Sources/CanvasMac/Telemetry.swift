import Base
import Foundation
import Runtime
import Synchronization
import TelemetryKit

/// Exports timings, typed errors and fallbacks, never words. The switch is read live on every event; `CANVAS_OTLP_ENDPOINT` overrides or `off` disables.
final class Telemetry: Sendable {

    static let shared = Telemetry()

    let identity: TelemetryIdentity
    let exporter: TelemetryExporter?
    let sink: JSONLFileSink

    private struct Conversation {
        var folder: String?
        var boardId: UUID?
        var boardName: String?
        var repoHash: String?
        var turnId: UUID?
        var turns = 0
    }

    private let conversation = Mutex<Conversation?>(nil)
    private let attachment = Mutex<TraceAttachment?>(nil)

    private init() {
        let identity = TelemetryIdentity(fallback: .userDefaults)
        self.identity = identity
        let debug = AppSettings.current.debugMode
        sink = JSONLFileSink(isEnabled: debug)
        if let base = Self.endpoint() {
            #if DEBUG
            let isDebugBuild = true
            #else
            let isDebugBuild = false
            #endif
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            exporter = TelemetryExporter(
                baseURL: base,
                resource: identity.resourceAttributes(
                    serviceVersion: CanvasVersion.current, build: build, debug: isDebugBuild),
                send: TelemetryExporter.urlSessionSend(),
                // Header only: `BicycleAuthorization.data(for:)` signs the person out on 401.
                authorize: { request in BicycleAuthorization.authorize(&request) },
                isEnabled: { AppSettings.telemetryEnabled })
        } else {
            exporter = nil
        }
    }

    private static func endpoint() -> URL? {
        let override = ProcessInfo.processInfo.environment["CANVAS_OTLP_ENDPOINT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let override, !override.isEmpty {
            return override.lowercased() == "off" ? nil : URL(string: override)
        }
        return URL(string: BicycleGateway.baseURL)
    }

    // MARK: - Lifetime

    func start() {
        attachment.withLock { attached in
            if attached == nil { attached = Trace.add(sink) }
        }
        TurnTracing.install(
            TurnTracing.Settings(
                analytics: { AppSettings.telemetryEnabled },
                shareText: { AppSettings.traceTextEnabled },
                distinctId: { ProductAnalytics.shared.distinctId }),
            sink: { [weak self] span in self?.record(.span(Self.sample(span))) })
        if let exporter { Task { await exporter.start() } }
    }

    func shutdown(timeout: Duration = .seconds(1)) async {
        conversationEnded()
        TurnTracing.finishAll()
        if let exporter {
            await exporter.stop()
            _ = await exporter.flush(timeout: timeout)
        }
        sink.close()
    }

    /// Also turns `Trace.isEnabled` on, since the sink is an attached tracer.
    func setDebugLogging(_ on: Bool) {
        sink.isEnabled = on
    }

    /// `nil` while debug mode is off. Limited to this board's log folder; shared `_app` lines are left out.
    func logFilesForBriefs(folder: String?) -> String? {
        guard sink.isEnabled else { return nil }
        let logged = conversation.withLock { $0?.folder }
        return JSONLFileSink.logFilesPattern(folder: logged ?? folder)
    }

    // MARK: - Events

    func record(_ event: TelemetryEvent) {
        exporter?.record(event)
    }

    func error(_ kind: ErrorKind, _ code: String) {
        record(.error(kind: kind, code: ErrorCode(code)))
    }

    func ttsFellBackToSystemVoice(fromCloud: Bool) {
        record(.fallback(model: .tts, from: fromCloud ? .cloud : .onDevice, to: .system))
    }

    func echoCancellerFellBackToSystem() {
        record(.fallback(model: .echoCanceller, from: .onDevice, to: .system))
    }

    func voiceIsolationFellBack(code: String) {
        record(.fallback(model: .voiceIsolation, from: .onDevice, to: .onDevice))
        error(.model, code)
    }

    func conversationStarted(folder: String?, boardId: UUID?, boardName: String?) {
        setDebugLogging(AppSettings.current.debugMode)
        let repoHash = folder.map { identity.hashRepo($0) }
        conversation.withLock {
            $0 = Conversation(folder: folder, boardId: boardId, boardName: boardName, repoHash: repoHash)
        }
        sink.setContext(folder: folder, boardId: boardId, boardName: boardName, turnId: nil)
        SpeechTrace.setBoard(boardId)
        record(.conversationStarted)
    }

    func conversationEnded() {
        guard let ended = conversation.withLock({ current -> Conversation? in
            defer { current = nil }
            return current
        }) else { return }
        sink.setContext(folder: nil, boardId: nil, boardName: nil, turnId: nil)
        SpeechTrace.setBoard(nil)
        record(.conversationEnded(turns: ended.turns))
    }

    func turn(_ record: TurnTiming.Record, bargeInStopMs: Int?) {
        let context = conversation.withLock { current -> Conversation? in
            current?.turns += 1
            if let id = record.operationID { current?.turnId = id }
            return current
        }
        let sampleBase = TurnSample(
            turnId: record.operationID,
            silenceMs: record.silenceMs,
            stopToFinalMs: record.stopToFinalMs,
            finalToTokenMs: record.finalToTokenMs,
            tokenToAudioMs: record.tokenToAudioMs,
            stopToAudioMs: record.stopToAudioMs,
            bargeInStopMs: bargeInStopMs,
            end: TurnEnd(rawValue: record.end.rawValue) ?? .replyEnd,
            boardId: context?.boardId,
            repoHash: context?.repoHash)
        var sample = sampleBase
        if let id = record.operationID { addTurnTrace(id, record, to: &sample) }
        sink.setContext(folder: context?.folder, boardId: context?.boardId,
                        boardName: context?.boardName, turnId: record.operationID)
        sink.writeTurn(sample)
        self.record(.turn(sample))
    }

    // MARK: - Turn tracing

    private func addTurnTrace(_ id: UUID, _ record: TurnTiming.Record, to sample: inout TurnSample) {
        guard AppSettings.telemetryEnabled else { return }
        let root = TurnTracing.takeRoot(id)
        var extra = [TelemetryAttribute("app.version", .string(CanvasVersion.current))]
        if let input = root.input { extra.append(TelemetryAttribute("turn.input", .string(input))) }
        if let plan = record.plan { extra.append(TelemetryAttribute("turn.plan", .string(plan))) }
        extra += Self.attributes(root.attributes)
        sample.extra = extra

        let end = Date()
        let stages = [record.stopToFinalMs, record.finalToTokenMs, record.tokenToAudioMs].compactMap { $0 }
        let total = Double(record.stopToAudioMs ?? stages.reduce(0, +)) / 1_000
        let stop = end.addingTimeInterval(-total)
        if let asr = record.stopToFinalMs {
            TurnTracing.record(id, "turn.asr", start: stop, end: stop.addingTimeInterval(Double(asr) / 1_000),
                               attributes: ["canvas.asr.stop_to_final_ms": .int(asr)])
        }
        if let audio = record.tokenToAudioMs {
            let start = stop.addingTimeInterval(Double((record.stopToFinalMs ?? 0) + (record.finalToTokenMs ?? 0)) / 1_000)
            TurnTracing.record(id, "turn.tts", start: start, end: start.addingTimeInterval(Double(audio) / 1_000),
                               attributes: ["canvas.tts.token_to_audio_ms": .int(audio),
                                            "turn.end": .string(record.end.rawValue)])
        }
    }

    static func sample(_ span: TurnSpan) -> SpanSample {
        SpanSample(traceId: span.traceId, spanId: span.spanId, parentId: span.parentId, name: span.name,
                   start: span.start, end: span.end, attributes: attributes(span.attributes), error: span.error)
    }

    static func attributes(_ values: [String: ProductEventValue]) -> [TelemetryAttribute] {
        values.sorted { $0.key < $1.key }.map { key, value in
            switch value {
            case let .string(text): TelemetryAttribute(key, .string(text))
            case let .int(number): TelemetryAttribute(key, .int(number))
            case let .double(number): TelemetryAttribute(key, .double(number))
            case let .bool(flag): TelemetryAttribute(key, .bool(flag))
            case let .strings(list): TelemetryAttribute(key, .string(list.joined(separator: ",")))
            case let .json(text): TelemetryAttribute(key, .string(text))
            }
        }
    }
}
