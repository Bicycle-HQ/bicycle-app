#if DEBUG
import Base
import Foundation
import Perceive
import Synchronization

/// Named events a scenario step can wait on: app hooks, pipeline frames, the polled board document, and trace lines.
@MainActor
final class ScenarioEvents {
    struct Event {
        let name: String
        let at: Date
        let fields: [String: String]
    }

    struct Rule {
        let name: String
        let regex: NSRegularExpression
        let fields: [String]
    }

    private(set) var events: [Event] = []
    private(set) var traceLines: [(at: Date, line: String)] = []
    /// `line == false`: reply chunks from the chunker; `line == true`: Canvas's owned lines.
    private(set) var spoken: [(at: Date, text: String, line: Bool)] = []
    private(set) var lastActivity = Date()

    private let rules: [Rule]
    private let inbox = ScenarioInbox()
    let signals = ScenarioPipelineSignals()
    private var attachment: TraceAttachment?

    init(packRules: [String: String]) {
        var rules: [Rule] = []
        func rule(_ name: String, _ pattern: String, _ fields: [String] = []) {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                rules.append(Rule(name: name, regex: regex, fields: fields))
            }
        }
        rule("offer_held", #"offer held kind=(\S+)"#, ["kind"])
        rule("offer_held", #"deep dive offer held island=(\S+)"#, ["island"])
        rule("deep_run_landed", #"milestone landed skill=(\S+) field=(\S+)"#, ["skill", "field"])
        rule("deep_run_landed", #"general field merged name=(\S+) .*island=(\S+)"#, ["field", "island"])
        rule("source_answered", #"source answer op=(\S+) island=(\S+) section=(\S+)"#, ["op", "island", "section"])
        rule("island_updated", #"source answer op=\S+ island=(\S+) section=(ask-\d+|verified)"#, ["island", "section"])
        rule("source_unit_shown", #"source unit shown id=(\S+) unit=(\S+)"#, ["island", "unit"])
        rule("agent_dispatched", #"lookup started run=(\S+)"#, ["run"])
        rule("walk_started", #"walk started island=(\S+)"#, ["island"])
        rule("walk_frame", #"walk caption heard owner=(\S+) frame=(\d+)"#, ["island", "n"])
        rule("walk_frame", #"walk step played n=(\d+)"#, ["n"])
        rule("walk_ended", #"walk ended island=(\S+)"#, ["island"])
        rule("walk_paused", #"walk paused id=(\S+)"#, ["island"])
        // `n` is 1-based; 0 is a reset before the first step.
        rule("walk_started", #"walk start line played heard=full"#)
        rule("walk_frame", #"walk cursor root=(\S+) step=([1-9]\d*) of=(\d+)"#, ["island", "n", "of"])
        rule("walk_ended", #"walk highlight .*reason=walk_ended"#)
        rule("walk_stopped", #"walk stopped board=(\S+) reason=(\S+)"#, ["board", "reason"])
        rule("skill_picked", #"idea pack skill=(\S+) depth=(\S+)"#, ["skill", "depth"])
        rule("skill_picked", #"document pack skill=(\S+) depth=(\S+)"#, ["skill", "depth"])
        rule("jev_routed", #"turn router source=(\S+) .*?skill=(\S+)"#, ["source", "skill"])
        rule("barge_in", #"interruption raised reason=(\S+)"#, ["reason"])
        // An empty scene is 2 bytes ("{}" / "[]").
        rule("island_scene", #"island scene: stored (\d+) byte\(s\) on (\S+)"#, ["bytes", "island"])
        rule("walk_outro", #"walk outro said island=(\S+) .*by=(\S+)"#, ["island", "by"])
        rule("walk_outro", #"walk outro offer held surface=(\S+) options=(\S+)"#, ["island", "options"])
        rule("walk_resumed", #"walk resumes island=(\S+)"#, ["island"])
        rule("walk_paired", #"walk paired island=(\S+)"#, ["island"])
        rule("picture_owner", #"picture owner op=(\S+) owner=(\S+) decided_by=(\S+)"#, ["op", "owner", "decided_by"])
        rule("picture_owner_kept", #"picture owner revision ignored wanted=(\S+) owner=(\S+)"#, ["wanted", "owner"])
        rule("view_moved", #"view moved to=(\S+) scale=(\S+) reason=(.+?) camera="#, ["to", "scale", "reason"])
        rule("island_sized", #"island size source=(\S+) sections=(\d+) limit=(\d+)"#, ["source", "sections", "limit"])
        rule("island_updated", #"source opening ask landed island=(\S+) section=(\S+)"#, ["island", "section"])
        rule("what_if_amended", #"what-if amended island=(\S+) section=(\S+)"#, ["island", "section"])
        rule("code_walk_compiled", #"code walk compiled from record steps=(\d+)"#, ["steps"])
        rule("exchange_compiled", #"exchange compiled section=(\S+) frames=(\d+)"#, ["section", "frames"])
        rule("exchange_spliced", #"exchange spliced id=(\S+)"#, ["island"])
        rule("example_record", #"example record model=(.+?) verifier=(.+)$"#, ["writer", "verifier"])
        rule("split_view", #"split view (on|off|refused) "#, ["state"])
        for (name, pattern) in packRules.sorted(by: { $0.key < $1.key }) {
            rule(name, pattern)
        }
        self.rules = rules
    }

    static func packRules(_ scenario: ScenarioCase) -> [String: String] {
        guard !scenario.pack.isEmpty else { return [:] }
        let url = scenario.scenariosRoot.appendingPathComponent("events/\(scenario.pack).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return object
    }

    // MARK: - Attaching

    func attach() {
        let inbox = inbox
        let signals = signals
        attachment = Trace.add(ScenarioTracer(inbox: inbox))
        ScenarioHooks.tap = { stage in
            func tap(_ position: ScenarioFrameTap.Position) -> ScenarioFrameTap {
                ScenarioFrameTap(inbox: inbox, signals: signals, position: position)
            }
            switch stage {
            case "asr": return tap(.asr)
            case "chunker": return tap(.chunker)
            // In front of `InterruptionController`: TTS frames travel upstream, so they arrive already handled by it.
            case "vad": return tap(.interruption)
            // Text mode only; audio mode keeps its audio path as shipped.
            case "interruption": return ScenarioHooks.isTextMode ? tap(.decided) : nil
            case "outcomeGate": return tap(.tail)
            default: return nil
            }
        }
        ScenarioHooks.onReplyCommitted = { [weak self] in
            self?.emit("reply_ended")
        }
        ScenarioHooks.onSpokenLine = { [weak self] text, owner in
            self?.noteLine(text, owner: owner)
        }
    }

    func detach() {
        if let attachment { Trace.remove(attachment) }
        attachment = nil
    }

    // MARK: - Feeding

    func emit(_ name: String, _ fields: [String: String] = [:], at: Date = Date()) {
        events.append(Event(name: name, at: at, fields: fields))
        lastActivity = max(lastActivity, at)
    }

    private func noteLine(_ text: String, owner: String?) {
        let at = Date()
        // A line with an owner (a walk caption, an announcement) is not a reply's.
        guard owner != nil else { lastActivity = at; return }
        spoken.append((at, "[\(owner ?? "-")] \(text)", true))
        lastActivity = at
    }

    func drain() {
        for item in inbox.take() {
            switch item.kind {
            case let .trace(line):
                traceLines.append((item.at, line))
                match(line, at: item.at)
                // An ownerless announcement never passes the chunker, so its `said` line records it.
                if let said = Self.ownerlessAnnouncement(line) {
                    spoken.append((item.at, "[announcement] \(said)", true))
                    lastActivity = max(lastActivity, item.at)
                }
            case let .spoken(text):
                spoken.append((item.at, text, false))
                lastActivity = max(lastActivity, item.at)
            case let .transcript(text):
                emit("transcript", ["text": text], at: item.at)
            case let .tts(started):
                emit(started ? "tts_started" : "tts_stopped", ["at": "interruption"], at: item.at)
            case let .interruption(reason):
                emit("interruption", ["reason": reason], at: item.at)
            }
        }
    }

    nonisolated static func ownerlessAnnouncement(_ line: String) -> String? {
        guard let start = line.range(of: "said source=announcement owner=- "),
              let text = line.range(of: " text=\"", range: start.upperBound..<line.endIndex) else { return nil }
        var said = String(line[text.upperBound...])
        if said.hasSuffix("\"") { said.removeLast() }
        return said.isEmpty ? nil : said
    }

    private func match(_ line: String, at: Date) {
        let range = NSRange(line.startIndex..., in: line)
        for rule in rules {
            guard let found = rule.regex.firstMatch(in: line, range: range) else { continue }
            var fields: [String: String] = [:]
            for (index, name) in rule.fields.enumerated() where index + 1 < found.numberOfRanges {
                if let group = Range(found.range(at: index + 1), in: line) { fields[name] = String(line[group]) }
            }
            emit(rule.name, fields, at: at)
        }
    }

    nonisolated static func sections(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"Part\("([^"]+)""#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    // MARK: - Waiting

    /// While open, `InterruptionController` takes the person's next words for a barge-in.
    var replyOpenAtInterruption: Bool {
        guard let started = events.last(where: { $0.name == "tts_started" })?.at else { return false }
        let closed = events.last(where: {
            ["tts_stopped", "barge_in", "interruption", "conversation_reopened"].contains($0.name)
        })?.at
        return closed.map { $0 < started } ?? true
    }

    var walkInProgress: Bool {
        guard let moved = events.last(where: { ["walk_started", "walk_frame"].contains($0.name) })?.at else {
            return false
        }
        let over = events.last(where: {
            ["walk_ended", "walk_stopped", "walk_paused", "barge_in", "interruption"].contains($0.name)
        })?.at
        return over.map { $0 < moved } ?? true
    }

    func first(_ name: String, since: Date, step: ScenarioCase.Step) -> Event? {
        events.first { event in
            guard event.name == name, event.at >= since else { return false }
            if name == "walk_frame", let frame = step.frame {
                return Int(event.fields["n"] ?? "") ?? -1 >= frame
            }
            if name == "offer_held", let kind = step.kind {
                return event.fields["kind"] == kind
            }
            return true
        }
    }
}

final class ScenarioInbox: Sendable {
    struct Item: Sendable {
        enum Kind: Sendable {
            case trace(String)
            case spoken(String)
            case transcript(String)
            case tts(Bool)
            case interruption(String)
        }
        let at: Date
        let kind: Kind
    }
    private let items = Mutex<[Item]>([])
    func put(_ kind: Item.Kind) {
        let item = Item(at: Date(), kind: kind)
        items.withLock { $0.append(item) }
    }
    func take() -> [Item] {
        items.withLock { taken in
            defer { taken.removeAll() }
            return taken
        }
    }
}

struct ScenarioTracer: Tracer {
    let inbox: ScenarioInbox
    var isEnabled: Bool { true }
    func write(_ line: String) {
        inbox.put(.trace(line.trimmingCharacters(in: .newlines)))
    }
}

final class ScenarioPipelineSignals: Sendable {
    struct Counts: Sendable {
        var headInterruptions = 0
        var tailInterruptions = 0
        var partialsPastController = 0
    }
    private let counts = Mutex(Counts())
    func note(_ change: (inout Counts) -> Void) { counts.withLock { change(&$0) } }
    var now: Counts { counts.withLock { $0 } }
}

/// Observes only.
actor ScenarioFrameTap: FrameProcessor {
    enum Position { case asr, chunker, interruption, decided, tail }
    private let inbox: ScenarioInbox
    private let signals: ScenarioPipelineSignals
    private let position: Position
    init(inbox: ScenarioInbox, signals: ScenarioPipelineSignals, position: Position) {
        self.inbox = inbox
        self.signals = signals
        self.position = position
    }
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch position {
        case .asr:
            if let transcription = frame as? TranscriptionFrame {
                inbox.put(.transcript(transcription.text))
            }
        case .chunker:
            if let tts = frame as? TTSTextFrame {
                inbox.put(.spoken(tts.chunk.text))
            }
        case .interruption:
            if frame is TTSStartedFrame { inbox.put(.tts(true)) }
            if frame is TTSStoppedFrame { inbox.put(.tts(false)) }
        case .decided:
            if frame is InterimTranscriptionFrame { signals.note { $0.partialsPastController += 1 } }
        case .tail:
            break
        }
        return .pass
    }

    func interrupted(reason: InterruptionReason, push: Push) async {
        switch position {
        case .interruption:
            signals.note { $0.headInterruptions += 1 }
            inbox.put(.interruption("\(reason)"))
        case .tail:
            signals.note { $0.tailInterruptions += 1 }
        default:
            break
        }
    }
}
#endif
