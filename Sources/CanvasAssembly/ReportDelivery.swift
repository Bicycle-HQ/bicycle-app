import Base
import Runtime
import Compose
import Stage
import Work
import VoiceTurn
import Foundation

@MainActor
package protocol ReportVoice: AnyObject {
    func announceLookup(_ run: WorkRun, answer: LookupAnswer) async
    func announceLookupFailure(_ run: WorkRun, reason: String) async
    func announceAuthoring(_ job: AuthoringCoordinator.Job, line: String?) async
    func speakHeldLookupSummary(_ sentence: String, jobID: UUID?, boardID: UUID?) async
    func announceAuthoringFailure(_ job: AuthoringCoordinator.Job, reason: String) async
    /// `kept`: what it found before it stopped is on the board.
    func announceDeepCheckFailure(_ run: WorkRun, reason: String, unchecked: [String], kept: Bool) async
}

extension ReportVoice {
    package func announceDeepCheckFailure(_ run: WorkRun, reason: String, unchecked: [String], kept: Bool) async {
        await announceLookupFailure(run, reason: reason)
    }
}

/// `AnswerAnnouncement` decides when a report goes to the decider; `ReportDeliveryPlan` decides the
/// steps. Typed-lane lines go to a transcript. Every report is kept in `reportStore`.
@MainActor
package final class ReportDelivery: IslandReports {
    package weak var host: (any EventSinkHost)?
    /// Results go to the notepad when asked. Set by the app.
    package var resultsToNotepad: (@MainActor (UUID) -> Bool)?
    package weak var voice: (any ReportVoice)?
    /// Set by the app.
    package var codeOpener: (@MainActor (UUID, String) async -> Bool)?
    private let registry: CanvasCoordinatorRegistry
    private let reportStore: ReportStore
    private let consents: ConsentWiring

    package init(registry: CanvasCoordinatorRegistry, reportStore: ReportStore, consents: ConsentWiring) {
        self.registry = registry
        self.reportStore = reportStore
        self.consents = consents
    }

    /// The voice's own step is the caller's, because it needs the run or the job.
    private func execute(_ steps: [ReportDeliveryPlan.Step], board boardID: UUID?, voicedByTour: Bool = false,
                         voiceStep: (ReportDeliveryPlan.Step) -> Void) {
        let quiet = ChatReplayBoards.shared.isQuiet(boardID)
        for step in steps {
            switch step {
            case let .report(report):
                // A chat replay board's work never reaches the live call.
                if quiet {
                    Trace.line("report kept off the live call: chat replay board "
                               + "board=\(boardID.map { String($0.uuidString.prefix(8)) } ?? "-")")
                    continue
                }
                // The guide tour says this run's result itself.
                if voicedByTour {
                    Trace.line("report kept off the live call: the guide tour says it "
                               + "board=\(boardID.map { String($0.uuidString.prefix(8)) } ?? "-")")
                    continue
                }
                sendReport(report)
            case let .consent(request, task):
                consents.openAgentConsent(request, task: task)
            case .announceLookup, .announceLookupFailure, .announceAuthoring, .speakHeldSummary,
                 .announceAuthoringFailure:
                voiceStep(step)
            }
        }
    }

    private func sendReport(_ report: Decide.Report) {
        let checked = consents.consentConditionChecked(report)
        for step in ReportDeliveryPlan.toDecider(report, conditionChecked: checked) {
            switch step {
            case let .event(report, kind):
                host?.eventSink.receive(.report(report, ReportUrgency.of(kind)))
            case let .consent(request, task):
                consents.openAgentConsent(request, task: task)
            }
        }
    }

    /// One instruction, two outputs; the result goes to the notepad as bullets.
    @discardableResult
    private func writeToNotepad(_ run: WorkRun, answer: LookupAnswer, report: Decide.Report) -> Bool {
        guard let boardID = run.scope.boardID, let canvas = registry.coordinator(for: boardID) else { return false }
        var bullets = report.claims.map(\.text) + report.changes.map { change in
            "Changed \(change.address.filePath ?? change.address.surface): \(change.why)"
        }
        if bullets.isEmpty { bullets = Self.answerLines(answer.detail.isEmpty ? answer.spoken : answer.detail) }
        bullets = bullets.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !bullets.isEmpty else { return false }
        let id: SurfaceID
        if let existing = canvas.notepadID {
            id = existing
        } else {
            id = canvas.mintEditable(kind: Notepad.draftKind, title: Notepad.title, cause: "agent result")
            // Writing focus would dictate the person's next words into it.
            if canvas.writingFocus == id { canvas.setWritingFocus(nil) }
        }
        guard let document = canvas.editableDocument(id) else { return false }
        let version = canvas.replaceBlocks(id, with: AppPlanStaging.appending(bullets, to: document.blocks),
                                           by: .agent("notepad"))
        Trace.line("task notepad written run=\(run.id.uuidString.lowercased()) notepad=\(id) "
                   + "bullets=\(bullets.count) version=\(version.map(String.init) ?? "none")")
        return version != nil
    }

    static func answerLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { line -> String in
            var line = line.trimmingCharacters(in: .whitespaces)
            while let first = line.first, ["-", "*", "#", "•"].contains(first) {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return line
        }.filter { !$0.isEmpty }
    }

    /// A change target naming an island on that board addresses the island.
    package func agentReport(for run: WorkRun, answer: LookupAnswer) -> Decide.Report {
        let boardID = run.scope.boardID
        let document = boardID.flatMap { registry.coordinator(for: $0)?.document }
        var report = ReportBuilder.report(task: run.taskID, answer: answer, resolve: { target in
            document?[target] != nil ? Address(surface: target) : nil
        })
        report.measured = run.measured?.summary
        if let boardID { reportStore.record(report, board: boardID) }
        return report
    }

    /// `line` is nil when held for an authoring job.
    package func deliverLookupAnswer(_ run: WorkRun, answer: LookupAnswer,
                                     report: Decide.Report, line: String?) {
        if resultsToNotepad?(run.taskID) == true { writeToNotepad(run, answer: answer, report: report) }
        execute(ReportDeliveryPlan.lookupAnswered(typed: run.lane == .typed, report: report, line: line),
                board: run.scope.boardID, voicedByTour: ChatReplayBoards.shared.isTourVoiced(run: run.id)) { step in
            guard case .announceLookup = step else { return }
            Task { await voice?.announceLookup(run, answer: answer) }
        }
        openFoundCode(run, report: report)
    }

    /// For a find-files brief (`Decide.CodeLook.findFilesBrief`): opens px0 on the first claimed path that is a file in the run's folder.
    private func openFoundCode(_ run: WorkRun, report: Decide.Report) {
        let marker = Decide.CodeLook.findFilesBrief
        guard [run.brief, run.originalRequestBrief, run.deliveredBrief ?? ""].contains(where: { $0.contains(marker) }),
              let boardID = run.scope.boardID, let opener = codeOpener else { return }
        let root = URL(fileURLWithPath: run.cwd).standardizedFileURL
        let cited = report.claims.compactMap(\.source) + report.changes.compactMap(\.address.filePath)
        let file = cited.lazy.compactMap { source -> String? in
            let given = EvidenceLink.stripLineSuffix(source.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !given.isEmpty, !given.contains("://") else { return nil }
            let path = given.hasPrefix("/") ? URL(fileURLWithPath: given).standardizedFileURL.path
                : root.appendingPathComponent(given).standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue
            else { return nil }
            return path
        }.first
        guard let file else {
            Trace.line("code look finder reported no file run=\(run.id.uuidString.lowercased())")
            return
        }
        Task { @MainActor in
            let opened = await opener(boardID, file)
            Trace.line("code look finder opened path=\(file) opened=\(opened)")
        }
    }

    package func deliverLookupFailure(_ run: WorkRun, reason: String) {
        var report = ReportBuilder.failed(task: run.taskID,
                                          notice: ReportBuilder.failureNotice(brief: run.brief, reason: reason))
        report.measured = run.measured?.summary
        if let boardID = run.scope.boardID { reportStore.record(report, board: boardID) }
        execute(ReportDeliveryPlan.lookupFailed(typed: run.lane == .typed, report: report),
                board: run.scope.boardID, voicedByTour: ChatReplayBoards.shared.isTourVoiced(run: run.id)) { step in
            guard case .announceLookupFailure = step else { return }
            Task { await voice?.announceLookupFailure(run, reason: reason) }
        }
    }

    package func deliverDeepCheckFailure(_ run: WorkRun, reason: String, unchecked: [String], kept: Bool) {
        let notice = SpokenFailure.deepCheckStopped(unchecked: unchecked, timedOut: run.stoppedAtLimit, kept: kept)
        let report = ReportBuilder.failed(task: run.taskID, notice: notice)
        if let boardID = run.scope.boardID { reportStore.record(report, board: boardID) }
        execute(ReportDeliveryPlan.lookupFailed(typed: run.lane == .typed, report: report),
                board: run.scope.boardID, voicedByTour: ChatReplayBoards.shared.isTourVoiced(run: run.id)) { step in
            guard case .announceLookupFailure = step else { return }
            Task { await voice?.announceDeepCheckFailure(run, reason: reason, unchecked: unchecked, kept: kept) }
        }
    }

    package func deliverAuthoringLanded(_ job: AuthoringCoordinator.Job, line: String?) {
        let held = reportStore.takeHeld(job: job.id).map { (report: $0.report, typed: $0.typed) }
        execute(ReportDeliveryPlan.authoringLanded(line: line, held: held), board: job.boardID,
                voicedByTour: ChatReplayBoards.shared.isTourVoiced(island: job.islandID)) { step in
            guard case let .announceAuthoring(line) = step else { return }
            Task { await voice?.announceAuthoring(job, line: line) }
        }
    }

    /// The answer is already in the history, so only the report and its line go out.
    package func deliverHeldIterationLine(_ run: WorkRun, report: Decide.Report, line: String) {
        execute(ReportDeliveryPlan.lookupAnswered(typed: run.lane == .typed, report: report, line: line),
                board: run.scope.boardID, voicedByTour: ChatReplayBoards.shared.isTourVoiced(run: run.id)) { _ in }
    }

    package func deliverHeldSummary(_ sentence: String, job: AuthoringCoordinator.Job) {
        let held = reportStore.takeHeld(job: job.id).map { (report: $0.report, typed: $0.typed) }
        execute(ReportDeliveryPlan.heldSummary(sentence, held: held), board: job.boardID,
                voicedByTour: ChatReplayBoards.shared.isTourVoiced(island: job.islandID)) { step in
            guard case .speakHeldSummary = step else { return }
            Task { await voice?.speakHeldLookupSummary(sentence, jobID: job.id, boardID: job.boardID) }
        }
    }

    package func deliverAuthoringFailure(_ job: AuthoringCoordinator.Job, reason: String) {
        let held = reportStore.takeHeld(job: job.id).map { (report: $0.report, typed: $0.typed) }
        let steps = ReportDeliveryPlan.authoringFailed(held: held) { task in
            ReportBuilder.failed(task: task,
                                 notice: ReportBuilder.authoringFailureNotice(title: job.title, reason: reason))
        }
        execute(steps, board: job.boardID, voicedByTour: ChatReplayBoards.shared.isTourVoiced(island: job.islandID)) { step in
            guard case .announceAuthoringFailure = step else { return }
            Task { await voice?.announceAuthoringFailure(job, reason: reason) }
        }
    }
}
