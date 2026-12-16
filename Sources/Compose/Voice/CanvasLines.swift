import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

/// Canvas's own lines. Stored as `context` notes, not assistant turns, or the voice model copies them as its own words.
public enum CanvasLines {
    /// Whole sentences Canvas speaks in the assistant's place.
    public static let fixedLines: Set<String> = [
        ReplyProcessor.backgroundWorkNotice,
        "Let me look into that.",
        ReplyProcessor.taskConfirmedNotice,
        ReplyProcessor.videoTaskNotice,
        ReplyProcessor.noAgentSentLine,
        // Lines `Decide.plan` says when the voice model is not called.
        Decide.Line.stopped,
        Decide.Line.offerAccepted,
        Decide.Line.offerDeclined,
        Decide.Line.sendAgentOffer,
        Decide.Line.askTask,
        Decide.Line.addOrChange,
        Decide.Line.added,
        Decide.Line.done,
        Decide.Line.updating,
        Decide.Line.adding,
        Decide.Line.notepadDone,
        Decide.Line.notepadEmpty,
        Decide.Line.putBack,
        Decide.Line.removedImage,
        Decide.Line.editNotStarted,
        Decide.Line.nothingUndone,
        Decide.Line.briefNotFound,
        Decide.Line.briefShown,
        // The combined scores' fixed questions.
        Decide.Line.drawOnWhiteboard,
        Decide.Line.lookUpInProject,
        Decide.Line.lookingItUp,
        // The stop and browser questions.
        Decide.Line.openInBrowser,
        Decide.Line.operateOnWebsite,
        Decide.Line.whichPage,
        Decide.Line.stopTaskGone,
        // Workflow lines whose words do not vary.
        Decide.Line.workflowReady(typed: false),
        Decide.Line.workflowReady(typed: true),
        Decide.Line.workflowNotCompiled,
        Decide.Line.workflowUnavailable,
        Decide.Line.workflowStarted,
        Decide.Line.workflowCancelled,
        Decide.Line.workflowStopped,
        Decide.Line.workflowAnswered,
        // `DispatchSink`'s confirmations, written out since those are main-actor isolated.
        "Okay, I've sent that to the session.",
        "I've sent that to the session without asking.",
        "Updating the task that's running.",
    ]

    public static func isFixedLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // "Added to Context.": the section name varies.
        if Decide.Line.isAddedTo(trimmed) || Decide.Line.isAddingTo(trimmed) { return true }
        // "Starting a brief.", "Okay, I'm on the Note.": the kind varies.
        if Decide.Line.isDocumentLine(trimmed) { return true }
        // "I can't find a brief for payroll export.": the topic and title vary.
        if Decide.Line.isBriefLine(trimmed) { return true }
        // Workflow lines naming a plan, a step or a problem.
        if Decide.Line.isWorkflowLine(trimmed) { return true }
        // "Do you want me to walk the Onboarding island, or explain it
        // fresh?": the island and the task vary.
        if Decide.Line.isCombinedAskLine(trimmed) { return true }
        return fixedLines.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Heads the block of notes folded into a user turn.
    public static let noteBlockHeader = "[Context from Canvas — not your words]"

    /// A "[Canvas] x" line says who said it and to whom; other notes read as is.
    public static func contextNote(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = ConversationMessage.canvasLinePrefix.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(prefix) else { return trimmed }
        let said = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return "Canvas said to the person: " + said
    }

    public static func noteBlock(_ notes: [String]) -> String {
        ([noteBlockHeader] + notes).joined(separator: "\n")
    }
}

/// Strips a speaker label the model copied ("[Canvas]", "[Task …]", "Canvas:") from the reply's start. Streaming holds a delta only while it could still be a label.
public struct LeadingLabelStripper: Sendable {
    private var pending = ""
    private var decided = false
    /// Cue markers ahead of the label are skipped, kept, and released in front of what follows.
    private var markers = ""

    /// Longest "[Task …]" label held while waiting for its "]".
    static let taskLabelLimit = 80

    public init() {}

    /// Returns the text that may be released.
    public mutating func feed(_ delta: String) -> String {
        guard !decided else { return delta }
        pending += delta
        return resolve(final: false)
    }

    /// Releases whatever is still held at the end of the text.
    public mutating func finish() -> String {
        guard !decided else { return "" }
        return resolve(final: true)
    }

    public static func strip(_ text: String) -> String {
        var stripper = LeadingLabelStripper()
        return stripper.feed(text) + stripper.finish()
    }

    private enum Match {
        case label(rest: Substring)
        case undecided
        case none
    }

    private mutating func resolve(final: Bool) -> String {
        var strippedAny = false
        while true {
            switch Self.leadingMarker(pending) {
            case let .marker(length):
                markers += pending.prefix(length)
                pending = String(pending.dropFirst(length))
                continue
            case .undecided where !final:
                return ""
            case .undecided, .none:
                break
            }
            let body = pending.drop(while: \.isWhitespace)
            if body.isEmpty {
                guard final else { return "" }
                decided = true
                let out = markers + (strippedAny ? "" : pending)
                pending = ""
                markers = ""
                return out
            }
            switch Self.match(body) {
            case let .label(rest):
                pending = String(rest.drop(while: \.isWhitespace))
                strippedAny = true
            case .undecided where !final:
                return ""
            case .undecided, .none:
                decided = true
                let out = markers + (strippedAny ? String(body) : pending)
                pending = ""
                markers = ""
                return out
            }
        }
    }

    private enum MarkerMatch {
        case marker(length: Int)
        case undecided
        case none
    }

    /// `LLMProcessor`'s canonicalizer runs first, so only exact forms are looked for.
    private static func leadingMarker(_ text: String) -> MarkerMatch {
        let body = text.drop(while: \.isWhitespace)
        guard body.first == "⟨" else { return .none }
        guard let close = body.firstIndex(of: "⟩") else {
            return body.count <= CueParser.heldLimit ? .undecided : .none
        }
        let span = body[...close]
        guard let marker = CueParser.marker(in: String(span.dropFirst().dropLast())),
              CueMarkers.canonical(marker) == String(span) else { return .none }
        return .marker(length: text.distance(from: text.startIndex, to: span.endIndex))
    }

    private static let fixedLabels = ["[canvas]", "canvas:"]

    private static func match(_ body: Substring) -> Match {
        let lower = body.lowercased()
        for label in fixedLabels {
            if lower.hasPrefix(label) { return .label(rest: body.dropFirst(label.count)) }
            if label.hasPrefix(lower) { return .undecided }
        }
        let task = "[task"
        if lower.hasPrefix(task) {
            let afterWord = lower.dropFirst(task.count)
            guard let next = afterWord.first else { return .undecided }
            guard next == " " || next == "]" else { return .none }
            if let close = lower.firstIndex(of: "]") {
                let length = lower.distance(from: lower.startIndex, to: close) + 1
                return .label(rest: body.dropFirst(length))
            }
            return lower.count < taskLabelLimit ? .undecided : .none
        }
        if task.hasPrefix(lower) { return .undecided }
        return .none
    }
}
