import Foundation
import Base
import VoiceTurn

// Documents and briefs group: rules propose by board facts; `which_action` ranks. A dispatch made
// here carries `reviewAsked`, so `BriefReviewPolicy` reads the action layer, not the words.

extension Decide.TurnRules {

    // MARK: Eligibility: rules propose

    var documentBoardEligible: [String] {
        let sendable = board.editables.contains { $0.sendable }
        var eligible = ["create_document", "notepad"]
        if !board.editables.isEmpty { eligible.append("focus_document") }
        // Board facts only; which document the words name is the builder's.
        if !board.editables.isEmpty || board.editTarget != nil { eligible.append("edit_document") }
        // While a loop is live, its own table reads the turn.
        if !loopLive, sendable || board.notepad != nil { eligible.append("send_document") }
        eligible.append("show_brief")
        if sendable { eligible.append("split_brief") }
        return eligible
    }

    // MARK: L3: the document actions

    func rankDocuments() -> LoopDecision {
        let ranking = actionRanking
        let documents = Decide.ActionCatalogue.documentKeys
        let note = ranking.traceLine(group: "documents")
        switch ranking.outcome {
        case .unanswered:
            return .goOn
        case let .take(key):
            guard documents.contains(key), let made = buildDocument(key) else { return .goOn }
            return .plan(noted(ranked(made), note))
        case let .belowFloor(key):
            guard documents.contains(key) else { return .goOn }
            return .plan(noted(askToChoose(key, Decide.ActionCatalogue.handBack), note))
        }
    }

    /// The plan of one document action, `nil` when the board has nothing it
    /// can act on.
    func buildDocument(_ key: String) -> Decide.TurnPlan? {
        switch key {
        case "create_document":
            return createDocumentRanked()
        case "focus_document":
            return focusDocumentRanked()
        case "edit_document":
            // `removes_image` at the choice floor.
            if (answers?.removesImage ?? 0) >= t.choiceConfidenceFloor, let document = imageDocument,
               let plan = removeImagePlan(from: document) {
                return plan
            }
            guard documentEditTarget != nil || board.caret != nil else { return nil }
            return edit()
        case "send_document":
            return sendDocumentRanked()
        case "show_brief":
            // Stated work with the ask to see its brief first goes to dispatch for review; nothing is sent.
            if statesWork { return reviewed(dispatch(), asked: true) }
            return plan(.showBrief(turn.text), pieces: [], budget: .none)
        case "split_brief":
            guard let source = splitSource else { return nil }
            var split = plan(.splitBrief(source), pieces: [line(Decide.Line.splitBrief)], budget: .none)
            split.editWords = heardWords
            return split
        case "notepad":
            guard let notepad = openNotepad else { return startOrFocusNotepad() }
            if let done = answers?.controlKind, done.value == .doneWriting, done.confidence >= t.choiceConfidenceFloor {
                return plan(.endFocus(notepad.surface), pieces: [line(Decide.Line.notepadDone)], budget: .none)
            }
            return dictated(into: notepad) ?? startOrFocusNotepad()
        default:
            return nil
        }
    }

    /// The task is stated and the turn reads as work.
    var statesWork: Bool {
        guard let specified = answers?.taskSpecified, specified >= t.taskSpecified else { return false }
        return choice(answers?.turnKind) == .doWork || (answers?.needsWork ?? 0) >= t.needsWorkOffer
    }

    /// A brief is for an agent: task unstated opens it and asks what to do, empty when the person is not finished
    /// (`requestUnfinished`); stated work goes to dispatch for review. A named or edit-target document of that kind
    /// takes focus instead of a second one.
    func createDocumentRanked() -> Decide.TurnPlan {
        let kinds = DocumentKinds.shipped
        let named = choice(answers?.documentKind).flatMap { kinds.kind($0) }
        if named?.id == DocumentKind.brief.id {
            if let specified = answers?.taskSpecified, specified < t.taskSpecified {
                return unclearWork(usesSubject: false, opensEmpty: requestUnfinished)
            }
            if statesWork { return reviewed(dispatch(), asked: true) }
        }
        guard let kind = named ?? kinds.kind(DocumentKinds.defaultKindID) else { return respond() }
        let onScreen = board.editables.filter { $0.kindID == kind.id }
        let targeted = jevTarget.flatMap { address in onScreen.first { $0.surface == address.surface } }
        if let existing = targeted ?? board.editTarget.flatMap({ $0.kindID == kind.id ? $0 : nil }) {
            return focused(existing)
        }
        return plan(.createDocument(kind.id), pieces: [line(Decide.Line.starting(kind.displayName.lowercased()))],
                    placement: .none, budget: .none)
    }

    /// Jev's `target`, else the edit target, else the only one; two or more unnamed asks which.
    func focusDocumentRanked() -> Decide.TurnPlan {
        let kinds = DocumentKinds.shipped
        let named = choice(answers?.documentKind).flatMap { kinds.kind($0) }
        let pool = named.map { kind in board.editables.filter { $0.kindID == kind.id } } ?? board.editables
        let targeted = jevTarget.flatMap { address in pool.first { $0.surface == address.surface } }
        let edited = board.editTarget.flatMap { target in pool.first { $0.surface == target.surface } }
        if let existing = targeted ?? edited ?? (pool.count == 1 ? pool[0] : nil) { return focused(existing) }
        if pool.count > 1 {
            let name = named?.displayName.lowercased() ?? "document"
            return said("Which \(name) should we work on? Open the one you want first.")
        }
        return createDocumentRanked()
    }

    func focused(_ document: Decide.BoardState.EditableSurface) -> Decide.TurnPlan {
        let name = DocumentKinds.shipped.kind(document.kindID)?.displayName ?? "document"
        return plan(.focusDocument(document.surface), pieces: [line(Decide.Line.onDocument(name))],
                    placement: .none, budget: .none)
    }

    /// `send_document`: an open notepad goes to a new agent; else the resolved brief is sent;
    /// several and none named asks which.
    func sendDocumentRanked() -> Decide.TurnPlan? {
        if openNotepad != nil { return sendNotepadPlan(writing: true) }
        guard board.editables.contains(where: { $0.sendable }) else { return sendNotepadPlan(writing: false) }
        if let target = documentSendTarget { return plan(.sendDocument(target.surface), pieces: [], budget: .none) }
        return said("Which brief should I send? Open the brief you want, then say send it.")
    }

    /// Every dispatch of `made` carries `asked` as the ask to review its
    /// brief first, unless an earlier step set it.
    func reviewed(_ made: Decide.TurnPlan, asked: Bool) -> Decide.TurnPlan {
        var plan = made
        plan.actions = plan.actions.map { action in
            guard case var .dispatch(ref) = action, ref.reviewAsked == nil else { return action }
            ref.reviewAsked = asked
            return .dispatch(ref)
        }
        if case var .work(ref) = plan.intent, ref.reviewAsked == nil {
            ref.reviewAsked = asked
            plan.intent = .work(ref)
        }
        return plan
    }

    /// A plan the action layer made: its dispatches say the person did not
    /// ask to review the brief, unless `show_brief` said so.
    func ranked(_ made: Decide.TurnPlan) -> Decide.TurnPlan { reviewed(made, asked: false) }
}
