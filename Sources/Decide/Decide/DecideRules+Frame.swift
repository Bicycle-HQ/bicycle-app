import Foundation
import Base

// A question during a paused or just-ended walk is answered by the voice on that frame. A large
// re-explain keeps the re-explain/amend path.

extension Decide.TurnRules {

    /// `answer_size` (0…4) at this level or above is a re-explain, not a frame question.
    static var frameAnswerLargestLevel: Double { 5 }

    /// The voice answers on the paused (or ended) frame: no island, amend or camera move. nil for non-questions, controls, walk requests, large re-explains, or a yes to the held offer.
    func answerOnFrame() -> Decide.TurnPlan? {
        guard let frame = board.pausedWalk, turn.source != .click, !onlyAcknowledges else { return nil }
        // A yes to the walk-again offer ("O again?") is not a frame question.
        if previous?.answersOffer == .accept { return nil }
        func declined(_ reason: String) -> Decide.TurnPlan? {
            Trace.line("frame answer declined \(frame.traceName) reason=\(reason)")
            return nil
        }
        // With a source held, a question is a frame answer only when Jev names a part of the frame's island.
        if board.source != nil, frame.surface == .island,
           ![thingOnBoard, jevTarget].contains(where: { $0?.surface == frame.island && $0?.part != nil }) {
            return declined("source held and the turn names no part of the frame")
        }
        if let answers {
            // A sure `control_kind` none is not a control.
            if let control = answers.controlKind, control.value != .none,
               control.confidence >= t.choiceConfidenceFloor {
                return declined("control_kind=\(control.value.rawValue)")
            }
            if let kind = choice(answers.turnKind), kind != .respond { return declined("turn_kind=\(kind)") }
            if (answers.wantsWalk ?? 0) >= t.wantsWalkCut { return declined("wants_walk") }
            if let size = answers.answerSize, size.level >= Self.frameAnswerLargestLevel {
                return declined("answer_size=\(size.level)")
            }
        } else if !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") {
            return declined("no question mark and no Jev answers")
        }
        var made = voiceOnly()
        made.answersOnFrame = labelled(Self.withContrast(frame, record: board.exampleRecord, spent: board.exampleSpent,
                                                         asked: turn.text))
        made.planNotes.append("frame answer \(frame.traceName) rows=\(frame.cues.rows.count)"
                              + " resumes=\(frame.resumes) jev=\(answers == nil ? "none" : "answered")")
        return made
    }

    /// Ruling 6: when `purpose` see_thing clears `frameAnswerSeeCut`, the voice also writes the thing as one cue label on the paused step's element; resume clears it.
    func labelled(_ frame: Decide.BoardState.PausedWalk) -> Decide.BoardState.PausedWalk {
        let place = "\(frame.surface.rawValue):\(frame.island)"
        let step = frame.frame + 1
        guard let answers else {
            Trace.line("frame answer annotates no surface=\(place) step=\(step) reason=no_jev")
            return frame
        }
        let shares = answers.probabilities[JevAnswers.Key.purpose.rawValue] ?? [:]
        let see = shares[JevAnswers.Purpose.seeThing.rawValue] ?? 0
        let read = "purpose(" + shares.sorted { $0.value > $1.value }
            .map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: " ") + ")"
            + " see_thing=\(String(format: "%.2f", see)) cut=\(String(format: "%.2f", t.frameAnswerSeeCut))"
        guard see >= t.frameAnswerSeeCut else {
            Trace.line("frame answer annotates no surface=\(place) step=\(step) reason=below_cut \(read)")
            return frame
        }
        guard let key = stepKey(frame) else {
            Trace.line("frame answer annotates no surface=\(place) step=\(step) reason=no_step_element \(read)")
            return frame
        }
        var out = frame
        out.promptBlock += "\n" + Self.seeLabelRule(key: key)
        Trace.line("frame answer annotates surface=\(place) step=\(step) key=\(key) reason=see_thing \(read)")
        return out
    }

    /// The paused step's element on the whiteboard, or the first cue part on an island Loop; nil when none.
    func stepKey(_ frame: Decide.BoardState.PausedWalk) -> String? {
        switch frame.surface {
        case .island:
            return frame.cues.rows.first { $0.key != "root" && $0.address.part != nil }?.key
        case .whiteboard:
            guard let walk = board.walks.walks(for: .localPerson)
                    .last(where: { $0.isPaused && $0.root.surface == frame.island }),
                  let index = walk.pausedAt, walk.steps.indices.contains(index),
                  let part = walk.steps[index].part else { return nil }
            if let row = frame.cues.rows.first(where: { $0.address.part == part }) { return row.key }
            return frame.cues.elementIDs.contains(part) && CueTable.isOfferableKey(part) ? part : nil
        }
    }

    /// Widens `CueTable.labelRule` (six words) to `CueLabel.limit`.
    static func seeLabelRule(key: String) -> String {
        "The person asks to see something. Show it on the picture: start your second sentence with "
            + "⟨hl:\(key)|…⟩, the element of the paused step, and write what they ask to see after the bar, as it "
            + "is written on a whiteboard. For a formula, write the formula in plain symbols, not LaTeX, such as "
            + "c² = a² + b²; for a value or a rule, write the value or the rule. At most \(CueLabel.limit) "
            + "characters; for this label the six-word limit does not apply. Use no angle brackets and no bar "
            + "in the label. The label is drawn beside that element and is not spoken: say in words what it "
            + "means, and do not read its symbols aloud. Answer in two sentences."
    }

    static func lowerFirst(_ text: String) -> String {
        guard let first = text.first, text.count > 1, !text.dropFirst().first!.isUppercase else { return text }
        return first.lowercased() + text.dropFirst()
    }

    /// On a whiteboard walk with a record, the what-if (or for a "why", the naive state) is drawn as a ghost while the voice answers, removed on resume.
    static func withContrast(_ frame: Decide.BoardState.PausedWalk, record: ExampleRecord?, spent: Set<String>,
                             asked: String) -> Decide.BoardState.PausedWalk {
        guard frame.surface == .whiteboard, let record, record.kind == .state else { return frame }
        var out = frame
        out.recordKey = record.fingerprint
        // A stored what-if is drawn only for a matching what-if; a "why" gets the naive state.
        let match = Decide.TurnRules.matchedWhatIf(record, asked: asked)
        let lower = asked.lowercased()
        let isWhy = ["why", "how come", "what if", "instead", "what happens if", "what would"].contains {
            lower.contains($0)
        }
        var gives: [String] = []
        if record.reason != nil, !spent.contains("reason") { gives.append("reason") }
        if record.decisive != nil, !spent.contains("property") { gives.append("property") }
        if match.alternative != nil || isWhy, let drawn = record.contrastOperations(match.alternative) {
            out.contrast = drawn.id
            out.contrastDraw = drawn.draw
            out.contrastUndo = drawn.undo
            gives.append(drawn.id == "naive" ? "naive" : "alt:\(drawn.id)")
            var lines: [String] = []
            // Two fixed sentences from the record (the other way's result, then the verified reason): the voice answered from the generic idea otherwise.
            let reason = record.reason.map { " Sentence 2, the reason, in your own words but keeping its meaning: \($0)" }
                ?? " Sentence 2: why the real way gives its result, from the steps above."
            if let alt = match.alternative, let final = record.alternativeStates(alt).states.last {
                let other = record.describe(final)
                let real = record.describe(record.state(after: record.steps.count) ?? record.startState)
                lines.append("Drawn now on the same picture, marked ✗: the other way (\(alt.change.isEmpty ? alt.asks : alt.change)). "
                             + "It ends with \(other); the real walk ends with \(real)."
                             + (alt.wrongBecause.isEmpty ? "" : " " + alt.wrongBecause))
                // Filled from the record, not composed.
                let change = (alt.change.isEmpty ? alt.asks : alt.change).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                let first = "If we \(Self.lowerFirst(change)), it ends with \(other), shown crossed out; the real walk ends "
                    + "with \(real)."
                let second = record.reason ?? (alt.wrongBecause.isEmpty ? nil : alt.wrongBecause)
                if let second {
                    lines.append("Say exactly these two sentences, word for word, then stop: \"\(first) \(second)\"")
                    Trace.line("frame answer contrast template=record alt=\(alt.id)")
                } else {
                    lines.append("Your answer is exactly two sentences. Sentence 1, word for word: \"\(first)\"" + reason
                                 + " Say nothing vaguer than these two sentences; no general remarks about the method.")
                }
            } else {
                let naive = record.decisive.map { " Without it the places would hold: \(record.describe($0.naiveState))." } ?? ""
                lines.append("Drawn now on the same picture, marked ✗ \"Without it\": what the places would hold at the "
                             + "deciding step without the property." + naive)
                if let decisive = record.decisive, let why = record.reason {
                    let first = "Without that property, the places would hold \(record.describe(decisive.naiveState)) at "
                        + "that step, shown crossed out."
                    lines.append("Say exactly these two sentences, word for word, then stop: \"\(first) \(why)\"")
                    Trace.line("frame answer contrast template=record alt=naive")
                } else {
                    lines.append("Your answer is exactly two sentences. Sentence 1 says that result with its items."
                                 + reason + " Say nothing vaguer than these two sentences.")
                }
            }
            Trace.line("frame answer contrast prompt sentences=2 reason=\(record.reason == nil ? "steps" : "record")"
                       + " alt=\(match.alternative?.id ?? "naive")")
            out.promptBlock += "\n" + lines.joined(separator: "\n")
            Trace.line("frame answer contrast alt=\(drawn.id) matched_by=\(match.alternative == nil ? "naive" : match.matchedBy)"
                       + " diverges_at=\(drawn.divergesAt) drawn=planned ids=\(drawn.draw.compactMap(\.id).prefix(3).joined(separator: ","))")
        }
        out.gives = gives
        Trace.line("frame answer facts spent=\(spent.sorted().joined(separator: ",")) given=\(gives.joined(separator: ","))"
                   + " terms=\(record.terms.map(\.term).joined(separator: ","))")
        return out
    }
}
