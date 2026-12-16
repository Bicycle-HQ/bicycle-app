import AppKit
import Base
import Compose
import Decide
import Foundation
import KnowledgeBase
import Perceive
import Runtime
import Synchronization
import Stage
import SwiftUI
import Work

// The guide tour, started from onboarding's last stop: Option key, opening walk, agent offer, features, wait, walkthrough, next board.
// The tour's own questions are resolved by Jev, never by a word list. Every stop writes a checkpoint the next launch resumes from.

struct GuideTourV2Snapshot: Sendable {
    var stop: GuideTourV2.Stop
    var agentName: String?
    var jobState: String?
    /// Why the chat was picked is not here: private reasoning, never put before the voice model.
    var replayTitle: String?
    var replaySteps: [String] = []
    var walkthroughStep = 0
    var canContinueChat = false
    var workingPlace: String?
    var nextBoardAsked: String?
    var chosenFolder: String?
    var folderChats = 0
    var features: FeatureSnapshot?
    var appsTaskDone: String?
}

/// Spoken tour moments are worded by the voice model from goals, not read as fixed lines. Nil until a conversation is built.
enum GuideLineComposer {
    typealias Compose = @Sendable (_ instructions: String, _ message: String) async throws -> String

    private static let current = Mutex<Compose?>(nil)

    static func set(_ compose: Compose?) { current.withLock { $0 = compose } }

    /// Nil when there is no route, the call failed or it took longer than `timeout`.
    static func line(instructions: String, message: String, timeout: Duration) async -> String? {
        guard let compose = current.withLock({ $0 }) else { return nil }
        let text: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { try? await compose(instructions, message) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let text else { return nil }
        // One line, no markdown, no quotes, never "|".
        let spoken = text.replacingOccurrences(of: "|", with: ",")
            .replacingOccurrences(of: "*", with: "")
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"“”")))
        return spoken.isEmpty ? nil : spoken
    }
}

/// Read off the main actor by the voice pipeline.
final class GuideTourV2PromptBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [UUID: GuideTourV2Snapshot] = [:]

    func set(_ boardID: UUID, _ snapshot: GuideTourV2Snapshot?) {
        lock.lock(); defer { lock.unlock() }
        snapshots[boardID] = snapshot
    }

    func render(_ boardID: UUID) -> String? {
        lock.lock()
        let snapshot = snapshots[boardID]
        lock.unlock()
        return snapshot.map(GuideTourV2.prompt)
    }
}

@MainActor
@Observable
final class GuideTourV2 {

    enum Stop: String, Codable, Sendable {
        case optionKey, walk, walkPaused, agentOffer, brief, features, waiting, walkthrough, walkthroughPaused,
             sessions, done

        /// Older checkpoints may name removed stops; they resume as the wait does.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Stop(rawValue: raw) ?? .waiting
        }

        var traceName: String {
            switch self {
            case .optionKey: "option_key"
            case .walkPaused: "walk_paused"
            case .agentOffer: "agent_offer"
            case .walkthroughPaused: "walkthrough_paused"
            case .sessions: "next_board"
            case .walk, .brief, .features, .waiting, .walkthrough, .done: rawValue
            }
        }
    }

    struct PickedChat: Codable {
        var agent: HarnessID
        var sessionID: String
        var cwd: String
        var title: String
    }

    struct Checkpoint: Codable {
        var stop: Stop
        var boardID: UUID
        var agents: [SavedAgent] = []
        var briefID: String?
        var briefText: String?
        var jobRunID: UUID?
        var jobFinished = false
        var resultIslandID: String?
        var replayWanted: Bool?
        var replayUnavailable: Bool?
        var picked: PickedChat?
        var script: ReplayScript?
        var replayBoardID: UUID?
        var record: ReplayRecord?
        var sidebarShown: Bool?
        var trace: GuideTourTrace.Saved?
        var segment: FeatureSegment?
        var segmentsDone: [FeatureSegment]?
        var featuresDone: Bool?
        var appsTask: String?
        var appsTaskRunID: UUID?
        var featuresQuiet: Bool?
        /// A launch soon after a requested quit-and-reopen resumes with no prompt.
        var relaunchExpected: RelaunchMark?

        struct RelaunchMark: Codable {
            var kind: String
            var at: Date
        }

        struct SavedAgent: Codable {
            var id: HarnessID
            var name: String
            var signedIn: Bool
        }
    }

    private final class Tour {
        let boardID: UUID
        let agents: [GuideTour.Agent]
        var stop: Stop = .optionKey {
            didSet {
                guard oldValue != stop else { return }
                reaskedAtThisStop = false
                // The tour moved on: a quit from here is not the relaunch it asked for.
                relaunchExpected = nil
                onStop?(oldValue, stop)
            }
        }
        /// The call stopped while this stop's question waited; it is asked again on resume.
        var unansweredStop: Stop?
        var reaskedAtThisStop = false
        var relaunchExpected: Checkpoint.RelaunchMark?
        var replayReadyShown = false
        var showingReplay = false
        var onStop: ((Stop, Stop) -> Void)?
        var trace: GuideTourTrace?
        var jobSentAt: Date?
        var briefID: SurfaceID?
        var briefText: String?
        var jobRunID: UUID?
        var jobFinished = false
        var jobFailed: String?
        var resultIslandID: String?
        var workingPlace: String?
        var sidebarShown = false
        var walkthroughDone = false
        /// `replayUnavailable`: no chat passed, or the job, script or replay failed; stop 6 is skipped.
        var replayWanted = false
        var replayUnavailable = false
        var picked: PickedChat?
        var script: ReplayScript?
        var replayBoardID: UUID?
        var replayRunning = false
        var replayStarted: Date?
        /// 1-based.
        var replayStepIndex = 0
        var feed: ReplayStepFeed?
        var stepsFile: ReplayStepsFile?
        var streamHeader: ChatReplayScript.StreamHeader?
        var makingReplayBoard = false
        var liveSteps: [ReplayRecord.Step] = []
        var replayDone = false
        var landedEarly = false
        /// The replay ends once these steps are drawn, without waiting for the final answer.
        var streamComplete = false
        var lastStepDrawnAt: Date?
        var stepEdges: [Int: String] = [:]
        var replayLayoutQueued = false
        var saidInputKinds: Set<String> = []
        var askedLines: [Int: Task<String?, Never>] = [:]
        var record: ReplayRecord?
        /// 0-based; a pause keeps it, so "carry on" replays that step.
        var walkthroughIndex = 0
        /// Each part lights once per step.
        var paneLit: Set<String> = []
        var walkthroughPresented: String?
        var walkthroughMinimized: Set<String> = []
        var walk: GuideTour.OpeningWalk?
        /// Started with the walk so a yes does not wait; nothing goes on the board before the yes.
        var chatPrep: Task<ChatPrep, Never>?
        var chatPrepDone = false
        var lastTurn = Date()
        var segment: FeatureSegment?
        var segmentsDone: Set<FeatureSegment> = []
        var segmentID = UUID()
        var featuresDone = false
        var segmentLines: [TranscriptLine] = []
        var segmentReadsSent = 0
        var segmentReadsApplied = 0
        var segmentEndPending: String?
        var segmentOpened = false
        var connections: GuideConnections.Reading?
        var connectionsReading = false
        var connectionsReports: [HarnessID: ConnectedAppsListing.Report] = [:]
        /// Used only when the segment's goals are unchanged.
        var appsLinePrep: Task<(instructions: String, line: String?)?, Never>?
        var handOffLine: Task<String?, Never>?
        var handOffEndedAt: Date?
        var connectionLogosTask: Task<[String: String], Never>?
        var shownApps: [String] = []
        var moreApps = 0
        var appUsage: AppUsage?
        var appUsageTask: Task<Void, Never>?
        var appLogosTask: Task<[String: String], Never>?
        var appsOffer: AppsOffer?
        var appsOfferTask: Task<Void, Never>?
        var appsUsability: GuideConnections.Usability?
        /// Fixed when segment A starts so later segments keep the same order. Nil: read live.
        var appsHasApps: Bool?
        var appsExternalLogged = false
        var appsTask: String?
        var appsTaskWrites = false
        var appsTaskState: String?
        var appsTaskBriefID: SurfaceID?
        var appsTaskRunID: UUID?
        var appsTaskAnnounced = false
        /// A result that finishes mid-walkthrough or mid-segment waits for it to end.
        var resultsHeld: [HeldResult] = []
        var browserPage: BrowserPage?
        var appsLastWrites = false
        /// Revealed when the line about them starts, so the camera never moves ahead of the voice.
        var revealOnLine: [String: [String]] = [:]
        /// Two unanswered segments in a row: the rest show their feature and ask nothing.
        var featuresQuiet = false
        var silencesInRow = 0
        var otherToolsAnswers = 0
        var otherToolsTold: [String] = []
        var permissions = TourPermissionState()
        var laserPermissionLogged = false
        /// Replies Jev read as off topic; the second ends the segment.
        var sideQuestions = 0
        /// A silence after the re-ask moves on after `reaskSilence`, not `featureSilence`.
        var questionLines: Set<Int> = []
        var page: (title: String, url: String, text: String)?
        var pageLoadedAt: Date?
        var nextBoardAsked: String?
        var chosenFolder: String?
        var folderSessions: [RecentAgentSession] = []
        var askingFolder = false
        var lastCallStopReason: String?
        /// When the person stops the call, the tour holds where it is until the call is back.
        var heldByStop = false
        var walkthroughPending = false
        var openingReplay = false

        /// The tour never restarts a call the person ended.
        var callStoppedByPerson: Bool {
            guard let reason = lastCallStopReason else { return false }
            return ["user", "call_key", "dictation"].contains(reason)
        }

        init(boardID: UUID, agents: [GuideTour.Agent]) {
            self.boardID = boardID
            self.agents = agents
        }

        /// Nil skips the offer.
        var agent: GuideTour.Agent? {
            agents.first { $0.signedIn && $0.id == AppSettings.baseHarness } ?? agents.first(where: \.signedIn)
        }

        /// Claude, which has the person's connected apps, when signed in; else `agent`.
        var appsAgent: GuideTour.Agent? {
            agents.first { $0.signedIn && $0.id == .claude } ?? agent
        }

        var replayPending: Bool { replayWanted && !replayUnavailable && record == nil }
    }

    struct TranscriptLine {
        let role: String
        let text: String
        let at: Date
    }

    // MARK: - Fixed lines

    static let optionLine = "Press the Option key or the microphone button to start."
    static let permissionLine = "Hi, this is Bicycle, and I'm Ada. To use the Option key, macOS needs one permission. Allow "
        + "Bicycle under Accessibility in System Settings, then quit and open Bicycle again. Or press the "
        + "microphone button to start now."
    static let resumeLine = "Press the Option key or the microphone button, and we'll pick up where we left off."
    static let openingLine = "Think of Bicycle as a collaboration interface between you and your agent."
    nonisolated static func offerLine(_ agent: String) -> String {
        "I can find one recent chat with \(agent) that would have gone better here, and show it to you as it "
            + "would have looked on Bicycle. Shall I?"
    }
    static let declineLine = "Fair enough, but this was to show you how Bicycle can offload hard tasks to background agents."
    nonisolated static func lookingLine(_ agent: String) -> String {
        "Looking through your recent chats with \(agent) now."
    }
    /// The brief first, then the hand-off; the voice model words what a brief is.
    /// Each fact is checked in code (`BriefReviewPolicy`, `revealBrief`, `performBriefAction`).
    nonisolated static func briefFacts(_ agent: String) -> [String] {
        [
            "The document on screen is the brief: the task that Bicycle sends to \(agent).",
            "By default, Bicycle sends a task to the background agent at once and does not show the brief to the "
                + "person first.",
            "If the person wants to see a brief first, the person says so when they give the task (e.g. \"look "
                + "into the login bug, but show me the brief before you send it\"); the brief then opens for the "
                + "person to change, and nothing goes out until the person sends it.",
            "After Bicycle sends a brief, the person can still open it from the agent's window on the board (its "
                + "Brief button) or from its row in Activity, change it, and send the changes to the same agent "
                + "while it works.",
        ]
    }

    nonisolated static let personRule = "Speak to the person as \"you\". \"I\" is only Bicycle. Never speak as "
        + "if you were the person: what the person does, wants or says is always \"you\" (for example \"if you "
        + "want to see a brief first, say so when you give the task\"), never \"I\" or \"we\". Something you and "
        + "the person do together, such as looking at the next part, is \"let's\"."

    /// Two facts, not four: four made a 24-second line.
    nonisolated static func briefLineFacts(_ agent: String) -> [String] {
        [
            "The document on screen is the brief, the task for \(agent). By default Bicycle sends a brief at once.",
            "To see a brief first, the person says so when giving the task. A sent brief can still be changed from "
                + "the agent's window or Activity.",
        ]
    }

    nonisolated static func briefInstructions(_ agent: String) -> String {
        "You are Ada, the voice of Bicycle, speaking aloud on a call during a guided tour for someone new. You have already introduced yourself: never say your name or \"this is Bicycle\". On screen now is a brief "
            + "Bicycle wrote from one of their recent chats with \(agent). Goal: two short sentences, at most 40 "
            + "words in all, that get these facts across in your own words, spoken to the person:\n"
            + briefLineFacts(agent).map { "- " + $0 }.joined(separator: "\n")
            + "\n" + personRule
            + "\nEnd by saying you're sending it to \(agent) now. Plain spoken English: no list, no markdown, no "
            + "quotation marks, no \"|\". Do not invent any other feature. Reply with only the words to say."
    }

    nonisolated static func sendingLine(_ agent: String) -> String {
        "Sending it to \(agent) now."
    }
    static let noChatLine = "I didn't find a chat long enough to show, so I'll skip that part."
    static let replayFailedLine = "The chat replay didn't come through, so I'll skip that part."
    nonisolated static let sidebarLine = "New boards start here, and folders keep them together."
    /// Point at Record demo, then Email founders, one line per ring.
    nonisolated static let bugReportRecordLine = "If you find a bug, click Record demo and record it."
    nonisolated static let bugReportSendLine = "Then send it to us with Email founders."
    nonisolated static let bugReportAddress = "marmik@usebicycle.app"
    nonisolated static let pickFolderLine = "Pick the folder in the window."
    static let sidebarHighlightHold: Duration = .seconds(3)

    /// Why the folder matters. Each fact is true of the app.
    nonisolated static let folderFacts = [
        "Bicycle indexes the content of the folder they choose, locally on this Mac.",
        "Depending on the size of the folder, this can take a while, but they can use the voice the whole time.",
        "When the indexing is done, the voice has the context of the folder at hand. Codex voice mode and other "
            + "voice modes do not have this.",
        "So they can have low-latency conversations with the folder itself while they brainstorm or work in it.",
    ]

    nonisolated static func spokenInstructions(goal: String, facts: [String]) -> String {
        "You are Ada, the voice of Bicycle, speaking aloud on a live voice call during a short guided tour for someone new. You have already introduced yourself: never say your name or \"this is Bicycle\". "
            + goal + (facts.isEmpty ? "" : "\nFacts you can use:\n" + facts.map { "- " + $0 }.joined(separator: "\n"))
            + "\n" + personRule + "\n" + spokenLengthRule
            + "\nUse plain spoken English. No list, no markdown, no quotation marks, never the character \"|\". "
            + "Do not invent a feature or a fact. Do not state facts about their code, chats, files or work. "
            + "Reply with only the words to say."
    }

    nonisolated static let docsGoal = "In a few words, tell them where to read more: the docs link on screen."
    nonisolated static let docsFacts = [
        "A small card on screen links to Bicycle's docs (\(BicycleDocsLink.shown)); the Docs row at the bottom "
            + "of the sidebar opens them any time. Do not read the web address aloud.",
    ]

    /// One of their recent chats, or a blank board in a folder.
    nonisolated static func nextBoardInstructions(canContinue: Bool, replayBoard: String?) -> String {
        spokenInstructions(
            goal: "The demo part of the tour is over. In one short question, 20 words or fewer, offer two "
                + "choices only: "
                + (canContinue ? "go back to the replay, or start a new board in a folder."
                    : "carry on with one of their recent chats, or start a new board in a folder.")
                + " Name no other choice and do not mention the docs. They can answer by voice.",
            facts: folderFacts + (canContinue && replayBoard != nil
                ? ["Their replay stays on the board \"\(replayBoard!)\" in the sidebar."] : []))
    }

    nonisolated static func folderChatsLine(count: Int, folder: String) -> String {
        "\(folder) has \(count == 1 ? "one of your recent chats" : "\(count) of your recent chats"). "
            + "Pick one to carry on, or say start fresh."
    }
    static let replayReadyTitle = "Your replay is ready"
    static let replayReadyLabel = "Show me the replay"
    static let replayOpeningTitle = "Opening your replay…"
    static let replayReadyLine = "Your replay is ready."
    /// `place` names where the working island sits in view; "you can watch it here" alone got "Watch what?".
    nonisolated static func waitingLine(_ agent: String, scripted: Bool, place: String? = nil) -> String {
        scripted
            ? "I'm replaying those moments on a new board now. It takes about a minute."
            : "\(agent) is reading your chat in the window \(place ?? "on the board"). "
                + "I'll show you the replay when it's ready."
    }
    /// `pickedBecause` is private reasoning: kept in traces, never spoken or put in a voice prompt.
    static func walkthroughLine(_ script: ReplayScript, agent: String) -> String {
        "Here's your chat with \(agent), \"\(script.title)\", as it would have looked on Bicycle."
    }
    nonisolated static func nextBoardLine(canContinue: Bool) -> String {
        // Two choices, one short question.
        canContinue
            ? "Want to go back to the replay, or start a new board in a folder?"
            : "Want to carry on with one of your recent chats, or start a new board in a folder?"
    }
    static let pickAnotherLine = "Here are your recent chats. Which one?"
    static let continueChatLine = "This board carries on that chat. Talk to it as you would to your agent."
    nonisolated static let okayLine = "Okay."
    static let briefNotSentLine = "The brief didn't send, so let's skip that part."
    static let checkpointKey = "guideTourCheckpoint"
    /// Replay boards ever made, so their islands keep hiding what is wrong for a replay after a relaunch.
    static let replayBoardsKey = "guideTourReplayBoards"

    static func loadReplayBoards() {
        guard let raw = try? AppSettings.shared.value(.app, replayBoardsKey) else { return }
        for id in raw.split(separator: ",").compactMap({ UUID(uuidString: String($0)) }) {
            ChatReplayBoards.shared.markReplayBoard(id)
        }
    }

    static func rememberReplayBoard(_ id: UUID) {
        ChatReplayBoards.shared.markReplayBoard(id)
        let old = (try? AppSettings.shared.value(.app, replayBoardsKey)) ?? ""
        let ids = old.split(separator: ",").map(String.init).filter { !$0.isEmpty } + [id.uuidString]
        try? AppSettings.shared.set(.app, replayBoardsKey, Array(Set(ids)).sorted().joined(separator: ","))
    }

    static let replayReadyIslandID = "guide-v2-replay-ready"

    // MARK: - State

    @ObservationIgnored private weak var app: AppModel?

    @ObservationIgnored private var tours: [UUID: Tour] = [:] {
        didSet {
            if tours.isEmpty != oldValue.isEmpty { app?.updateKnowledgeBaseHold() }
            let ended = heldTourBoards.subtracting(tours.keys)
            if !ended.isEmpty { heldTourBoards.subtract(ended) }
            let gone = Set(replayCTA.keys).subtracting(tours.keys)
            for id in gone { replayCTA[id] = nil }
        }
    }
    /// Keyed by tour board; true while the replay opens after the press. Observed, unlike `tours`.
    private(set) var replayCTA: [UUID: Bool] = [:]
    /// A board held by the person's stop shows "Resume tour". Observed, unlike `tours`.
    private(set) var heldTourBoards: Set<UUID> = []
    var isRunning: Bool { !tours.isEmpty }
    /// Kept after the tour ends so the island still works.
    private var pickers: [UUID: GuideFirstBoardModel] = [:]
    private(set) var highlightsNewBoard = false
    private(set) var showsDocsCard = false

    func showDocsCard(reason: String) {
        guard !showsDocsCard else { return }
        showsDocsCard = true
        Trace.line("guide tour v2 docs card shown reason=\(reason)")
    }

    func closeDocsCard(opened: Bool) {
        guard showsDocsCard else { return }
        showsDocsCard = false
        Trace.line("guide tour v2 docs card closed opened=\(opened)")
    }
    private(set) var callShownOn: UUID?
    private(set) var replayCaption: (boardID: UUID, text: String)? {
        didSet { if replayCaption == nil { replayChat = nil } }
    }
    /// The step's exchange as it looked in the person's agent, left of the board. Shown on this Mac only.
    private(set) var replayChat: ReplayChatPane.Content?
    let prompts = GuideTourV2PromptBox()
    @ObservationIgnored private let lineMeter = GuideTourLineMeter(owner: GuideTour.speechOwner)

    init(app: AppModel) {
        self.app = app
        Self.loadReplayBoards()
        let meter = lineMeter
        // The meter installs its playback observer itself, only while a
        // tour line plays (`GuideTourLineMeter.begin()`).
        GuideTourTap.listen { [weak self] name, attributes in
            meter.tapped(name, attributes)
            // Every reply brings a first callback; only a tour line's is kept.
            guard name != "player_callback_first" else { return }
            Task { @MainActor in self?.tapped(name, attributes) }
        }
    }

    private func tapped(_ name: String, _ attributes: [String: ProductEventValue]) {
        guard let app else { return }
        for tour in tours.values {
            if name == "call_stop", case let .string(reason)? = attributes["reason"] {
                tour.lastCallStopReason = reason
                Trace.line("guide tour v2 call stopped reason=\(reason) stop=\(tour.stop) "
                           + "by_person=\(tour.callStoppedByPerson)")
                if tour.callStoppedByPerson, !tour.heldByStop {
                    // Without this the tour said its lines again and walked on after the person stopped the call.
                    tour.heldByStop = true
                    heldTourBoards.insert(tour.boardID)
                    Trace.line("guide tour v2 held: the person stopped the call stop=\(tour.stop.traceName)"
                               + " walkthrough_step=\(tour.walkthroughIndex + 1)")
                    tour.trace?.event("tour_held_by_call_stop", ["stop": .string(tour.stop.traceName)])
                    save(tour)
                    if tour.stop == .walk { Task { await self.stopWalk(tour) } }
                }
                refreshReplayCTA(tour)
                TurnPatience.set(false, reason: "call_stop")
                if reaskLine(tour) != nil {
                    tour.unansweredStop = tour.stop
                }
            }
            if name == "call_start" {
                if tour.heldByStop {
                    tour.heldByStop = false
                    heldTourBoards.remove(tour.boardID)
                    Trace.line("guide tour v2 resumes: the call is back stop=\(tour.stop.traceName)")
                    tour.trace?.event("tour_resumed_by_call_start", ["stop": .string(tour.stop.traceName)])
                }
                refreshReplayCTA(tour)
                updatePatience(reason: "call_start")
                if let stop = tour.unansweredStop {
                    tour.unansweredStop = nil
                    if stop == tour.stop { Task { await self.reaskOnResume(tour, stop: stop) } }
                }
            }
            var attributes = attributes
            attributes["on_tour_board"] = .bool(app.selectedBoard?.id == tour.boardID)
            tour.trace?.event(name, attributes)
        }
    }

    func firstBoardModel(_ boardID: UUID) -> GuideFirstBoardModel? { pickers[boardID] }

    func keepsCall(selectedSessionID: String?) -> Bool {
        guard let app, let selectedSessionID else { return false }
        for tour in tours.values where [.walkthrough, .walkthroughPaused, .sessions].contains(tour.stop)
            || (tour.stop == .waiting && tour.openingReplay) {
            guard let id = tour.replayBoardID,
                  let board = app.manager.boards.first(where: { $0.id == id }),
                  app.manager.session(for: board)?.id == selectedSessionID else { continue }
            return true
        }
        return false
    }

    /// The call is kept up though nobody speaks (`VoiceModel.holdsIdleClock`).
    var waitsOnReplay: Bool { tours.values.contains { $0.stop == .waiting } }

    func showsCall(on boardID: UUID) -> Bool { callShownOn == boardID }

    func showsResume(on boardID: UUID) -> Bool {
        // Not while the centred replay card shows: its Show me does the same.
        guard !heldTourBoards.isEmpty, replayCTA[boardID] == nil else { return false }
        return heldTourBoards.contains(boardID) || callShownOn == boardID
    }

    func replayCTAState(on boardID: UUID) -> Bool? { replayCTA[boardID] }

    private func refreshReplayCTA(_ tour: Tour) {
        let opening = tour.openingReplay || tour.showingReplay
        let waitsForPerson: Bool
        switch tour.stop {
        case .waiting:
            // With the call up the walkthrough starts by itself.
            waitsForPerson = !callIsUp || tour.heldByStop || opening
        case .sessions:
            waitsForPerson = true
        case .optionKey, .walk, .walkPaused, .agentOffer, .brief, .features, .walkthrough, .walkthroughPaused, .done:
            waitsForPerson = false
        }
        let show = tours[tour.boardID] === tour && tour.record != nil && !tour.walkthroughDone && waitsForPerson
        let new: Bool? = show ? opening : nil
        guard replayCTA[tour.boardID] != new else { return }
        replayCTA[tour.boardID] = new
        Trace.line("guide tour v2 replay card centred "
                   + (new == nil ? "hidden" : (opening ? "opening" : "shown")) + " stop=\(tour.stop.traceName)"
                   + " call_up=\(callIsUp)")
        if new == false { tour.trace?.event("replay_ready_card", ["stop": .string(tour.stop.traceName)]) }
    }

    func replayCTAPressed(boardID: UUID) async {
        guard let tour = tours[boardID], replayCTA[boardID] == false else { return }
        Trace.line("guide tour v2 replay card show me pressed stop=\(tour.stop.traceName) call_up=\(callIsUp)")
        if tour.stop == .waiting {
            openReplayFromWait(tour)
        } else {
            await showReplayPressed(tour, source: "centre_card")
        }
    }

    /// The call's start resumes the tour where it was held (`tapped`, "call_start").
    func resumePressed(boardID: UUID, session: AgentSession) async {
        guard let app, showsResume(on: boardID) else { return }
        Trace.line("guide tour v2 resume tour pressed board=\(boardID.uuidString.prefix(8))"
                   + " call_up=\(callIsUp)")
        for tour in tours.values where tour.heldByStop {
            tour.trace?.event("resume_tour_pressed", ["stop": .string(tour.stop.traceName)])
        }
        if !callIsUp { await app.voice.startConversation(session: session, repoPath: session.cwd) }
    }

    func caption(on boardID: UUID) -> String? {
        guard let replayCaption, replayCaption.boardID == boardID else { return nil }
        return replayCaption.text
    }

    func chatPane(on boardID: UUID) -> ReplayChatPane.Content? {
        guard let replayChat, replayChat.boardID == boardID else { return nil }
        return replayChat
    }

    /// `at`: "playback" when the words that name it play, "line_end" when the line that lit it ends.
    private func lightPane(_ part: ReplayChatPane.Part?, boardID: UUID, at: String) {
        guard replayChat?.boardID == boardID else { return }
        if let part { tours.values.first { $0.replayBoardID == boardID }?.paneLit.insert(part.rawValue) }
        guard replayChat?.lit != part else { return }
        replayChat?.lit = part
        Trace.line("guide tour v2 chat pane lit=\(part?.rawValue ?? "-") at=\(at)")
    }

    private func showChatPane(_ tour: Tour, _ step: ReplayRecord.Step, boardID: UUID) {
        let scriptStep = tour.script.flatMap { script in
            script.steps.indices.contains(step.index - 1) ? script.steps[step.index - 1] : nil
        }
        let reply = scriptStep?.recordedAnswer.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let harness = tour.picked?.agent
        let agent = tour.agents.first { $0.id == harness }?.name ?? tour.agent?.name ?? "Your agent"
        let total = max(tour.record?.steps.count ?? 0, tour.feed?.expectedCount ?? 0)
        replayChat = ReplayChatPane.Content(
            boardID: boardID, agent: agent, look: harness == .codex ? .chat : .terminal,
            person: scriptStep?.person ?? step.person, reply: reply, step: step.index, total: total)
        tour.paneLit = []
        Trace.line("guide tour v2 walkthrough chat pane step=\(step.index) look="
                   + (harness == .codex ? "chat" : "terminal") + " reply_chars=\(reply.count)")
    }

    /// The tour's own job goes out through its brief's Send, which neither `Decide.plan` nor the dispatcher sees.
    func holdsWork(_ boardID: UUID) -> Bool { tours[boardID] != nil }

    /// The tour's own circles and lines do not go through a plan, so they still run.
    func holdsSideEffects(_ boardID: UUID) -> Bool { tours[boardID]?.stop == .features }

    func releasesWork(_ boardID: UUID) -> Bool { tours[boardID]?.stop == .features }

    func turnRecorded(_ scope: ConversationScope, replied: Bool) {
        guard replied, case let .board(boardID, _) = scope, let tour = tours[boardID], tour.stop == .features,
              let last = (try? app?.voice.conversationLedger?.recentTurns(scope, count: 1))?.last,
              last.role == .assistant else { return }
        featureReplyRecorded(tour, text: last.text)
    }

    // MARK: - Start

    /// False when the workspace could not be made.
    @discardableResult
    func start(agents: [GuideTour.Agent]) -> Bool {
        guard let app else { return false }
        let url = SupportDirectories.defaultWorkspaceDirectory
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            Trace.line("guide tour v2: workspace not made: \(error.localizedDescription)")
            return false
        }
        let agent = agents.first(where: { $0.signedIn && $0.id == AppSettings.baseHarness })?.id
            ?? agents.first(where: \.signedIn)?.id ?? AppSettings.baseHarness
        let template = Board.headless(name: GuideTour.boardName, cwd: url.path, agent: agent)
        let board = app.createBoard(name: template.name, cwd: template.cwd, target: template.target,
                                    source: "guide_tour")
        let tour = Tour(boardID: board.id, agents: agents)
        tour.trace = GuideTourTrace(continuing: nil, boardID: board.id, agents: agents, resumedFrom: nil)
        begin(tour)
        Trace.line("guide tour v2 started board=\(board.id.uuidString.prefix(8)) agents="
                   + agents.map { "\($0.name)\($0.signedIn ? "" : "(signed out)")" }.joined(separator: ","))
        Task { await self.optionKey(tour) }
        return true
    }

    private func begin(_ tour: Tour) {
        tours[tour.boardID] = tour
        // Only the config names here: the live check starts every server, and one that reads files makes macOS prompt before the tour has spoken.
        ConnectedApps.shared.loadNames()
        startAppUsage(tour)
        // Started now: the read can take ~5 s over the network.
        Task {
            if tour.connections == nil { await self.readConnections(tour) }
            await tour.appUsageTask?.value
            self.logExternalApps(tour)
        }
        tour.trace?.enter(tour.stop.traceName)
        tour.onStop = { [weak tour] old, new in
            Trace.line("guide tour v2 stage \(old.traceName) -> \(new.traceName)")
            guard let trace = tour?.trace, new != .done else { return }
            let outcome: String? = switch (old, new) {
            case (.walk, .walkPaused), (.walkthrough, .walkthroughPaused): "paused"
            case (.walkPaused, .walk), (.walkthroughPaused, .walkthrough): "resumed"
            default: nil
            }
            trace.enter(new.traceName, outcome: outcome)
        }
        if let speaker = app?.voice.walkSpeaker as? QueueSpeaker {
            speaker.holdOnlyForWords(owner: GuideTour.speechOwner)
            speaker.holdOnlyForWords(owner: GuideTour.walkSpeechOwner)
        }
        publish(tour)
    }

    private func waitForBoard(_ tour: Tour) async {
        guard let app else { return }
        for _ in 0..<60 where app.canvasRegistry.coordinator(for: tour.boardID) == nil {
            try? await Task.sleep(for: .milliseconds(250))
        }
        for _ in 0..<120 {
            if case .ready = app.voice.conversationReadiness { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - Stop 1: the Option key

    private func optionKey(_ tour: Tour) async {
        await waitForBoard(tour)
        tour.stop = .optionKey
        let allowed = MacPermissions.accessibilityAllowed
        tour.relaunchExpected = allowed ? nil : .init(kind: "accessibility", at: Date())
        save(tour)
        publish(tour)
        Trace.line("guide tour v2 option key accessibility=\(allowed)")
        tour.trace?.event("option_key", ["accessibility_allowed": .bool(allowed)])
        tour.trace?.set("guide_tour.accessibility_allowed", .bool(allowed))
        if allowed {
            await say(Self.optionLine, key: "option_key", tour: tour)
            await waitForCall(tour)
        } else {
            // The spoken ask had nothing to click, so the permission card is shown.
            let card = Task { await PermissionCard.shared.present(.accessibility) }
            await say(Self.permissionLine, key: "permission", tour: tour)
            Task { [weak self] in
                guard await card.value, let self, self.tours[tour.boardID] === tour,
                      tour.stop == .optionKey, self.app?.voice.conversation.status != .live else { return }
                Trace.line("guide tour v2 option key accessibility granted")
                tour.trace?.event("option_key_granted")
                await self.say(Self.optionLine, key: "option_key", tour: tour)
            }
            await waitForCall(tour)
        }
    }

    private func waitForCall(_ tour: Tour) async {
        guard let app else { return }
        let waitStarted = Date()
        while tours[tour.boardID] === tour, tour.stop == .optionKey {
            if app.voice.conversation.status == .live, app.selectedBoard?.id == tour.boardID { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        let waitMs = Int(Date().timeIntervalSince(waitStarted) * 1000)
        guard tours[tour.boardID] === tour, tour.stop == .optionKey else {
            tour.trace?.event("wait_for_call_ended", ["wait_ms": .int(waitMs), "call_live": .bool(false),
                                                      "stop": .string(tour.stop.traceName)])
            return
        }
        Trace.line("guide tour v2 call is live")
        tour.trace?.event("call_live", ["wait_ms": .int(waitMs)])
        tour.trace?.set("guide_tour.wait_for_call_ms", .int(waitMs))
        toWalk(tour)
        await playWalk(tour)
    }

    // MARK: - Stop 3: how Bicycle works, on the whiteboard

    private func toWalk(_ tour: Tour) {
        tour.stop = .walk
        save(tour)
        publish(tour)
        // Started here so a yes to the agent offer does not wait ~10 s.
        prepareChat(tour)
    }

    /// With no whiteboard, or a walk that does not build, its lines are said alone.
    private func playWalk(_ tour: Tour) async {
        guard let app, tours[tour.boardID] === tour, tour.stop == .walk || tour.stop == .walkPaused,
              tour.walk == nil else { return }
        let agent = Self.walkAgentName(tour.agent?.name)
        let others = tour.agents.map(\.name).filter { $0 != agent }
        guard let walk = await GuideTour.prepareOpeningWalk(app: app, boardID: tour.boardID,
                                                            drafts: Self.walkDrafts(agent: agent, others: others),
                                                            paint: Self.walkPaint) else {
            Trace.line("guide tour v2 walk: lines only")
            tour.trace?.event("walk_lines_only")
            for (index, line) in Self.walkLines(agent: agent).enumerated() {
                guard tour.stop == .walk else { return }
                await say(line, key: "walk_line_\(index + 1)", tour: tour)
            }
            await endWalk(tour)
            return
        }
        tour.walk = walk
        guard tour.stop == .walk else { return }
        await walkOn(tour, from: 0)
    }

    // MARK: - The walk's script

    nonisolated static func walkAgentName(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "your agent" }
        return name
    }

    nonisolated static func walkAgentLabel(agent: String, others: [String]) -> String {
        let rest = others.filter { $0 != agent && !$0.isEmpty }
        guard !rest.isEmpty else { return agent }
        return "\(agent) — or \(rest.joined(separator: ", "))"
    }

    /// Each kind of work gets its own line, so its box is highlighted while it is said.
    static func walkLines(agent: String) -> [String] {
        [
            openingLine,
            "We can think things through on this whiteboard.",
            // The ask is drawn on "Build" first, then the box is changed, so the change has a visible reason.
            "I'll draw, you point at a box or sketch over it,",
            "and I'll change it.",
            "When something needs real work, I hand it to \(agent) in the background, and you keep talking to me.",
            "When an answer is long, I put it on the board in whatever form is quickest to take in, "
                + "so you see it at a glance.",
            "People use me for three things.",
            "Thinking a problem through, like weighing options or planning a launch.",
            "Quick rounds on work they know, like reviewing a PR or writing outbound emails.",
            "And learning something hard, like how an architecture works.",
        ]
    }

    /// Every step ends by putting each drawn element back at its fixed place (`pinned`), so no reflow survives a step.
    static func walkDrafts(agent: String, others: [String] = []) -> [WalkScript.Draft] {
        let w = TourWalk.self, o = GuideTour.Opening.self
        let lines = walkLines(agent: agent)
        let agentLabel = walkAgentLabel(agent: agent, others: others)
        let diagram = [("w_idea", "Idea"), ("w_build", "Build"), ("w_launch", "Launch")]
        var draw: [CollaborationOp] = diagram.map {
            .createNode(id: $0.0, label: $0.1, kind: .action, parent: nil, source: nil)
        }
        draw += [.connect(from: "w_idea", to: "w_build", condition: nil),
                 .connect(from: "w_build", to: "w_launch", condition: nil)]
        draw += diagram.indices.map { .move(id: diagram[$0].0, to: .point(x: w.diagramX($0), y: w.diagramY)) }
        let tiles = GuideTour.panelOps("w_long", "Long answers", w.tiles, x: w.tilesX, y: w.rowC)
        let kinds = GuideTour.panelOps("w_ideate", "Ideate and decide", o.ideation, x: w.ideateX, y: w.rowD)
            + GuideTour.panelOps("w_learn", "Learn something new", o.learning, x: w.learnX, y: w.rowD)
            + GuideTour.panelOps("w_review", "Review and iterate", o.review, x: w.reviewX, y: w.rowE)
        let drafts = [
            WalkScript.Draft(narration: lines[0], ops: [
                .createNode(id: "w_you", label: "You", kind: .container, parent: nil, source: nil),
                .createNode(id: "w_you_1", label: "talk, point, sketch", kind: .action, parent: "w_you",
                            source: nil),
                .createNode(id: "w_bike", label: "Bicycle", kind: .container, parent: nil, source: nil),
                .createNode(id: "w_bike_1", label: "listen and draw", kind: .action, parent: "w_bike",
                            source: nil),
                .move(id: "w_you", to: .point(x: w.youX, y: w.rowA)),
                .move(id: "w_bike", to: .point(x: w.bikeX, y: w.rowA)),
                .connect(from: "w_you", to: "w_bike", condition: nil),
                .connect(from: "w_bike", to: "w_you", condition: nil),
            ]),
            WalkScript.Draft(narration: lines[1], ops: draw),
            // A box, not a `.note`: a note may not be an edge endpoint, and the validator would drop the step.
            WalkScript.Draft(narration: lines[2], ops: [
                .createNode(id: "w_ask", label: "You: \u{201C}Pilot it first\u{201D}", kind: .action, parent: nil,
                            source: nil),
                .move(id: "w_ask", to: .point(x: w.diagramX(1), y: w.askY)),
                .connect(from: "w_ask", to: "w_build", condition: nil),
            ]),
            WalkScript.Draft(narration: lines[3], ops: [
                .update(id: "w_build", label: "Pilot first"),
                .restyle(id: "w_build", style: .current),
            ]),
            WalkScript.Draft(narration: lines[4], ops: [
                .delete(id: "edge:w_ask->w_build"),
                .delete(id: "w_ask"),
                .createNode(id: "w_agent", label: agentLabel, kind: .container, parent: nil, source: nil),
                .createNode(id: "w_agent_1", label: "working…", kind: .action, parent: "w_agent", source: nil),
                .move(id: "w_agent", to: .point(x: w.agentX, y: w.rowA)),
                .connect(from: "w_bike", to: "w_agent", condition: "hands off"),
                .restyle(id: "w_agent_1", style: .current),
            ]),
            WalkScript.Draft(narration: lines[5], ops: tiles),
            WalkScript.Draft(narration: lines[6], ops: kinds),
            WalkScript.Draft(narration: lines[7], ops: [.restyle(id: "w_ideate", style: .current)]),
            WalkScript.Draft(narration: lines[8], ops: [.restyle(id: "w_review", style: .current)]),
            WalkScript.Draft(narration: lines[9], ops: [.restyle(id: "w_learn", style: .current)]),
        ]
        return pinned(drafts)
    }

    /// `from` and `until` are 0-based step indexes.
    static let walkPins: [(id: String, x: Double, y: Double, from: Int, until: Int?)] = {
        let w = TourWalk.self
        return [
            ("w_you", w.youX, w.rowA, 0, nil), ("w_bike", w.bikeX, w.rowA, 0, nil),
            ("w_idea", w.diagramX(0), w.diagramY, 1, nil), ("w_build", w.diagramX(1), w.diagramY, 1, nil),
            ("w_launch", w.diagramX(2), w.diagramY, 1, nil),
            ("w_ask", w.diagramX(1), w.askY, 2, 3),
            ("w_agent", w.agentX, w.rowA, 4, nil),
            ("w_long", w.tilesX, w.rowC, 5, nil),
            ("w_ideate", w.ideateX, w.rowD, 6, nil), ("w_learn", w.learnX, w.rowD, 6, nil),
            ("w_review", w.reviewX, w.rowE, 6, nil),
        ]
    }()

    /// A step that connects loose boxes makes the planner reflow the connected group; a move after it restores the fixed places.
    /// The drawing step pins too, since its own arrow's reflow would otherwise move the new element.
    static func pinned(_ drafts: [WalkScript.Draft]) -> [WalkScript.Draft] {
        drafts.enumerated().map { index, draft in
            let pins = walkPins.filter { $0.from <= index && ($0.until.map { index <= $0 } ?? true) }
            var draft = draft
            draft.ops += pins.map { .move(id: $0.id, to: .point(x: $0.x, y: $0.y)) }
            return draft
        }
    }

    static let walkPaint: [String: [DrawOperation]] = {
        func paint(_ id: String, stroke: String?, fill: String? = nil, text: String? = nil,
                   look: String? = "clean") -> DrawOperation {
            DrawOperation(op: DrawOperation.paint, id: id, stroke: stroke, fill: fill, textColor: text, look: look)
        }
        func panel(_ id: String, count: Int, stroke: String, fill: String) -> [DrawOperation] {
            [paint(id, stroke: stroke, fill: fill, text: stroke)]
                + (1...count).map { paint("\(id)_\($0)", stroke: stroke, fill: "paper") }
        }
        let o = GuideTour.Opening.self
        let ideate = panel("w_ideate", count: o.ideation.count, stroke: "model", fill: "violet-fill")
        let learn = panel("w_learn", count: o.learning.count, stroke: "good", fill: "green-fill")
        let review = panel("w_review", count: o.review.count, stroke: "teal", fill: "teal-fill")
        return [
            "s1": [
                paint("w_you", stroke: "clay", fill: "clay-fill", text: "clay", look: "sketch"),
                paint("w_you_1", stroke: "clay", fill: "paper", look: "sketch"),
                paint("w_bike", stroke: "sky", fill: "sky-fill", text: "sky"),
                paint("w_bike_1", stroke: "sky", fill: "paper"),
                paint("edge:w_you->w_bike", stroke: "sky"),
                paint("edge:w_bike->w_you", stroke: "sky"),
            ],
            "s2": ["w_idea", "w_build", "w_launch"].map { paint($0, stroke: "sky", fill: "paper") } + [
                paint("edge:w_idea->w_build", stroke: "neutral"),
                paint("edge:w_build->w_launch", stroke: "neutral"),
            ],
            "s3": [
                paint("w_ask", stroke: "clay", fill: "clay-fill", text: "clay", look: "sketch"),
                paint("edge:w_ask->w_build", stroke: "clay"),
            ],
            "s5": [
                paint("w_agent", stroke: "model", fill: "violet-fill", text: "model"),
                paint("edge:w_bike->w_agent", stroke: "neutral", text: "model"),
            ],
            "s6": panel("w_long", count: TourWalk.tiles.count, stroke: "sky", fill: "sky-fill"),
            "s7": ideate + learn + review,
            "s9": Array(ideate.prefix(1)),
            "s10": Array(review.prefix(1)),
        ]
    }()

    /// Every walk element is placed here (`walkPins`); nothing on the walk is laid out by the engine.
    enum TourWalk {
        typealias O = GuideTour.Opening
        static let left = O.left
        static let rowGap: Double = 70
        /// Each fits a 180-wide box in at most two lines.
        static let tiles = ["Video", "Interactive walkthrough", "Graph", "Chart"]
        static let nodeHeight: Double = 64
        static let diagramGap: Double = 50
        static let diagramWidth = 3 * O.nodeWidth + 2 * diagramGap

        static let panelGap: Double = 60
        static let kindsWidth = O.boxWidth(O.ideation.count) + panelGap + O.boxWidth(O.learning.count)
        static let boxGap: Double = 200
        static let topWidth = 3 * O.boxWidth(1) + 2 * boxGap
        static let width = [topWidth, diagramWidth, O.boxWidth(tiles.count), kindsWidth,
                            O.boxWidth(O.review.count)].max() ?? kindsWidth
        static func centred(_ boxWidth: Double) -> Double { left + (width - boxWidth) / 2 }

        static let rowA = O.top
        static let youX = centred(topWidth)
        static let bikeX = youX + O.boxWidth(1) + boxGap
        static let agentX = bikeX + O.boxWidth(1) + boxGap

        static let askY = rowA + O.boxHeight + 40
        static let diagramY = askY + nodeHeight + 40
        static let diagramLeft = bikeX + O.boxWidth(1) / 2 - diagramWidth / 2
        static func diagramX(_ index: Int) -> Double { diagramLeft + Double(index) * (O.nodeWidth + diagramGap) }

        static let rowC = diagramY + nodeHeight + rowGap
        static let tilesX = centred(O.boxWidth(tiles.count))
        static let rowD = rowC + O.boxHeight + rowGap
        static let ideateX = centred(kindsWidth)
        static let learnX = ideateX + O.boxWidth(O.ideation.count) + panelGap
        static let rowE = rowD + O.boxHeight + O.panelGap
        static let reviewX = centred(O.boxWidth(O.review.count))
    }

    static func walkLayoutLine(step: Int, document: CanvasDocument) -> String {
        let parts = walkPins.compactMap { pin -> String? in
            guard let frame = document[pin.id]?.frame else { return nil }
            return "\(pin.id)=(\(Int(frame.minX.rounded())),\(Int(frame.minY.rounded())))"
        }
        return "walk layout step=\(step) " + parts.joined(separator: " ")
    }

    /// A cut with no turn (noise) plays on.
    private func walkOn(_ tour: Tour, from index: Int?) async {
        guard let app, let walk = tour.walk, tour.stop == .walk else { return }
        let player = app.stagingFactory.walkPlayer(for: tour.boardID)
        let boardID = tour.boardID
        await player.observeSteps { [weak trace = tour.trace, weak app] step, total, narrated in
            Task { @MainActor in
                if let document = app?.canvasRegistry.coordinator(for: boardID)?.document {
                    Trace.line(Self.walkLayoutLine(step: step + 1, document: document))
                }
                trace?.event("walk_step", ["n": .int(step + 1), "of": .int(total), "narrated": .string(narrated)])
                trace?.set("guide_tour.walk_steps", .int(total))
                trace?.set("guide_tour.walk_last_step", .int(step + 1))
            }
        }
        tour.trace?.event("walk_play", ["from": .string(index.map { "\($0 + 1)" } ?? "paused_step")])
        let outcome: WalkPlayer.Outcome
        if let index {
            outcome = await player.play(root: walk.root, from: index)
        } else {
            outcome = await player.resume(root: walk.root)
        }
        Trace.line("guide tour v2 walk outcome=\(outcome) stop=\(tour.stop)")
        await player.observeSteps(nil)
        tour.trace?.event("walk_outcome", ["outcome": .string(Self.walkOutcomeName(outcome)),
                                           "stop": .string(tour.stop.traceName)])
        switch outcome {
        case .finished, .noWalk, .drifted:
            await endWalk(tour)
        case .paused, .stopped:
            guard tour.stop == .walk else { return }
            try? await Task.sleep(for: .seconds(2))
            await holdWhileStopped(tour, before: "walk")
            guard tour.stop == .walk, tours[tour.boardID] === tour else { return }
            Trace.line("guide tour v2 walk cut with no turn; playing on")
            tour.trace?.event("walk_cut_with_no_turn_playing_on")
            await walkOn(tour, from: nil)
        }
    }

    static func walkOutcomeName(_ outcome: WalkPlayer.Outcome) -> String {
        switch outcome {
        case .finished: "finished"
        case let .paused(at): "paused_at_\(at.map { "\($0 + 1)" } ?? "start")"
        case let .drifted(step): "drifted_at_\(step + 1)"
        case .stopped: "stopped"
        case .noWalk: "no_walk"
        }
    }

    private func endWalk(_ tour: Tour) async {
        guard tour.stop == .walk || tour.stop == .walkPaused else { return }
        restoreWhiteboard(tour)
        let line = afterWalk(tour)
        guard !line.isEmpty else { return }
        await say(line, key: "offer", tour: tour)
    }

    private func stopWalk(_ tour: Tour) async {
        guard tour.walk != nil else { return }
        await app?.stagingFactory.existingWalkPlayer(for: tour.boardID)?.stop()
    }

    private func restoreWhiteboard(_ tour: Tour) {
        guard let app, let walk = tour.walk else { return }
        GuideTour.restoreWhiteboard(app: app, boardID: tour.boardID, walk: walk)
    }

    private func nudgeIfStalled(_ tour: Tour, since: Date, paused: Stop = .walkPaused) {
        Task {
            try? await Task.sleep(for: .seconds(GuideTour.stallSeconds))
            guard tour.stop == paused, tour.lastTurn == since else { return }
            Trace.line("guide tour v2 \(paused.traceName) with no turn; asking to carry on")
            tour.trace?.event(paused == .walkPaused ? "walk_stalled" : "walkthrough_stalled")
            await self.say(GuideTour.carryOnLine, key: "carry_on", tour: tour)
        }
    }

    private func afterWalk(_ tour: Tour) -> String {
        if let agent = tour.agent {
            prepareChat(tour)
            tour.stop = .agentOffer
            save(tour)
            publish(tour)
            return Self.offerLine(agent.name)
        }
        Trace.line("guide tour v2 agent offer skipped: no agent signed in")
        tour.trace?.event("agent_offer_skipped", ["reason": .string("no_agent_signed_in")])
        tour.stop = .features
        save(tour)
        publish(tour)
        Task { await self.toFeatures(tour) }
        return ""
    }

    // MARK: - Turns (Decide asks, through `guideLine`)

    /// Nil when the voice model answers it.
    func turn(boardID: UUID, words: String, source: Decide.TurnSource) async -> String? {
        guard let tour = tours[boardID] else { return nil }
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        tour.lastTurn = Date()
        traceTurn(tour, source: source)
        if source == .click, text == Self.replayReadyLabel {
            if tour.stop != .waiting { Task { await self.showReplayPressed(tour, source: "card") } }
            return Self.okayLine
        }
        switch tour.stop {
        case .optionKey:
            // A turn before the call went live: the walk's first step is the opening line, so the turn itself gets only a short reply.
            toWalk(tour)
            Task {
                // After this turn's start step, which stops walks.
                try? await Task.sleep(for: .milliseconds(400))
                await self.playWalk(tour)
            }
            return "Sure."
        case .walk, .walkPaused:
            if tour.stop == .walkPaused, GuideTour.wordCount(text) <= 6 {
                if GuideTour.wantsToContinue(text) {
                    tour.stop = .walk
                    publish(tour)
                    Trace.line("guide tour v2 walk continues")
                    tour.trace?.event("walk_continues")
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        if tour.walk == nil {
                            await self.playWalk(tour)
                        } else {
                            await self.walkOn(tour, from: nil)
                        }
                    }
                    return GuideTour.continueLine
                }
                if GuideTour.wantsToMoveOn(text) {
                    Trace.line("guide tour v2 walk skipped")
                    tour.trace?.pendingOutcome = "skipped"
                    tour.trace?.event("walk_skipped")
                    await stopWalk(tour)
                    restoreWhiteboard(tour)
                    return afterWalk(tour)
                }
            }
            if tour.stop == .walk {
                tour.stop = .walkPaused
                save(tour)
                publish(tour)
                Trace.line("guide tour v2 walk interrupted words=\(text.prefix(60))")
                tour.trace?.event("walk_interrupted", ["source": .string(source.rawValue)])
                nudgeIfStalled(tour, since: tour.lastTurn)
            }
            return nil
        case .walkthrough, .walkthroughPaused:
            if tour.stop == .walkthroughPaused, GuideTour.wordCount(text) <= 6 {
                if GuideTour.wantsToContinue(text) {
                    tour.stop = .walkthrough
                    publish(tour)
                    Trace.line("guide tour v2 walkthrough continues")
                    tour.trace?.event("walkthrough_continues", ["step": .int(tour.walkthroughIndex + 1)])
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        await self.walkthroughOn(tour)
                    }
                    return GuideTour.continueLine
                }
                if GuideTour.wantsToMoveOn(text) {
                    Trace.line("guide tour v2 walkthrough skipped")
                    tour.trace?.pendingOutcome = "skipped"
                    tour.trace?.event("walkthrough_skipped", ["step": .int(tour.walkthroughIndex + 1)])
                    await stopReplayWalk(tour)
                    tour.walkthroughDone = true
                    Task { await self.nextBoardAfterReplay(tour) }
                    return Self.okayLine
                }
            }
            if tour.stop == .walkthrough {
                tour.stop = .walkthroughPaused
                save(tour)
                publish(tour)
                await stopReplayWalk(tour)
                Trace.line("guide tour v2 walkthrough interrupted at step \(tour.walkthroughIndex + 1)")
                tour.trace?.event("walkthrough_interrupted", ["source": .string(source.rawValue),
                                                              "step": .int(tour.walkthroughIndex + 1)])
                nudgeIfStalled(tour, since: tour.lastTurn, paused: .walkthroughPaused)
            }
            return nil
        case .features:
            return featureTurn(tour, text: text)
        case .agentOffer, .brief, .sessions:
            return nil
        case .waiting, .done:
            return nil
        }
    }

    private func traceTurn(_ tour: Tour, source: Decide.TurnSource) {
        guard let trace = tour.trace else { return }
        let stop = tour.stop.traceName
        guard let op = TurnTracing.current else {
            trace.event("turn", ["source": .string(source.rawValue), "op": .string("unknown")])
            return
        }
        TurnTracing.note(op, ["guide_tour.trace_id": .string(trace.traceID), "guide_tour.stop": .string(stop)])
        let started = Date()
        let parent = trace.stopSpanID
        Task { [weak trace] in
            try? await Task.sleep(for: .seconds(6))
            guard let trace else { return }
            var attributes = TurnTracing.noted(op).filter { $0.key.hasPrefix("guide.") }
            attributes["turn.op"] = .string(op.uuidString)
            attributes["turn.source"] = .string(source.rawValue)
            attributes["guide_tour.stop"] = .string(stop)
            trace.child("turn", start: started, end: started, attributes: attributes,
                        links: [GuideTourTrace.link(toTurn: op)], parent: parent)
        }
    }

    // MARK: - The tour's own questions, answered through Jev

    enum NextChoice: CustomStringConvertible {
        case continueChat, otherChat, folder, freshInFolder, session(RecentAgentSession)
        case folderNamed(URL), otherFolder, openBoard(UUID)

        var description: String {
            switch self {
            case .continueChat: "continue_chat"
            case .otherChat: "other_chat"
            case .folder: "new_board"
            case .freshInFolder: "fresh_in_folder"
            case .session: "session"
            case .folderNamed: "new_board_in_folder"
            case .otherFolder: "other_folder"
            case .openBoard: "open_board"
            }
        }
    }

    /// Held for Jev as the dispatch sheet is. Nil when the tour asks nothing on this board.
    func question(boardID: UUID) -> Decide.GuideQuestion? {
        guard let tour = tours[boardID] else { return nil }
        switch tour.stop {
        case .agentOffer:
            guard let agent = tour.agent else { return nil }
            return .init(kind: .agentOffer, asked: Self.offerLine(agent.name), acceptLine: Self.lookingLine(agent.name),
                         declineLine: Self.declineLine)
        case .sessions:
            let asked = tour.chosenFolder.map {
                Self.folderChatsLine(count: tour.folderSessions.count, folder: URL(fileURLWithPath: $0).lastPathComponent)
            } ?? tour.nextBoardAsked ?? Self.nextBoardLine(canContinue: canContinue(tour))
            return .init(kind: .pickBoard, asked: asked,
                         options: boardOptions(tour).map(\.option), acceptLine: Self.okayLine, declineLine: "")
        case .optionKey, .walk, .walkPaused, .brief, .features, .waiting, .walkthrough, .walkthroughPaused, .done:
            return nil
        }
    }

    /// False when the tour no longer asks it.
    func answer(boardID: UUID, _ answer: Decide.GuideAnswer) -> Bool {
        guard let tour = tours[boardID] else { return false }
        Trace.line("guide tour v2 answer=\(Decide.Action.guide(answer).traceName) stop=\(tour.stop)")
        let stopAsked = tour.stop.traceName
        let applied = apply(answer, tour: tour, boardID: boardID)
        var attributes: [String: ProductEventValue] = [
            "answer": .string(Decide.Action.guide(answer).traceName), "applied": .bool(applied),
            "stop": .string(stopAsked)]
        if let op = TurnTracing.current {
            attributes["op"] = .string(op.uuidString)
            TurnTracing.note(op, ["guide.answer_applied": .bool(applied)])
        }
        tour.trace?.event("answer", attributes)
        return applied
    }

    private func apply(_ answer: Decide.GuideAnswer, tour: Tour, boardID: UUID) -> Bool {
        switch answer {
        case .accept(.agentOffer):
            guard tour.stop == .agentOffer else { return false }
            findChat(tour)
        case .decline(.agentOffer):
            guard tour.stop == .agentOffer else { return false }
            Trace.line("guide tour v2 agent offer declined")
            cancelChatPrep(tour, reason: "declined")
            tour.trace?.pendingOutcome = "skipped"
            tour.trace?.set("guide_tour.skip_reason", .string("declined"))
            tour.stop = .features
            save(tour)
            publish(tour)
            Task { await self.toFeatures(tour) }
        case let .pick(key):
            guard tour.stop == .sessions,
                  let choice = boardOptions(tour).first(where: { $0.option.key == key })?.choice else { return false }
            Trace.line("guide tour v2 close choice=\(choice) by=voice")
            tour.trace?.event("next_board", ["choice": .string(choice.description), "source": .string("voice")])
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                // No folder named opens the folder chooser at once.
                await self.nextBoard(choice, tour: tour)
            }
        case .accept(.pickBoard), .decline(.pickBoard):
            return false
        }
        return true
    }

    private func boardOptions(_ tour: Tour) -> [(option: JevAnswers.Option, choice: NextChoice)] {
        var options: [(option: JevAnswers.Option, choice: NextChoice)] = []
        let names = Dictionary(tour.agents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        if let folder = tour.chosenFolder {
            let name = URL(fileURLWithPath: folder).lastPathComponent
            options.append((.init(key: "start_fresh", label: "Start fresh: a blank board in \(name)"), .freshInFolder))
            for session in tour.folderSessions {
                let agent = names[session.harness] ?? session.harness.rawValue
                let key = "session_\(session.harness.rawValue)_\(session.id.prefix(8))"
                options.append((.init(key: key, label: "Carry on with the \(agent) chat \"\(session.title.prefix(80))\""),
                                .session(session)))
            }
            return options
        }
        let folders = recentFolders(tour)
        if tour.askingFolder {
            for (index, folder) in folders.enumerated() {
                options.append((.init(key: "new_in_\(index + 1)",
                                      label: "The folder \(folder.lastPathComponent): a new board there"),
                                .folderNamed(folder)))
            }
            options.append((.init(key: "other_folder",
                                  label: "Another folder, or the folder picker: choose a folder on this Mac"),
                            .otherFolder))
            return options
        }
        if canContinue(tour) {
            options.append((.init(key: "continue_chat",
                                  label: "Back to the replay: carry on with this chat on its board "
                                    + "(\(tour.script?.title.prefix(80) ?? ""))"),
                            .continueChat))
        }
        options.append((.init(key: "other_chat", label: "Pick another of my recent chats, from the list"),
                        .otherChat))
        // A new board and a new session are the same thing here.
        options.append((.init(key: "new_board",
                              label: "Start a new board or a new session, with no folder named"), .folder))
        for (index, folder) in folders.enumerated() {
            options.append((.init(key: "new_in_\(index + 1)",
                                  label: "Start a new board or a new session in the folder \(folder.lastPathComponent)"),
                            .folderNamed(folder)))
        }
        for (index, board) in recentBoards(tour).enumerated() {
            options.append((.init(key: "open_board_\(index + 1)", label: "Open the board \"\(board.name.prefix(80))\""),
                            .openBoard(board.id)))
        }
        let sessions = pickers[tour.boardID]?.sessions
        let shown = sessions?.shown ?? []
        let candidates = shown.isEmpty ? (sessions?.newest).map { [$0] } ?? [] : shown
        for (index, session) in candidates.enumerated() {
            let agent = names[session.harness] ?? session.harness.rawValue
            let folder = URL(fileURLWithPath: session.cwd).lastPathComponent
            let label = "Continue the \(agent) session \"\(session.title.prefix(80))\" in \(folder)"
                + (index == 0 ? " (the most recent one)" : "")
            let key = "session_\(session.harness.rawValue)_\(session.id.prefix(8))"
            options.append((.init(key: key, label: label), .session(session)))
        }
        return options
    }

    private func recentFolders(_ tour: Tour) -> [URL] {
        let sessions = pickers[tour.boardID]?.sessions
        let shown = sessions?.shown ?? []
        let candidates = shown.isEmpty ? (sessions?.newest).map { [$0] } ?? [] : shown
        var seen = Set<String>()
        var folders: [URL] = []
        for session in candidates {
            let url = URL(fileURLWithPath: session.cwd).standardizedFileURL
            guard !url.path.contains("/.canvas-mac/"), seen.insert(url.path).inserted else { continue }
            folders.append(url)
        }
        return Array(folders.prefix(3))
    }

    private func recentBoards(_ tour: Tour) -> [Board] {
        let skip = Set([tour.boardID] + (tour.replayBoardID.map { [$0] } ?? []))
        let boards = app?.manager.boards ?? []
        return Array(boards.filter { !$0.isArchived && !skip.contains($0.id) && !$0.cwd.contains("/.canvas-mac/") }
            .sorted { $0.lastActivity > $1.lastActivity }.prefix(4))
    }

    private func openRecentBoard(_ tour: Tour, id: UUID) async {
        guard let app, let board = app.manager.boards.first(where: { $0.id == id }) else { return }
        completed("open_board", boardID: tour.boardID)
        app.manager.selectedSessionID = id.uuidString
        for _ in 0..<50 {
            let status = app.voice.conversation.status
            if status == .idle || status == .failed { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let session = app.session(for: board) else { return }
        await app.voice.startConversation(session: session, repoPath: session.cwd)
    }

    private func canContinue(_ tour: Tour) -> Bool {
        guard let id = tour.replayBoardID, tour.record != nil else { return false }
        return app?.manager.boards.contains(where: { $0.id == id }) ?? false
    }

    private func openReplayFromWait(_ tour: Tour) {
        // The card reacts and the board opens at once; the call starts behind it.
        guard !tour.openingReplay else {
            Trace.line("guide tour v2 replay ready card pressed again; already opening")
            return
        }
        // The call starts behind the walkthrough, which narrates through the tour's own speaker; a cold call start took ~9 s.
        tour.openingReplay = true
        let pressed = Date()
        Trace.line("guide tour v2 replay ready card pressed; walkthrough now, the call starts behind it")
        tour.trace?.event("replay_ready_pressed")
        refreshReplayCTA(tour)
        Task {
            let live = await self.startCall(tour, select: false)
            Trace.line("guide tour v2 call started from the replay card live=\(live)"
                       + " ms=\(Int(Date().timeIntervalSince(pressed) * 1000))")
            if !live {
                tour.openingReplay = false
                self.refreshReplayCTA(tour)
            }
        }
        Task {
            guard self.tours[tour.boardID] === tour, tour.stop == .waiting else { return }
            await self.startWalkthrough(tour, pressedAt: pressed)
        }
    }

    /// False when the island is not this tour's.
    func idleClick(islandID: String, words: String) async -> Bool {
        guard islandID.hasPrefix("guide-"), let app,
              let tour = tours.values.first(where: {
                  app.canvasRegistry.coordinator(for: $0.boardID)?.document[islandID] != nil
              }) else { return false }
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        Trace.line("guide tour v2 click while the conversation is not live island=\(islandID) "
                   + "words=\(text.prefix(40)) stop=\(tour.stop)")
        tour.trace?.event("idle_click", ["island": .string(islandID)])
        if text == Self.replayReadyLabel, tour.stop != .waiting {
            Task { await self.showReplayPressed(tour, source: "card") }
            return true
        }
        if text == Self.replayReadyLabel {
            openReplayFromWait(tour)
            return true
        }
        await say(Self.resumeLine, key: "resume", tour: tour)
        return true
    }

    // MARK: - Stop 3: the agent offer, the chat and its replay

    /// One yes reads and rates the newest chats, then sends the picked chat's replay brief.
    private func findChat(_ tour: Tour) {
        guard let agent = tour.agent else { return }
        tour.stop = .brief
        tour.replayWanted = true
        save(tour)
        publish(tour)
        Task {
            // The search started with the walk; wait for it if still running.
            let yes = Date()
            let ready = tour.chatPrepDone
            let startedEarly = tour.chatPrep != nil
            guard let search = self.prepareChat(tour) else { return }
            let prep = await search.value
            let waited = Int(Date().timeIntervalSince(yes) * 1000)
            Trace.line("guide tour v2 chat prep at yes ready=\(ready) started_with_walk=\(startedEarly) "
                       + "waited_ms=\(waited) search_ms=\(prep.ms) line_worded=\(prep.worded != nil)")
            tour.trace?.event("chat_prep_at_yes", ["ready": .bool(ready), "waited_ms": .int(waited),
                                                    "search_ms": .int(prep.ms)])
            let moment = prep.moment
            let fallback = prep.fallback
            guard self.tours[tour.boardID] === tour, tour.stop == .brief else { return }
            guard let digest = moment?.digest ?? fallback?.digest else {
                self.giveUpReplay(tour, reason: "no_chat")
                await self.say(Self.noChatLine, key: "no_chat", tour: tour)
                await self.toFeatures(tour)
                return
            }
            tour.picked = PickedChat(agent: digest.agent, sessionID: digest.sessionID, cwd: digest.cwd,
                                     title: digest.title)
            guard let brief = try? ChatReplay.writeScriptBrief(for: digest, moment: moment?.moment),
                  self.openBrief(tour, text: brief) else {
                Trace.line("guide tour v2 job not sent: the brief did not open")
                self.traceAgentSend(tour, ok: false, error: "brief_not_opened")
                self.giveUpReplay(tour, reason: "brief_not_opened")
                await self.say(Self.briefNotSentLine, key: "brief_not_sent", tour: tour)
                await self.toFeatures(tour)
                return
            }
            // The brief's moment is worded by the voice model; worded again here only if the early wording failed.
            let composeStarted = Date()
            let early = prep.worded
            let composing = Task { () -> String? in
                if let early { return early }
                return await GuideLineComposer.line(instructions: Self.briefInstructions(agent.name),
                                                    message: "Say it now.", timeout: .seconds(5))
            }
            // The brief's composed wording lands before it is sent.
            try? await Task.sleep(for: .milliseconds(800))
            guard self.tours[tour.boardID] === tour, tour.stop == .brief else { return }
            // The brief stays framed while the sending line plays; only then is it sent.
            if let id = tour.briefID, let coordinator = self.app?.canvasRegistry.coordinator(for: tour.boardID) {
                // Framed when its line starts, not before.
                tour.revealOnLine["brief", default: []].append(id)
                tour.revealOnLine["sending", default: []].append(id)
                Trace.line("guide tour v2 camera show brief waits for its line id=\(id) "
                           + "frame=\(coordinator.document[id]?.frame.debugDescription ?? "none")")
            }
            let worded = await composing.value
            Trace.line("guide tour v2 brief line worded=\(worded != nil) early=\(early != nil) "
                       + "ms=\(Int(Date().timeIntervalSince(composeStarted) * 1000))")
            guard self.tours[tour.boardID] === tour, tour.stop == .brief else { return }
            if tour.handOffLine == nil {
                let name = agent.name
                tour.handOffLine = Task {
                    await GuideLineComposer.line(instructions: Self.handOffInstructions(name),
                                                 message: "Say it now.", timeout: .seconds(4))
                }
            }
            self.prepareAppsLine(tour)
            if let worded {
                await self.say(worded, key: "brief", tour: tour)
            } else {
                await self.say(Self.sendingLine(agent.name), key: "sending", tour: tour)
            }
            tour.revealOnLine["brief"] = nil
            tour.revealOnLine["sending"] = nil
            guard self.tours[tour.boardID] === tour, tour.stop == .brief else { return }
            let sent = self.sendBrief(tour)
            if !sent {
                Trace.line("guide tour v2 job not sent")
                self.giveUpReplay(tour, reason: "brief_not_sent")
            }
            self.traceAgentSend(tour, ok: sent, error: sent ? nil : "brief_not_sent")
            guard sent else {
                await self.say(Self.briefNotSentLine, key: "brief_not_sent", tour: tour)
                await self.toFeatures(tour)
                return
            }
            let briefEnded = Date()
            let handOff = await tour.handOffLine?.value
            tour.handOffLine = nil
            Trace.line("guide tour v2 hand-off line worded=\(handOff != nil)"
                       + " gap_ms=\(Int(Date().timeIntervalSince(briefEnded) * 1000))")
            guard self.tours[tour.boardID] === tour, tour.stop == .brief else { return }
            await self.say(handOff ?? Self.handOffFallbackLine(agent.name), key: "hand_off", tour: tour)
            tour.handOffEndedAt = Date()
            await self.toFeatures(tour)
        }
    }

    struct ChatPrep: Sendable {
        var moment: (digest: ChatDigest, moment: ReplayMoment)?
        var fallback: RatedChat?
        /// Nil when wording failed.
        var worded: String?
        var ms: Int
    }

    /// Once per tour; returns the running search if any. Touches nothing on the board.
    @discardableResult
    private func prepareChat(_ tour: Tour) -> Task<ChatPrep, Never>? {
        if let running = tour.chatPrep { return running }
        guard let agent = tour.agent else { return nil }
        tour.chatPrepDone = false
        Trace.line("guide tour v2 chat prep started stop=\(tour.stop.traceName)")
        let task = Task { [weak self, weak tour] () -> ChatPrep in
            let started = Date()
            async let wording = GuideLineComposer.line(instructions: Self.briefInstructions(agent.name),
                                                       message: "Say it now.", timeout: .seconds(5))
            let digests = await ChatReplay.collect(agent: agent.id)
            let rating = Task { await ChatReplay.rate(digests) }
            let moment = await ChatReplayMoment.pick(digests)
            let rated = moment == nil ? await rating.value : []
            if moment != nil { rating.cancel() }
            let fallback = ChatReplay.pick(rated)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let worded = await wording
            if !Task.isCancelled {
                Trace.line("guide tour v2 chat picked by=\(moment != nil ? "moment" : fallback == nil ? "none" : "rating") "
                           + "session=\(moment?.digest.sessionID ?? fallback?.digest.sessionID ?? "none") "
                           + "turns=\(moment?.moment.turns.map(String.init).joined(separator: ",") ?? "-") "
                           + "why=\"\(moment?.moment.why ?? "")\" ms=\(ms)")
                Trace.line("guide tour v2 chats rated agent=\(agent.id.rawValue) "
                           + "count=\(moment != nil ? digests.count : rated.count) "
                           + "top=\(fallback.map { String(format: "%.2f", $0.total) } ?? "none") ms=\(ms) "
                           + "line_worded=\(worded != nil) total_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                tour?.trace?.event("chat_rated", [
                    "count": .int(moment != nil ? digests.count : rated.count),
                    "top_score": .double(fallback?.total ?? 0), "ms": .int(ms),
                    "source": .string(moment != nil ? "moment" : fallback?.source.rawValue ?? "none"),
                    "agent": .string(agent.id.rawValue)])
            }
            if let tour, self?.tours[tour.boardID] === tour { tour.chatPrepDone = true }
            return ChatPrep(moment: moment, fallback: fallback, worded: worded, ms: ms)
        }
        tour.chatPrep = task
        return task
    }

    private func cancelChatPrep(_ tour: Tour, reason: String) {
        guard let task = tour.chatPrep else { return }
        Trace.line("guide tour v2 chat prep dropped reason=\(reason) ready=\(tour.chatPrepDone)")
        task.cancel()
        tour.chatPrep = nil
        tour.chatPrepDone = false
    }

    private func giveUpReplay(_ tour: Tour, reason: String) {
        guard !tour.replayUnavailable else { return }
        tour.replayUnavailable = true
        tour.replayRunning = false
        save(tour)
        publish(tour)
        Trace.line("guide tour v2 chat replay given up reason=\(reason)")
        tour.trace?.event("chat_replay_given_up", ["reason": .string(reason)])
        tour.trace?.set("guide_tour.replay_skip_reason", .string(reason))
    }

    /// `error` is a fixed class.
    private func traceAgentSend(_ tour: Tour, ok: Bool, error: String?) {
        guard let trace = tour.trace else { return }
        let agent = tour.agent?.id.rawValue ?? "none"
        var attributes: [String: ProductEventValue] = ["agent": .string(agent), "ok": .bool(ok)]
        if let error { attributes["error_class"] = .string(error) }
        trace.event("agent_send", attributes)
        ProductAnalytics.shared.guideTourAgentSent(traceID: trace.traceID, ok: ok, agent: agent)
    }

    /// Never the result's words.
    private func traceJob(_ tour: Tour, runID: UUID?, outcome: String, error: String? = nil) {
        guard let trace = tour.trace else { return }
        let sent = tour.jobSentAt ?? Date()
        var attributes: [String: ProductEventValue] = [
            "agent": .string(tour.agent?.id.rawValue ?? "none"), "job.outcome": .string(outcome),
            "job.ms_to_result": .int(Int(Date().timeIntervalSince(sent) * 1000)),
            "guide_tour.stop_at_result": .string(tour.stop.traceName)]
        if let runID { attributes["job.run_id"] = .string(runID.uuidString.lowercased()) }
        if let error { attributes["job.error_class"] = .string(error) }
        trace.child("agent_job", start: sent, attributes: attributes, error: error)
    }

    static func errorClass(_ reason: String) -> String {
        let text = reason.lowercased()
        if text.contains("timed out") || text.contains("timeout") { return "timeout" }
        if text.contains("sign in") || text.contains("signed in") || text.contains("log in")
            || text.contains("auth") || text.contains("401") { return "auth" }
        if text.contains("rate") || text.contains("limit") || text.contains("429") { return "limit" }
        if text.contains("not found") || text.contains("no such") { return "not_found" }
        if text.contains("cancel") { return "cancelled" }
        if text.contains("network") || text.contains("connection") || text.contains("offline") { return "network" }
        return "other"
    }

    private func openBrief(_ tour: Tour, text: String) -> Bool {
        guard let app, let agent = tour.agent,
              let board = app.manager.boards.first(where: { $0.id == tour.boardID }),
              let session = app.session(for: board) else { return false }
        // The doc shows exactly what the agent gets.
        guard let confirmed = ConfirmedBrief.reviewed(markdown: text),
              app.presentEditableBrief(session: session, confirmed: confirmed, verb: agent.id,
                                         verbIsChosen: true, title: ChatReplayScript.readableBriefTitle),
              let id = app.briefOrigins.first(where: { $0.value.1.operationID == confirmed.operationID })?.key
        else {
            Trace.line("guide tour v2 brief not opened")
            return false
        }
        tour.briefID = id
        tour.briefText = text
        save(tour)
        publish(tour)
        Trace.line("guide tour v2 brief opened id=\(id) agent=\(agent.id.rawValue)")
        return true
    }

    /// The one job the tour lets out; it runs in the background while the tour goes on.
    @discardableResult
    private func sendBrief(_ tour: Tour) -> Bool {
        guard let app, let id = tour.briefID,
              let canvas = app.canvasRegistry.coordinator(for: tour.boardID),
              let doc = canvas.editableDocument(id) else { return false }
        tour.briefText = doc.markdown
        // The working island's mint shifts the conversation row; the hand-off puts the brief back here.
        let briefFrame = canvas.document[id]?.frame
        ChatReplayBoards.shared.expectScriptJob(brief: doc.markdown)
        app.performBriefAction(id, action: "send", boardID: tour.boardID)
        Trace.line("guide tour v2 brief sent id=\(id)")
        // A sent brief must not keep writing focus, or later speech is dictated into it.
        if canvas.writingFocus == id {
            canvas.setWritingFocus(nil)
            Trace.line("guide tour v2 brief writing focus cleared id=\(id)")
        }
        tour.jobSentAt = Date()
        watchJob(tour, briefID: id, briefFrame: briefFrame)
        watchStepsFile(tour)
        return true
    }

    /// The agent appends each step to a file as it decides it, so each step is drawn as it lands.
    private func watchStepsFile(_ tour: Tour) {
        guard let picked = tour.picked else { return }
        ChatReplayBoards.shared.setScriptJobHeadline(nil)
        let file = ReplayStepsFile(url: ChatReplayScript.stepsFile(sessionID: picked.sessionID))
        tour.stepsFile = file
        file.start { [weak self] line in self?.streamed(tour, line) }
    }

    private func msSinceDispatch(_ tour: Tour) -> Int {
        Int(Date().timeIntervalSince(tour.jobSentAt ?? Date()) * 1000)
    }

    private func streamed(_ tour: Tour, _ line: ChatReplayScript.StreamLine) {
        guard tours[tour.boardID] === tour, !tour.replayUnavailable, let picked = tour.picked else { return }
        let feed: ReplayStepFeed
        if let existing = tour.feed { feed = existing } else { feed = ReplayStepFeed(); tour.feed = feed }
        guard !feed.finished else { return }
        switch line {
        case let .header(header):
            guard tour.streamHeader == nil else { return }
            tour.streamHeader = header
            feed.total = header.steps
            Trace.line("chat replay steps header streamed steps=\(header.steps) ms_since_dispatch=\(msSinceDispatch(tour))")
        case let .step(n, step):
            if let n, n != feed.steps.count + 1 {
                Trace.line("chat replay step line skipped n=\(n) expected=\(feed.steps.count + 1)")
                return
            }
            feed.append(step)
            Trace.line("chat replay step streamed n=\(feed.steps.count) ms_since_dispatch=\(msSinceDispatch(tour))"
                       + " visual_because=\"\(step.visualBecause ?? "-")\"")
            tour.trace?.event("chat_replay_step_streamed", ["n": .int(feed.steps.count),
                                                            "ms_since_dispatch": .int(msSinceDispatch(tour))])
        }
        // The file is the source of truth: once it holds the header's count, the replay ends when those steps are drawn.
        if let total = feed.total, total > 0, feed.steps.count >= total, !tour.streamComplete {
            tour.streamComplete = true
            tour.stepsFile?.stop()
            feed.finish()
            if let runID = tour.jobRunID { ChatReplayBoards.shared.markScriptStreamComplete(runID) }
            Trace.line("chat replay stream complete steps=\(total) ms_since_dispatch=\(msSinceDispatch(tour)): "
                       + "ready once drawn, the final answer is not waited for")
            tour.trace?.event("chat_replay_stream_complete", ["steps": .int(total),
                                                              "ms_since_dispatch": .int(msSinceDispatch(tour))])
        }
        tour.script = ReplayScript(sessionID: picked.sessionID, title: tour.streamHeader?.title ?? picked.title,
                                   pickedBecause: tour.streamHeader?.pickedBecause ?? "", steps: feed.steps)
        save(tour)
        guard tour.replayBoardID == nil, !tour.makingReplayBoard, let script = tour.script else { return }
        tour.makingReplayBoard = true
        Task {
            let made = await self.makeReplayBoard(tour, script: script)
            tour.makingReplayBoard = false
            guard made else {
                self.replayFailed(tour, reason: "board_not_made")
                return
            }
            self.runReplay(tour)
        }
    }

    /// The brief stays put, the working island goes beside it, and the camera moves to it.
    private func showWorkingBesideBrief(_ tour: Tour, briefID: SurfaceID, briefFrame: BoardRect?,
                                        workingID: String) async {
        guard let app else { return }
        var coordinator = app.canvasRegistry.coordinator(for: tour.boardID)
        for _ in 0..<25 where coordinator?.document[workingID] == nil {
            try? await Task.sleep(for: .milliseconds(200))
            coordinator = app.canvasRegistry.coordinator(for: tour.boardID)
        }
        guard tours[tour.boardID] === tour, let coordinator, let working = coordinator.document[workingID],
              let brief = coordinator.document[briefID] else {
            Trace.line("guide tour v2 hand-off view skipped: working=\(workingID) not on the board")
            return
        }
        let briefHome = briefFrame ?? brief.frame
        Trace.line("guide tour v2 hand-off brief frame=\(brief.frame) framed_at=\(briefHome) "
                   + "working frame=\(working.frame)")
        if brief.frame.origin != briefHome.origin {
            // The mint moved the brief right; swap them so the brief stays where the person was looking.
            let slot = brief.frame.origin
            coordinator.moveIsland(briefID, to: briefHome.origin, cause: "guide_tour_hand_off")
            coordinator.moveIsland(workingID, to: slot, cause: "guide_tour_hand_off")
        } else if working.frame.intersects(brief.frame) {
            let others = coordinator.document.objects.values
                .filter { $0.kind == .island && $0.id != workingID && !$0.hidden }.map(\.frame)
            let beside = IslandPlacer.place(size: working.frame.size, parent: brief.frame, occupied: others)
            coordinator.moveIsland(workingID, to: beside.origin, cause: "guide_tour_hand_off")
        }
        let shown = coordinator.showRequested(Address(surface: workingID))
        Trace.line("guide tour v2 camera show working id=\(workingID) shown=\(shown) "
                   + "frame=\(coordinator.document[workingID]?.frame.debugDescription ?? "none") "
                   + "brief=\(coordinator.document[briefID]?.frame.debugDescription ?? "none")")
        tour.trace?.event("hand_off_view", ["shown": .bool(shown)])
    }

    private func watchJob(_ tour: Tour, briefID: SurfaceID, briefFrame: BoardRect?) {
        Task {
            guard let app else { return }
            var runID: UUID?
            for _ in 0..<300 where runID == nil {
                runID = app.canvasRegistry.coordinator(for: tour.boardID)?.editableDocument(briefID)?.sent?.runID
                if runID == nil { try? await Task.sleep(for: .milliseconds(200)) }
            }
            guard let runID else {
                Trace.line("guide tour v2 job did not start")
                self.traceJob(tour, runID: nil, outcome: "did_not_start")
                self.replayFailed(tour, reason: "job_did_not_start")
                return
            }
            tour.jobRunID = runID
            if tour.streamComplete { ChatReplayBoards.shared.markScriptStreamComplete(runID) }
            // Its answer is the script: not authored into the working island or announced.
            ChatReplayBoards.shared.markScriptJob(runID)
            save(tour)
            if let run = app.manager.lookups.runs.first(where: { $0.id == runID }) {
                await self.showWorkingBesideBrief(tour, briefID: briefID, briefFrame: briefFrame,
                                                  workingID: WorkRun.workingIslandID(for: run))
            }
            tour.trace?.event("agent_job_started", ["run_id": .string(runID.uuidString.lowercased()),
                                                    "ms_since_send": .int(Int(Date().timeIntervalSince(
                                                        tour.jobSentAt ?? Date()) * 1000))])
            while true {
                guard let run = app.manager.lookups.runs.first(where: { $0.id == runID }) else {
                    self.traceJob(tour, runID: runID, outcome: "gone")
                    self.replayFailed(tour, reason: "job_gone")
                    return
                }
                if tour.resultIslandID == nil {
                    tour.resultIslandID = WorkRun.workingIslandID(for: run)
                }
                switch run.state {
                case let .answered(answer):
                    tour.jobFinished = true
                    save(tour)
                    publish(tour)
                    Trace.line("guide tour v2 job answered stop=\(tour.stop)")
                    self.traceJob(tour, runID: runID, outcome: "answered")
                    await self.scriptLanded(tour, report: Self.reportText(answer))
                    if tour.replayDone, !tour.walkthroughDone { self.setJobStatus(tour, ChatReplayBoards.readyLine) }
                    return
                case let .failed(reason):
                    tour.jobFailed = reason
                    Trace.line("guide tour v2 job failed: \(reason)")
                    self.traceJob(tour, runID: runID, outcome: "failed", error: Self.errorClass(reason))
                    self.replayFailed(tour, reason: "job_failed")
                    return
                case .cancelled:
                    tour.jobFailed = "it was cancelled"
                    self.traceJob(tour, runID: runID, outcome: "cancelled")
                    self.replayFailed(tour, reason: "job_cancelled")
                    return
                case .queued, .running:
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private static func reportText(_ answer: LookupAnswer) -> String {
        let fields = [answer.detail, answer.facts, answer.records, answer.spoken]
        return fields.first { $0.contains("\"steps\"") } ?? (answer.detail.isEmpty ? answer.spoken : answer.detail)
    }

    private func scriptLanded(_ tour: Tour, report: String) async {
        guard let app, tours[tour.boardID] === tour else { return }
        if let file = tour.stepsFile {
            file.stop()
            for line in file.readNewLines() {
                if let parsed = ChatReplayScript.streamLine(line) { streamed(tour, parsed) }
            }
        }
        let board = app.manager.boards.first { $0.id == tour.boardID }
        let script = await ChatReplay.parseScript(report, board: board)
        tour.trace?.event("chat_script", ["ok": .bool(script != nil), "steps": .int(script?.steps.count ?? 0)])
        // The stream was complete first: the answer only fills what it lacked; no step is redrawn.
        if tour.streamComplete, let feed = tour.feed {
            let header = tour.streamHeader
            var filled: [String] = []
            if let script, let current = tour.script {
                let title = (header?.title ?? "").isEmpty && !script.title.isEmpty ? script.title : current.title
                let because = current.pickedBecause.isEmpty ? script.pickedBecause : current.pickedBecause
                if title != current.title { filled.append("title") }
                if because != current.pickedBecause { filled.append("picked_because") }
                tour.script = ReplayScript(sessionID: current.sessionID, title: title, pickedBecause: because,
                                           steps: current.steps)
            }
            Trace.line("chat replay final answer after the stream was complete streamed=\(feed.steps.count)"
                       + " final_steps=\(script?.steps.count ?? 0) final_ok=\(script != nil)"
                       + " filled=\(filled.isEmpty ? "none" : filled.joined(separator: ",")) redrawn=0")
            save(tour)
            publish(tour)
            return
        }
        if let feed = tour.feed, !feed.steps.isEmpty || tour.replayBoardID != nil || tour.makingReplayBoard {
            let streamedCount = feed.steps.count
            if let script {
                for step in script.steps.dropFirst(streamedCount) { feed.append(step) }
                tour.script = ReplayScript(
                    sessionID: script.sessionID, title: tour.script?.title ?? script.title,
                    pickedBecause: script.pickedBecause.isEmpty ? (tour.script?.pickedBecause ?? "") : script.pickedBecause,
                    steps: feed.steps)
            }
            feed.finish()
            Trace.line("chat replay script landed streamed=\(streamedCount) from_final=\(feed.steps.count - streamedCount)"
                       + " final_ok=\(script != nil)")
            save(tour)
            publish(tour)
            if feed.steps.isEmpty { replayFailed(tour, reason: "script_invalid") }
            return
        }
        guard let script else {
            replayFailed(tour, reason: "script_invalid")
            return
        }
        Trace.line("chat replay script landed streamed=0 from_final=\(script.steps.count)")
        let feed = ReplayStepFeed()
        feed.total = script.steps.count
        script.steps.forEach(feed.append)
        feed.finish()
        tour.feed = feed
        tour.script = script
        save(tour)
        publish(tour)
        guard await makeReplayBoard(tour, script: script) else {
            replayFailed(tour, reason: "board_not_made")
            return
        }
        runReplay(tour)
    }

    /// Named "<title> on Bicycle" with no automatic rename, continuing the chat's session, not selected.
    private func makeReplayBoard(_ tour: Tour, script: ReplayScript) async -> Bool {
        guard let app, let picked = tour.picked else { return false }
        let found = await OffPool.run {
            RecentAgentSessions.newest(30, harnesses: [picked.agent]).first { $0.id == picked.sessionID }
        }
        let session = found ?? RecentAgentSession(harness: picked.agent, id: picked.sessionID, cwd: picked.cwd,
                                                  title: picked.title, lastActivity: Date(),
                                                  location: URL(fileURLWithPath: picked.cwd))
        let resumed = await OffPool.run { ResumedSession.read(session) }
        guard tours[tour.boardID] === tour else { return false }
        let name = String(script.title.prefix(60)) + " on Bicycle"
        let template = Board.headless(name: name, cwd: session.cwd, agent: session.harness)
        let board = app.createBoard(name: template.name, cwd: template.cwd, target: template.target,
                                    source: "guide_tour_replay", resuming: resumed, selects: false)
        ChatReplayBoards.shared.begin(board.id)
        Self.rememberReplayBoard(board.id)
        // Its steps' work says nothing on the tour's call.
        ChatReplayBoards.shared.setQuiet(board.id, true)
        // Nothing from the replay shows before the segments end.
        if !tour.featuresDone, tour.stop != .walkthrough, tour.stop != .waiting {
            app.railHeldBoards.insert(board.id)
            Trace.line("guide tour v2 replay board held out of the sidebar stop=\(tour.stop.traceName)")
        }
        tour.replayBoardID = board.id
        save(tour)
        Trace.line("guide tour v2 replay board made board=\(board.id.uuidString.prefix(8)) "
                   + "session_found=\(found != nil)")
        // The agent's working island stays open on the tour board.
        tour.trace?.event("replay_board_made", ["session_found": .bool(found != nil)])
        return true
    }

    private func runReplay(_ tour: Tour) {
        guard let app, let script = tour.script, let boardID = tour.replayBoardID, !tour.replayRunning else { return }
        let feed: ReplayStepFeed
        if let existing = tour.feed { feed = existing } else {
            feed = ReplayStepFeed()
            feed.total = script.steps.count
            script.steps.forEach(feed.append)
            feed.finish()
            tour.feed = feed
        }
        tour.liveSteps = []
        tour.replayDone = false
        tour.landedEarly = false
        tour.replayRunning = true
        tour.replayStarted = Date()
        publish(tour)
        ChatReplayBoards.shared.observeAuthoringRepairs { [weak self] board in
            Task { @MainActor in self?.authoringRepairStarted(onBoard: board) }
        }
        Task {
            let replay = ChatReplay(model: app)
            let record = await replay.replay(feed: feed, onBoard: boardID) { [weak self, weak trace = tour.trace] progress in
                if case let .stepStarted(index, total) = progress {
                    tour.replayStepIndex = index
                    let title = feed.steps.indices.contains(index - 1) ? feed.steps[index - 1].person : ""
                    self?.setJobStatus(tour, ChatReplayBoards.drawingLine(step: index, of: total, title: title))
                    Trace.line("guide tour v2 replay step \(index) of \(total) started")
                }
                if case let .stepFinished(step) = progress {
                    Trace.line("guide tour v2 replay step \(step.index) finished ms=\(step.milliseconds)"
                               + " islands=\(step.islandIDs.count) failure=\(Self.replayFailureClass(step.failure))")
                }
                guard case let .stepFinished(step) = progress else { return }
                tour.lastStepDrawnAt = Date()
                tour.liveSteps.append(step)
                self?.arrangeReplayStep(tour, step, boardID: boardID)
                if tour.record != nil {
                    tour.record?.steps = tour.liveSteps
                } else if Self.showsSomething(step) {
                    tour.record = ReplayRecord(boardID: boardID, sessionID: script.sessionID, steps: tour.liveSteps)
                    tour.landedEarly = true
                    self?.publish(tour)
                    Trace.line("guide tour v2 replay step \(step.index) drawn: the walkthrough may start")
                    Task { await self?.replayLanded(tour) }
                }
                trace?.event("chat_replay_step", [
                    "n": .int(step.index), "intent": .string(step.intent.map(ChatReplay.shortName) ?? "none"),
                    "islands": .int(step.islandIDs.count), "walk": .bool(step.walkRoot != nil),
                    "video": .bool(step.videoIslandID != nil), "ms": .int(step.milliseconds),
                    "failure": .string(Self.replayFailureClass(step.failure))])
            }
            tour.replayRunning = false
            guard self.tours[tour.boardID] === tour else { return }
            let shown = record.steps.filter(Self.showsSomething).count
            tour.trace?.event("chat_replay_done", [
                "steps": .int(record.steps.count), "shown_steps": .int(shown),
                "ms": .int(Int(Date().timeIntervalSince(tour.replayStarted ?? Date()) * 1000))])
            guard shown > 0 else {
                tour.record = nil
                self.setJobStatus(tour, "The replay didn't come through")
                self.replayFailed(tour, reason: "nothing_shown")
                return
            }
            // End the replay board's typed lane now, so a call started behind the walkthrough cuts nothing.
            if let board = app.manager.boards.first(where: { $0.id == boardID }) {
                app.voice.discardTypedTurns(sessionID: board.sessionID)
            }
            self.setJobStatus(tour, ChatReplayBoards.readyLine)
            let endedBy = tour.streamComplete ? "stream" : (tour.jobFinished ? "final_answer" : "job_end")
            let waited = tour.lastStepDrawnAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
            Trace.line("chat replay ready ms_after_last_step_drawn=\(waited) ended_by=\(endedBy)"
                       + " job_finished=\(tour.jobFinished)")
            tour.trace?.event("chat_replay_ready", ["ms_after_last_step_drawn": .int(waited),
                                                    "ended_by": .string(endedBy)])
            tour.record = record
            tour.replayDone = true
            save(tour)
            publish(tour)
            Trace.line("guide tour v2 replay done steps=\(record.steps.count) shown=\(shown) stop=\(tour.stop)")
            if !tour.landedEarly { await self.replayLanded(tour) }
        }
    }

    private func authoringRepairStarted(onBoard boardID: UUID) {
        guard let tour = tours.values.first(where: { $0.replayBoardID == boardID && $0.replayRunning }) else { return }
        setJobStatus(tour, ChatReplayBoards.redrawingLine(step: max(1, tour.replayStepIndex)))
    }

    private func setJobStatus(_ tour: Tour, _ text: String) {
        if !tour.jobFinished {
            ChatReplayBoards.shared.setScriptJobHeadline(text)
            Trace.line("guide tour v2 job island stage=\"\(text)\" while the agent writes")
        } else {
            ChatReplayBoards.shared.setScriptJobHeadline(nil)
        }
        guard let id = tour.resultIslandID,
              let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID),
              let current = coordinator.document[id]?.island?.document else { return }
        let old = current.spoken ?? ChatReplayBoards.buildingLine
        guard old != text, current.text.contains(OpenUILang.string(old)) else { return }
        coordinator.updateDocument(islandID: id, journal: true, title: nil) {
            $0.text = $0.text.replacingOccurrences(of: OpenUILang.string(old), with: OpenUILang.string(text))
            $0.spoken = text
        }
        Trace.line("guide tour v2 job island status=\"\(text)\" id=\(id)")
    }

    static func showsSomething(_ step: ReplayRecord.Step) -> Bool {
        step.failure == nil && (!step.islandIDs.isEmpty || step.walkRoot != nil || step.videoIslandID != nil)
    }

    /// A fixed class, never its words.
    static func replayFailureClass(_ failure: String?) -> String {
        guard let failure else { return "none" }
        if failure.contains("still running") { return "work_running" }
        if failure.contains("No reply") { return "no_reply" }
        if failure.contains("no session") { return "no_session" }
        return "turn_not_taken"
    }

    private func replayFailed(_ tour: Tour, reason: String) {
        // Steps already streamed are kept: the replay draws what it has.
        if ["job_failed", "job_cancelled", "job_gone", "script_invalid"].contains(reason), let feed = tour.feed,
           !feed.steps.isEmpty, tour.replayBoardID != nil || tour.makingReplayBoard {
            tour.stepsFile?.stop()
            feed.finish()
            Trace.line("guide tour v2 job ended \(reason) with \(feed.steps.count) streamed steps: replaying those")
            return
        }
        tour.stepsFile?.stop()
        tour.feed?.finish()
        giveUpReplay(tour, reason: reason)
        Task { await self.replayLanded(tour) }
    }

    /// Every other stop picks it up when it ends (`toReplayOrNextBoard`).
    private func replayLanded(_ tour: Tour) async {
        guard tours[tour.boardID] === tour, tour.stop == .waiting else {
            if tours[tour.boardID] === tour, tour.record != nil, !tour.walkthroughDone {
                await replayReadyAtStop(tour)
                return
            }
            Trace.line("guide tour v2 replay landed ready=\(tour.record != nil) stop=\(tour.stop); "
                       + "the stop picks it up when it ends")
            return
        }
        if tour.record != nil {
            Trace.line("guide tour v2 replay ready while waiting: to the walkthrough")
            await walkthroughWhenCallIsUp(tour)
        } else if tour.replayUnavailable {
            Trace.line("guide tour v2 replay failed while waiting: to the next board")
            await say(Self.replayFailedLine, key: "replay_failed", tour: tour)
            await nextBoardAfterReplay(tour)
        }
    }

    private var callIsUp: Bool {
        guard let status = app?.voice.conversation.status else { return false }
        return status == .live || status == .starting
    }

    private func startCall(_ tour: Tour, select: Bool = true) async -> Bool {
        guard let app, let board = app.manager.boards.first(where: { $0.id == tour.boardID }),
              let session = app.session(for: board) else { return false }
        if select, app.selectedBoard?.id != tour.boardID { app.manager.selectedSessionID = tour.boardID.uuidString }
        if !callIsUp { await app.voice.startConversation(session: session, repoPath: session.cwd) }
        for _ in 0..<50 where app.voice.conversation.status != .live {
            try? await Task.sleep(for: .milliseconds(200))
        }
        return app.voice.conversation.status == .live
    }

    private func releaseReplayBoard(_ tour: Tour) {
        guard let app, let id = tour.replayBoardID, app.railHeldBoards.contains(id) else { return }
        app.railHeldBoards.remove(id)
        Trace.line("guide tour v2 replay board back in the sidebar stop=\(tour.stop.traceName)")
    }

    /// With the call off: restarted if the tour ended it; otherwise "Your replay is ready" waits for the person.
    private func walkthroughWhenCallIsUp(_ tour: Tour, announce: Bool = false) async {
        guard tours[tour.boardID] === tour, !tour.walkthroughPending else { return }
        if tour.stop != .waiting {
            tour.stop = .waiting
            save(tour)
            publish(tour)
        }
        if callIsUp {
            if announce { await say(Self.replayReadyLine, key: "replay_ready", tour: tour) }
            guard tours[tour.boardID] === tour, tour.stop == .waiting else { return }
            await startWalkthrough(tour)
            return
        }
        tour.walkthroughPending = true
        defer { tour.walkthroughPending = false }
        let reason = tour.lastCallStopReason ?? "none"
        Trace.line("guide tour v2 replay ready with the call off stopped_by="
                   + (tour.callStoppedByPerson ? "person" : "tour") + " reason=\(reason)")
        tour.trace?.event("replay_ready_call_off", ["reason": .string(reason),
                                                    "by_person": .bool(tour.callStoppedByPerson)])
        if !tour.callStoppedByPerson {
            let live = await startCall(tour)
            Trace.line("guide tour v2 call restarted by the tour live=\(live)")
            tour.trace?.event("call_restarted", ["live": .bool(live)])
            if live, tours[tour.boardID] === tour, tour.stop == .waiting {
                await startWalkthrough(tour)
                return
            }
        }
        // No card here: it landed far from the working island, at the first free spot in the last camera.
        refreshReplayCTA(tour)
        while tours[tour.boardID] === tour, tour.stop == .waiting {
            if app?.voice.conversation.status == .live { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard tours[tour.boardID] === tour, tour.stop == .waiting else { return }
        Trace.line("guide tour v2 call live after the replay card: to the walkthrough")
        tour.trace?.event("replay_ready_call_live")
        // The call's greeting state settles first.
        try? await Task.sleep(for: .milliseconds(600))
        guard tours[tour.boardID] === tour, tour.stop == .waiting else { return }
        await say(Self.replayReadyLine, key: "replay_ready", tour: tour)
        await startWalkthrough(tour)
    }

    /// The agent's working island is never minimized.
    private func minimizeReplayCard(_ tour: Tour) {
        guard let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID) else { return }
        let id = Self.replayReadyIslandID
        guard coordinator.document[id]?.island?.minimized == false else { return }
        _ = coordinator.setMinimized(islandID: id, true)
        Trace.line("guide tour v2 minimized \(id) on the tour board")
    }

    // MARK: - Feature segments

    private func toFeatures(_ tour: Tour) async {
        guard tours[tour.boardID] === tour else { return }
        var opening: Task<String?, Never>?
        if !tour.featuresDone, tour.segmentsDone.isEmpty, tour.handOffEndedAt == nil {
            opening = Task {
                await GuideLineComposer.line(instructions: Self.featuresOpeningInstructions, message: "Say it now.",
                                             timeout: .seconds(4))
            }
        }
        if tour.connections == nil { await readConnections(tour) }
        await refreshConnections(tour)
        await tour.appUsageTask?.value
        guard tours[tour.boardID] === tour else { return }
        if let opening {
            let worded = await opening.value
            guard tours[tour.boardID] === tour else { return }
            Trace.line("guide tour v2 features opening line worded=\(worded != nil)")
            await say(worded ?? Self.featuresOpeningFallbackLine, key: "features_opening", tour: tour)
            guard tours[tour.boardID] === tour else { return }
        }
        if !tour.featuresDone, let next = nextSegment(tour) {
            await startSegment(tour, next)
        } else {
            await afterFeatures(tour)
        }
    }

    private func nextSegment(_ tour: Tour) -> FeatureSegment? {
        FeatureSegment.order(hasApps: hasApps(tour)).first { !tour.segmentsDone.contains($0) }
    }

    /// The one source of truth for "has apps"; never Bicycle's own servers, `ccd_*`, bridges or UUID-named servers.
    private func externalApps(_ tour: Tour) -> [String] {
        var names: [String] = []
        var keys = Set<String>()
        let reached = tour.connections.map { GuideConnections.uniqueApps($0).map(\.name) } ?? []
        for name in reached + (tour.appUsage?.apps.map(\.name) ?? []) {
            let key = AgentAppUsage.appKey(name)
            guard !key.isEmpty, !AgentAppUsage.isInternal(name), keys.insert(key).inserted else { continue }
            names.append(name)
        }
        return names
    }

    /// Fixed once segment A starts.
    private func hasApps(_ tour: Tour) -> Bool {
        tour.appsHasApps ?? !externalApps(tour).isEmpty
    }

    private func logExternalApps(_ tour: Tour) {
        guard tours[tour.boardID] === tour, !tour.appsExternalLogged else { return }
        tour.appsExternalLogged = true
        let names = externalApps(tour)
        Trace.line("guide tour v2 apps external=\(names.count) names=\(names.joined(separator: ","))")
    }

    /// Waits at most 2 s for the saved count when there has never been one.
    private func startAppUsage(_ tour: Tour) {
        guard tour.appUsageTask == nil else { return }
        tour.appUsageTask = Task { [weak self] in
            let (usage, source) = await AppUsageStore.shared.usage()
            let age = usage.countedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
            Trace.line("guide tour v2 app usage apps=\(usage.apps.count) calls=\(usage.calls) ms=\(usage.ms)"
                       + " partial=\(usage.partial)"
                       + " top=\(usage.apps.prefix(4).map { "\($0.name):\($0.calls)" }.joined(separator: ","))"
                       + " source=\(source) age_s=\(source == "partial" ? -1 : age)")
            guard let self, self.tours[tour.boardID] === tour else { return }
            tour.appUsage = usage
            tour.trace?.event("app_usage_read", ["apps": .int(usage.apps.count), "calls": .int(usage.calls),
                                                 "ms": .int(usage.ms), "partial": .bool(usage.partial)])
            guard !usage.isEmpty else { return }
            let top = Array(usage.apps.prefix(6))
            tour.appLogosTask = Task {
                let started = Date()
                let logos = await AppLogos.logos(for: top)
                Trace.line("guide tour v2 app logos found=\(logos.count) of=\(top.count)"
                           + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                return logos
            }
            tour.appsOfferTask = Task { [weak self] in
                let started = Date()
                let usability = await self?.readAppsUsability(tour)
                var usable = usage
                if let usability {
                    usable.apps = usage.apps.filter { usability.usable($0.name) != nil }
                }
                let offer = usable.isEmpty ? nil : await FeatureReader.pickReadAction(usable)
                tour.appsOffer = offer
                Trace.line("guide tour v2 apps read offer picked=\(offer.map { "\($0.app) \($0.action)" } ?? "none")"
                           + " from_usable=\(usable.apps.map(\.name).joined(separator: ","))"
                           + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            }
        }
    }

    /// Waits up to 8 s for a connected-apps check when there is none yet. Read once per tour.
    private func readAppsUsability(_ tour: Tour) async -> GuideConnections.Usability? {
        if let known = tour.appsUsability { return known }
        guard let agent = tour.appsAgent else { return nil }
        for _ in 0..<40 where ConnectedApps.shared.reports[agent.id] == nil
            && ConnectedApps.shared.running.contains(agent.id) {
            try? await Task.sleep(for: .milliseconds(200))
        }
        if tour.connections == nil { await readConnections(tour) }
        if let known = tour.appsUsability { return known }
        let report = ConnectedApps.shared.reports[agent.id]
        let home = NSHomeDirectory()
        let fileEntries = report == nil
            ? await OffPool.run { ConnectedAppsListing.fileEntries(for: agent.id, cwd: home, home: home) } : []
        let reached = tour.connections.map { GuideConnections.uniqueApps($0).map(\.name) } ?? []
        let candidates = (tour.appUsage?.apps.map(\.name) ?? []) + reached
        let usability = GuideConnections.usability(
            agent: agent.name, report: report, fileEntries: fileEntries,
            composio: tour.connections?.composio ?? [], composioURLNames: ConnectedApps.shared.composioURLNames,
            candidates: candidates)
        tour.appsUsability = usability
        Trace.line(usability.traceLine)
        return usability
    }

    private func appsNoUsableApp(_ tour: Tour) -> Bool {
        tour.appsUsability.map { $0.usable.isEmpty } ?? false
    }

    private func readConnections(_ tour: Tour) async {
        guard !tour.connectionsReading else {
            for _ in 0..<40 where tour.connections == nil { try? await Task.sleep(for: .milliseconds(200)) }
            return
        }
        tour.connectionsReading = true
        let started = Date()
        let agents = tour.agents.filter(\.signedIn)
        let reports = ConnectedApps.shared.reports
        tour.connectionsReports = reports
        let reading = await withTaskGroup(of: GuideConnections.Reading?.self) { group in
            group.addTask { await GuideConnections.read(agents: agents, reports: reports) }
            group.addTask {
                try? await Task.sleep(for: .seconds(6))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        tour.connections = reading ?? GuideConnections.Reading(apps: [], composio: [])
        tour.connectionsReading = false
        let apps = tour.connections?.apps ?? []
        Trace.line("guide tour v2 connected apps read in_time=\(reading != nil) has_apps=\(tour.connections?.hasApps ?? false)"
                   + " agents=\(apps.map { "\($0.agent):\($0.names.count)" }.joined(separator: ","))"
                   + " composio=\(tour.connections?.composio.count ?? 0)"
                   + " checked=\(reports.keys.map(\.rawValue).sorted().joined(separator: ","))"
                   + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        tour.trace?.event("connected_apps_read", ["has_apps": .bool(tour.connections?.hasApps ?? false),
                                                  "in_time": .bool(reading != nil)])
        if let reading = tour.connections, reading.hasApps, tour.connectionLogosTask == nil {
            tour.connectionLogosTask = Task {
                let started = Date()
                let logos = await GuideConnections.logos(for: reading)
                Trace.line("guide tour v2 connected apps logos found=\(logos.count)"
                           + " of=\(GuideConnections.uniqueApps(reading).count)"
                           + " ms=\(Int(Date().timeIntervalSince(started) * 1000))"
                           + " apps=\(logos.keys.sorted().joined(separator: ","))")
                return logos
            }
        }
    }

    private func featureInstructions(_ tour: Tour, _ segment: FeatureSegment) -> String {
        let usage = segment == .apps ? tour.appUsage?.facts() ?? [] : []
        let named = segment == .apps ? tour.appsAgent : tour.agent
        return Self.featureOpeningInstructions(segment, agent: named?.name ?? "your agent",
                                               hasApps: hasApps(tour), usage: usage,
                                               offer: segment == .apps ? tour.appsOffer : nil,
                                               shownApps: tour.shownApps, moreApps: tour.moreApps,
                                               otherToolsTold: tour.otherToolsTold,
                                               asks: !tour.featuresQuiet
                                                   && !(segment == .apps && hasApps(tour) && appsNoUsableApp(tour)),
                                               usableApps: segment == .apps
                                                   ? tour.appsUsability?.usable.map(\.app) : nil,
                                               permissions: tour.permissions, browserPage: tour.browserPage)
    }

    private func segmentAsks(_ tour: Tour, _ segment: FeatureSegment) -> Bool {
        segment.asks && !(segment == .permissions && tour.permissions.missing.isEmpty)
            && !(segment == .apps && hasApps(tour) && appsNoUsableApp(tour))
    }

    private func readPermissions(_ tour: Tour, for segment: FeatureSegment) async {
        switch segment {
        case .laser:
            let works = await MacPermissions.screenRecordingWorks()
            tour.permissions.laserMissing = !works
            if works {
                tour.laserPermissionLogged = true
                Trace.line("guide tour v2 laser permission=granted")
            }
        case .permissions:
            var missing: [TourPermission] = []
            if !MacPermissions.accessibilityAllowed { missing.append(.optionKey) }
            let notifications = await MacPermissions.notificationStatus()
            if notifications != .authorized, notifications != .provisional { missing.append(.notifications) }
            if !(await MacPermissions.screenRecordingWorks()) { missing.append(.laser) }
            tour.permissions.missing = missing
            Trace.line("guide tour v2 permissions wrap missing=\(missing.isEmpty ? "none" : missing.map(\.rawValue).joined(separator: ","))")
        default:
            break
        }
    }

    private func requestPermissions(_ kinds: [TourPermission]) {
        Task {
            for permission in kinds {
                _ = await PermissionAsks.shared.request(permission.kind)
            }
        }
    }

    /// Worded early, while the brief line plays, so segment A starts without a pause.
    private func prepareAppsLine(_ tour: Tour) {
        guard tour.appsLinePrep == nil, !tour.segmentsDone.contains(.apps) else { return }
        tour.appsLinePrep = Task { [weak self] () -> (instructions: String, line: String?)? in
            guard let self else { return nil }
            let started = Date()
            if tour.connections == nil { await self.readConnections(tour) }
            await self.refreshConnections(tour)
            await tour.appUsageTask?.value
            guard self.tours[tour.boardID] === tour, let usage = tour.appUsage, !usage.isEmpty,
                  self.hasApps(tour) else {
                Trace.line("guide tour v2 feature line apps not prepared: no app usage")
                return nil
            }
            if let pick = tour.appsOfferTask {
                _ = await withTaskGroup(of: Bool.self) { group in
                    group.addTask { await pick.value; return true }
                    group.addTask { try? await Task.sleep(for: .seconds(1.5)); return false }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
            }
            let instructions = self.featureInstructions(tour, .apps)
            let line = await GuideLineComposer.line(instructions: instructions, message: "Say it now.",
                                                    timeout: .seconds(5))
            Trace.line("guide tour v2 feature line apps prepared worded=\(line != nil)"
                       + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            return (instructions, line)
        }
    }

    /// Fills the silence while the working window takes the board.
    nonisolated static func handOffInstructions(_ agent: String) -> String {
        "You are Ada, the voice of Bicycle, speaking aloud on a call during a guided tour for someone new. You have already introduced yourself: never say your name or \"this is Bicycle\". You just sent a task to "
            + "\(agent): it is now working on their chat in the background, and its working window is on the "
            + "board. Goal: one short sentence, a few seconds of speech, that says \(agent) is working on that "
            + "chat in the background now, and that while it works the two of you will look at how Bicycle fits "
            + "into their day-to-day work, said naturally (for example with \"let's\"). "
            + personRule
            + "\nPlain spoken English: no list, no markdown, no quotation marks, no \"|\". Do not name a feature. "
            + "Do not ask a question. Reply with only the words to say."
    }

    nonisolated static func handOffFallbackLine(_ agent: String) -> String {
        "\(agent) is working on that chat in the background now. While it works, let me show you how Bicycle fits "
            + "into your day-to-day work."
    }

    /// The apps inside Composio are kept from the first read (no network).
    private func refreshConnections(_ tour: Tour) async {
        guard let old = tour.connections else { return }
        let reports = ConnectedApps.shared.reports
        guard reports != tour.connectionsReports else { return }
        tour.connectionsReports = reports
        let started = Date()
        let reading = await GuideConnections.read(agents: tour.agents.filter(\.signedIn), reports: reports,
                                                  composio: old.composio)
        guard tours[tour.boardID] === tour else { return }
        let changed = GuideConnections.uniqueApps(reading).map(\.name) != GuideConnections.uniqueApps(old).map(\.name)
        tour.connections = reading
        Trace.line("guide tour v2 connected apps read again changed=\(changed)"
                   + " agents=\(reading.apps.map { "\($0.agent):\($0.names.count)" }.joined(separator: ","))"
                   + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        guard changed, reading.hasApps else { return }
        tour.connectionLogosTask = Task {
            let logos = await GuideConnections.logos(for: reading)
            Trace.line("guide tour v2 connected apps logos found=\(logos.count) after the second read")
            return logos
        }
    }

    /// `resumed`: after a relaunch, the segment runs again from its start.
    private func startSegment(_ tour: Tour, _ segment: FeatureSegment, resumed: Bool = false) async {
        guard tours[tour.boardID] === tour else { return }
        tour.stop = .features
        tour.segment = segment
        tour.segmentID = UUID()
        tour.segmentLines = []
        tour.segmentEndPending = nil
        tour.segmentOpened = false
        tour.segmentReadsApplied = tour.segmentReadsSent
        tour.otherToolsAnswers = 0
        tour.sideQuestions = 0
        tour.questionLines = []
        save(tour)
        publish(tour)
        let hasApps = self.hasApps(tour)
        let order = FeatureSegment.order(hasApps: hasApps).map(\.rawValue).joined(separator: ",")
        Trace.line("guide tour v2 feature segment start=\(segment.rawValue) order=\(order) resumed=\(resumed)"
                   + " replay_ready=\(tour.record != nil) replay_pending=\(tour.replayPending)")
        tour.trace?.event("feature_segment_started", ["segment": .string(segment.rawValue),
                                                      "resumed": .bool(resumed), "has_apps": .bool(hasApps)])
        let id = tour.segmentID
        // Open one public page in a browser tab and point at the browser button.
        if segment == .browser { openBrowserPage(tour) }
        if segment == .apps {
            tour.appsHasApps = hasApps
            logExternalApps(tour)
        }
        if segment == .apps, !hasApps {
            Trace.line("guide tour v2 feature apps none connected: no card, no task")
        } else if segment == .apps {
            await placeAppsCard(tour)
            // A slow pick gets a little more time, then the line goes without it.
            if let pick = tour.appsOfferTask {
                _ = await withTaskGroup(of: Bool.self) { group in
                    group.addTask { await pick.value; return true }
                    group.addTask { try? await Task.sleep(for: .seconds(1.5)); return false }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
            }
            // Offer only what the agent can use now; with nothing usable, show the card and ask nothing.
            if tour.appsUsability == nil { _ = await readAppsUsability(tour) }
            guard tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id else { return }
            if appsNoUsableApp(tour) {
                Trace.line("guide tour v2 feature apps demo skipped: no usable app for \(tour.appsAgent?.name ?? "-")")
            }
        }
        if segment == .laser || segment == .permissions {
            await readPermissions(tour, for: segment)
            guard tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id else { return }
        }
        let usage = segment == .apps ? tour.appUsage?.facts() ?? [] : []
        let asks = !tour.featuresQuiet
        if !asks {
            Trace.line("guide tour v2 feature segment asks=false reason=earlier_silence segment=\(segment.rawValue)")
        }
        let started = Date()
        let instructions = featureInstructions(tour, segment)
        var early: String?
        if segment == .apps, !resumed, let prep = tour.appsLinePrep {
            tour.appsLinePrep = nil
            let prepared = await prep.value
            let same = prepared?.instructions == instructions
            early = same ? prepared?.line : nil
            Trace.line("guide tour v2 feature line apps prepared=\(prepared != nil) same_goals=\(same)"
                       + " worded=\(early != nil) wait_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        }
        let worded: String?
        if let early {
            worded = early
        } else {
            worded = await GuideLineComposer.line(instructions: instructions, message: "Say it now.",
                                                  timeout: .seconds(5))
        }
        guard tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id else { return }
        // A worded line that should point at a control but came back bare gets its marker, or the laser never fires.
        let fallback = Self.featureFallbackLine(segment, hasApps: hasApps, usage: !usage.isEmpty,
                                                asks: asks && segmentAsks(tour, segment),
                                                permissions: tour.permissions, browserPage: tour.browserPage)
        let pointed = Self.withPointer(worded ?? fallback,
                                       control: Self.pointerControl(segment, asks: asks))
        let line = pointed.line
        if pointed.added {
            Trace.line("guide tour v2 feature pointer added segment=\(segment.rawValue): the worded line had none")
        }
        let pointers = WalkPlayer.cues(in: line, surface: "").cues.compactMap { ControlPointer.key(of: $0.address) }
        Trace.line("guide tour v2 feature line segment=\(segment.rawValue) worded=\(worded != nil)"
                   + " ms=\(Int(Date().timeIntervalSince(started) * 1000))"
                   + " pointers=\(pointers.isEmpty ? "-" : pointers.joined(separator: ","))"
                   + (segment == .apps ? " usage=\(!usage.isEmpty) offer=\(tour.appsOffer.map { "\($0.app) \($0.action)" } ?? "none")" : ""))
        if let ended = tour.handOffEndedAt {
            tour.handOffEndedAt = nil
            Trace.line("guide tour v2 feature line segment=\(segment.rawValue) gap_after_hand_off_ms="
                       + "\(Int(Date().timeIntervalSince(ended) * 1000))")
        }
        tour.segmentLines.append(TranscriptLine(role: "bicycle", text: CueMarkers.strip(line), at: Date()))
        publish(tour)
        await say(line, key: "feature_\(segment.rawValue)", tour: tour)
        guard tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id else { return }
        tour.segmentOpened = true
        watchSegment(tour)
    }

    /// Nil: the voice model answers from the block.
    private func featureTurn(_ tour: Tour, text: String) -> String? {
        guard let segment = tour.segment else { return nil }
        let asked = tour.segmentLines.last { $0.role == "bicycle" }?.text ?? ""
        tour.segmentLines.append(TranscriptLine(role: "person", text: text, at: Date()))
        guard segmentAsks(tour, segment) else {
            save(tour)
            publish(tour)
            return nil
        }
        tour.segmentReadsSent += 1
        let sequence = tour.segmentReadsSent
        let id = tour.segmentID
        let transcript = segmentTranscript(tour)
        let line = tour.segmentLines.count - 1
        let started = Date()
        let hasApps = self.hasApps(tour)
        let asksPermission = tour.permissions.asksPermission(segment)
        Task { [weak self] in
            let reading = await FeatureReader.read(segment: segment, hasApps: hasApps, asksPermission: asksPermission,
                                                   asked: asked, reply: text, transcript: transcript)
            self?.applyFeatureRead(tour, segment: segment, id: id, sequence: sequence, line: line, reading: reading,
                                   ms: Int(Date().timeIntervalSince(started) * 1000))
        }
        save(tour)
        publish(tour)
        return nil
    }

    private func segmentTranscript(_ tour: Tour) -> [String] {
        tour.segmentLines.map { ($0.role == "person" ? "Them: " : "Bicycle: ") + $0.text }
    }

    /// No reading (Jev not configured or late): the reply ends the segment; nothing is sent or opened on a guess.
    private func applyFeatureRead(_ tour: Tour, segment: FeatureSegment, id: UUID, sequence: Int, line: Int,
                                  reading: FeatureReading?, ms: Int) {
        guard tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id else {
            Trace.line("guide tour v2 feature read landed after its segment segment=\(segment.rawValue) ms=\(ms)")
            return
        }
        tour.segmentReadsApplied = max(tour.segmentReadsApplied, sequence)
        let choice = reading == nil ? "unread" : (reading?.choice ?? "unsure")
        Trace.line("guide tour v2 feature read segment=\(segment.rawValue) choice=\(choice)"
                   + " confidence=\(String(format: "%.2f", reading?.confidence ?? 0))"
                   + " writes=\(reading?.writes ?? false) ms=\(ms)")
        tour.trace?.event("feature_reply", ["segment": .string(segment.rawValue), "choice": .string(choice),
                                            "confidence": .double(reading?.confidence ?? 0), "ms": .int(ms)])
        if segment == .apps, let reading { tour.appsLastWrites = reading.writes }
        if segment == .otherTools, choice != "question", choice != "unclear", choice != "unread",
           choice != FeatureReader.sideQuestionKey {
            tour.otherToolsAnswers += 1
        }
        if choice == "question" || choice == FeatureReader.sideQuestionKey { tour.questionLines.insert(line) }
        if choice == FeatureReader.ackKey, Self.voiceReplied(tour) {
            // A bare acknowledgement after the voice's reply ends the part now, not after its silence.
            Trace.line("guide tour v2 feature ack ends segment=\(segment.rawValue)")
            let segmentID = tour.segmentID
            Task { await self.endSegment(tour, id: segmentID, reason: "ack") }
            save(tour)
            publish(tour)
            return
        }
        if choice == FeatureReader.sideQuestionKey {
            // The voice answers the first side question and asks again; the second ends the segment once answered.
            tour.sideQuestions += 1
            Trace.line("guide tour v2 feature side_question n=\(tour.sideQuestions) segment=\(segment.rawValue)")
            tour.trace?.event("feature_side_question", ["segment": .string(segment.rawValue),
                                                        "n": .int(tour.sideQuestions)])
            if tour.sideQuestions >= Self.sideQuestionsPerSegment {
                endSegmentAfterReply(tour, reason: Self.offTopicTwice)
            }
            save(tour)
            publish(tour)
            return
        }
        if segment == .otherTools {
            Trace.line("guide tour v2 feature other_tools answer=\(tour.otherToolsAnswers) choice=\(choice)")
        }
        if tour.permissions.asksPermission(segment) {
            applyPermissionAnswer(tour, segment: segment, choice: choice)
            save(tour)
            publish(tour)
            return
        }
        let noApps = segment == .apps && !hasApps(tour)
        switch (segment, choice) {
        case (.apps, "names_tools") where noApps, (.apps, "none") where noApps:
            endSegmentAfterReply(tour, reason: choice)
        case (.apps, "yes") where noApps:
            endSegmentAfterReply(tour, reason: "answered")
        case (.apps, "yes"):
            sendAppsTask(tour, writes: reading?.writes ?? false, by: "reader")
            endSegmentAfterReply(tour, reason: "task")
        case (.apps, "no"):
            endSegmentAfterReply(tour, reason: "declined")
        case (.apps, "question"):
            Trace.line("guide tour v2 feature apps question: the voice answers, the segment stays")
        case (.otherTools, "names_tools"), (.otherTools, "unsure"):
            // The opening and at most two follow-ups.
            if tour.otherToolsAnswers > Self.otherToolsFollowUps {
                endSegmentAfterReply(tour, reason: "follow_ups_done")
            }
        case (.otherTools, "browser_use"):
            endSegmentAfterReply(tour, reason: "browser_use")
        case (.otherTools, "none"):
            endSegmentAfterReply(tour, reason: "none")
        case (.writing, "yes"), (.writing, "no"):
            // The tour opens no doc.
            endSegmentAfterReply(tour, reason: choice)
        case (.laser, "tried"):
            endSegmentAfterReply(tour, reason: "tried")
        case (.laser, "declines"):
            endSegmentAfterReply(tour, reason: "declined")
        case (_, "unread"):
            endSegmentAfterReply(tour, reason: "unread")
        case (.apps, "unsure"), (.writing, "unsure"), (.laser, "unsure"):
            // A spoken reply below the floor still counts as an answer.
            endSegmentAfterReply(tour, reason: "answered")
        default:
            break
        }
        save(tour)
        publish(tour)
    }

    /// No or later: the voice says Settings has it any time. A question stays for the voice to answer.
    private func applyPermissionAnswer(_ tour: Tour, segment: FeatureSegment, choice: String) {
        let missing: [TourPermission] = segment == .laser ? [.laser] : tour.permissions.missing
        switch choice {
        case "yes":
            if segment == .laser {
                tour.laserPermissionLogged = true
                Trace.line("guide tour v2 laser permission=asked")
            } else {
                Trace.line("guide tour v2 permissions wrap asked=\(missing.map(\.rawValue).joined(separator: ","))")
            }
            requestPermissions(missing)
            endSegmentAfterReply(tour, reason: "permission_yes")
        case "no", "later", "unsure":
            if segment == .laser {
                tour.laserPermissionLogged = true
                Trace.line("guide tour v2 laser permission=declined answer=\(choice)")
            } else {
                Trace.line("guide tour v2 permissions wrap declined answer=\(choice)")
            }
            endSegmentAfterReply(tour, reason: "permission_" + choice)
        case "unread":
            endSegmentAfterReply(tour, reason: "unread")
        default:
            break
        }
    }

    private func endSegmentAfterReply(_ tour: Tour, reason: String) {
        tour.segmentEndPending = reason
        publish(tour)
        finishSegmentWhenNothingAsked(tour)
    }

    private func finishSegmentWhenNothingAsked(_ tour: Tour) {
        guard tours[tour.boardID] === tour, tour.stop == .features, let reason = tour.segmentEndPending,
              let last = tour.segmentLines.last, last.role == "bicycle" else { return }
        // The second side question ends the part whatever the reply said.
        if last.text.contains("?"), reason != Self.offTopicTwice {
            tour.segmentEndPending = nil
            Trace.line("guide tour v2 feature segment stays open reason=\(reason): the reply asked a question")
            publish(tour)
            return
        }
        tour.segmentEndPending = nil
        let id = tour.segmentID
        Task { await self.endSegment(tour, id: id, reason: reason) }
    }

    private func featureReplyRecorded(_ tour: Tour, text: String) {
        let spoken = CueMarkers.strip(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, tour.segmentLines.last(where: { $0.role == "bicycle" })?.text != spoken else { return }
        tour.segmentLines.append(TranscriptLine(role: "bicycle", text: spoken, at: Date()))
        publish(tour)
        guardAppsPromise(tour, reply: spoken)
        finishSegmentWhenNothingAsked(tour)
    }

    /// The tour holds every dispatch on its board, so a voice promise to do work now is read by Jev and sent here (once per tour).
    private func guardAppsPromise(_ tour: Tour, reply: String) {
        guard tour.segment == .apps, tour.appsTaskState == nil, hasApps(tour),
              tour.segmentLines.contains(where: { $0.role == "person" }) else { return }
        let id = tour.segmentID
        let transcript = segmentTranscript(tour)
        Task { [weak self] in
            let started = Date()
            guard let promises = await FeatureReader.promisesWork(reply: reply, transcript: transcript) else { return }
            guard let self, self.tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id,
                  tour.appsTaskState == nil else { return }
            Trace.line("guide tour v2 feature apps promise read promises=\(promises)"
                       + " ms=\(Int(Date().timeIntervalSince(started) * 1000)) reply=\"\(reply.prefix(80))\"")
            guard promises else { return }
            Trace.line("guide tour v2 feature apps promise without dispatch: the tour sends the task")
            tour.trace?.event("feature_apps_promise_guard", [:])
            self.sendAppsTask(tour, writes: tour.appsLastWrites, by: "promise_guard")
            self.endSegmentAfterReply(tour, reason: "task")
        }
    }

    /// No segment stalls: 15 s of quiet after its line moves on. With the call off it waits where it is.
    private func watchSegment(_ tour: Tour) {
        let id = tour.segmentID
        let asksNothing = tour.featuresQuiet || tour.segment.map { !segmentAsks(tour, $0) } ?? false
        Task { [weak self] in
            var quietSince = Date()
            while let self, self.tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id {
                try? await Task.sleep(for: .seconds(1))
                if let voice = self.app?.voice, voice.conversation.state != .listening || voice.isSpeaking {
                    quietSince = Date()
                }
                guard tour.stop == .features, tour.segmentID == id else { return }
                if tour.heldByStop || !self.callIsUp {
                    quietSince = Date()
                    continue
                }
                guard tour.segmentReadsApplied >= tour.segmentReadsSent else { continue }
                let quiet = Date().timeIntervalSince(max(quietSince, tour.lastTurn))
                let answerInHand = tour.segmentLines.last?.role == "person"
                if let pending = tour.segmentEndPending, answerInHand, quiet >= Self.replyWait {
                    Trace.line("guide tour v2 feature segment ends: no reply came reason=\(pending)")
                    tour.segmentEndPending = nil
                    await self.endSegment(tour, id: id, reason: pending)
                    return
                }
                if asksNothing {
                    guard quiet >= Self.statementBeat else { continue }
                    Trace.line("guide tour v2 feature segment said its line, asked nothing: moving on"
                               + " segment=\(tour.segment?.rawValue ?? "-")")
                    await self.endSegment(tour, id: id, reason: "no_question")
                    return
                }
                // After the voice re-asks the part's question, a silence moves on sooner.
                let reasked = Self.lastReplyReasked(tour)
                let unasked = !reasked && Self.voiceReplied(tour) && !Self.lastReplyAsks(tour)
                let wait = reasked || unasked ? Self.reaskSilence
                    : tour.silencesInRow > 0 ? Self.featureSilenceAfterSilence : Self.featureSilence
                guard quiet >= wait else { continue }
                // A segment they spoke in ends as answered, not as silence, whatever the reading said.
                let spoke = tour.segmentLines.contains { $0.role == "person" }
                Trace.line("guide tour v2 feature segment quiet segment=\(tour.segment?.rawValue ?? "-")"
                           + " quiet_s=\(Int(quiet)) spoke=\(spoke) reasked=\(reasked) unasked=\(unasked): moving on")
                if let segment = tour.segment,
                   let instructions = Self.featureSilenceInstructions(segment, spoke: spoke,
                                                                      hasApps: self.hasApps(tour)) {
                    let worded = await GuideLineComposer.line(instructions: instructions, message: "Say it now.",
                                                              timeout: .seconds(5))
                    guard tour.stop == .features, tour.segmentID == id else { return }
                    if let bare = worded ?? Self.featureSilenceFallback(segment, spoke: spoke,
                                                                        hasApps: self.hasApps(tour)) {
                        let pointed = Self.withPointer(bare, control: Self.pointerControl(segment, quiet: true))
                        let line = pointed.line
                        Trace.line("guide tour v2 feature quiet line segment=\(segment.rawValue)"
                                   + " worded=\(worded != nil) pointer_added=\(pointed.added)")
                        tour.segmentLines.append(TranscriptLine(role: "bicycle", text: CueMarkers.strip(line),
                                                               at: Date()))
                        await self.say(line, key: "feature_\(segment.rawValue)_quiet", tour: tour)
                    }
                }
                await self.endSegment(tour, id: id, reason: reasked ? "silence_after_reask"
                                        : unasked ? "silence_after_reply" : spoke ? "answered" : "silence")
                return
            }
        }
    }

    private static func lastReplyReasked(_ tour: Tour) -> Bool {
        lastReplyAsks(tour) && lastReplyAnswersQuestion(tour)
    }

    private static func voiceReplied(_ tour: Tour) -> Bool {
        let lines = tour.segmentLines
        guard let person = lines.firstIndex(where: { $0.role == "person" }) else { return false }
        return lines[person...].contains { $0.role == "bicycle" }
    }

    private static func lastReplyAsks(_ tour: Tour) -> Bool {
        guard let last = tour.segmentLines.last(where: { $0.role == "bicycle" }) else { return false }
        return last.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    private static func lastReplyAnswersQuestion(_ tour: Tour) -> Bool {
        let lines = tour.segmentLines
        guard let last = lines.indices.last, last >= 1, lines[last].role == "bicycle",
              lines[last - 1].role == "person" else { return false }
        return tour.questionLines.contains(last - 1)
    }

    /// The segment in hand is finished first, never cut off.
    private func endSegment(_ tour: Tour, id: UUID, reason: String) async {
        guard tours[tour.boardID] === tour, tour.stop == .features, tour.segmentID == id,
              let segment = tour.segment else { return }
        tour.segmentsDone.insert(segment)
        tour.segmentEndPending = nil
        // Only a segment they said nothing in counts as a silence.
        let spoke = tour.segmentLines.filter { $0.role == "person" }.count
        if spoke > 0 {
            tour.silencesInRow = 0
        } else if reason == "silence", segmentAsks(tour, segment), !tour.featuresQuiet {
            tour.silencesInRow += 1
            if tour.silencesInRow >= Self.silencesBeforeQuiet {
                tour.featuresQuiet = true
                Trace.line("guide tour v2 feature segments left ask nothing: \(segment.rawValue) went unanswered"
                           + " silences_in_row=\(tour.silencesInRow)")
            }
        }
        if segment == .laser, tour.permissions.laserMissing, !tour.laserPermissionLogged {
            tour.laserPermissionLogged = true
            Trace.line("guide tour v2 laser permission=declined answer=none reason=\(reason)")
        }
        // Nothing connected: segment A stood in for B, so C ties back to that answer.
        if segment == .otherTools || (segment == .apps && !hasApps(tour)) {
            tour.otherToolsTold = tour.segmentLines.filter { $0.role == "person" }.map(\.text)
            Trace.line("guide tour v2 feature \(segment == .otherTools ? "other_tools" : "apps_none_connected") ended"
                       + " answers=\(tour.otherToolsAnswers) told=\(tour.otherToolsTold.count) reason=\(reason)")
        }
        save(tour)
        await sayHeldResults(tour, key: "feature_apps_task_landed")
        guard tours[tour.boardID] === tour, tour.stop == .features else { return }
        let next = nextSegment(tour)
        Trace.line("guide tour v2 feature segment end=\(segment.rawValue) reason=\(reason) spoke=\(spoke)"
                   + " quiet_rule=\(tour.featuresQuiet ? "on" : "off") silences_in_row=\(tour.silencesInRow)"
                   + " next=\(next?.rawValue ?? "none") replay_ready=\(tour.record != nil)")
        tour.trace?.event("feature_segment_ended", ["segment": .string(segment.rawValue), "reason": .string(reason),
                                                    "replay_ready": .bool(tour.record != nil)])
        // Every segment runs; the replay waits until the last one ends.
        if let next {
            if tour.record != nil, !tour.walkthroughDone {
                Trace.line("guide tour v2 replay ready, held until segments end left=\(segmentsLeft(tour).count)"
                           + " next=\(next.rawValue)")
            }
            await startSegment(tour, next)
        } else {
            await afterFeatures(tour)
        }
    }

    private func segmentsLeft(_ tour: Tour) -> [FeatureSegment] {
        FeatureSegment.order(hasApps: hasApps(tour)).filter { !tour.segmentsDone.contains($0) }
    }

    private func afterFeatures(_ tour: Tour) async {
        guard tours[tour.boardID] === tour else { return }
        tour.featuresDone = true
        tour.segment = nil
        releaseReplayBoard(tour)
        save(tour)
        publish(tour)
        tour.trace?.event("features_done", ["segments": .int(tour.segmentsDone.count),
                                            "replay_ready": .bool(tour.record != nil)])
        await toReplayOrNextBoard(tour)
    }

    private func resumeFeatures(_ tour: Tour) async {
        if tour.featuresDone {
            await afterFeatures(tour)
        } else if let segment = tour.segment {
            if tour.connections == nil { await readConnections(tour) }
            await startSegment(tour, segment, resumed: true)
        } else {
            await toFeatures(tour)
        }
    }

    // MARK: A · Connected apps

    static let connectedIslandID = "guide-v2-connected"

    static let appUsageIslandID = "guide-v2-app-usage"

    /// Never blocks on logos; waits 1.5 s, and a later logo updates the card.
    private func placeAppsCard(_ tour: Tour) async {
        if let usage = tour.appUsage, !usage.isEmpty {
            var logos: [String: String] = [:]
            var late = false
            if let task = tour.appLogosTask {
                let found: [String: String]? = await withTaskGroup(of: [String: String]?.self) { group in
                    group.addTask { await task.value }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(1.5))
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
                logos = found ?? [:]
                late = found == nil
            }
            place(Self.appUsageIslandID, title: "Your apps",
                  text: usage.cardText(logos: logos),
                  size: BoardSize(width: 520, height: 600), boardID: tour.boardID, inView: true,
                  reveal: .onLine("feature_apps"))
            Trace.line("guide tour v2 feature apps usage card placed apps=\(usage.apps.count) calls=\(usage.calls)"
                       + " logos=\(logos.count) logos_late=\(late)")
            if late, let task = tour.appLogosTask {
                Task { [weak self] in
                    let logos = await task.value
                    guard let self, !logos.isEmpty, self.tours[tour.boardID] === tour else { return }
                    self.place(Self.appUsageIslandID, title: "Your apps", text: usage.cardText(logos: logos),
                               size: BoardSize(width: 520, height: 600), boardID: tour.boardID, reveal: .none)
                    self.publish(tour)
                    Trace.line("guide tour v2 feature apps usage card logos landed logos=\(logos.count)")
                }
            }
            return
        }
        // Only apps whose logo resolved are named; the rest fold into "+N more".
        let reading = tour.connections ?? GuideConnections.Reading(apps: [], composio: [])
        var logos: [String: String] = [:]
        var late = false
        if let task = tour.connectionLogosTask {
            let found: [String: String]? = await withTaskGroup(of: [String: String]?.self) { group in
                group.addTask { await task.value }
                group.addTask {
                    try? await Task.sleep(for: .seconds(1.5))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            logos = found ?? [:]
            late = found == nil
        }
        placeConnectedCard(tour, reading: reading, logos: logos, inView: true, reveal: .onLine("feature_apps"))
        Trace.line("guide tour v2 feature apps card placed names=\(GuideConnections.uniqueApps(reading).count)"
                   + " shown=\(tour.shownApps.count) more=\(tour.moreApps) logos_late=\(late)"
                   + " apps=\(tour.shownApps.joined(separator: ","))")
        if late, let task = tour.connectionLogosTask {
            Task { [weak self] in
                let logos = await task.value
                guard let self, !logos.isEmpty, self.tours[tour.boardID] === tour else { return }
                self.placeConnectedCard(tour, reading: reading, logos: logos, inView: false, reveal: .none)
                self.publish(tour)
                Trace.line("guide tour v2 feature apps card logos landed shown=\(tour.shownApps.count)"
                           + " more=\(tour.moreApps)")
            }
        }
    }

    private func placeConnectedCard(_ tour: Tour, reading: GuideConnections.Reading, logos: [String: String],
                                    inView: Bool, reveal: PlaceReveal) {
        let shown = GuideConnections.shown(reading, logos: logos)
        tour.shownApps = shown.apps.map(\.name)
        tour.moreApps = shown.more
        let rows = max(shown.apps.count + (shown.more > 0 ? 1 : 0), reading.apps.count)
        place(Self.connectedIslandID, title: "Connected here",
              text: GuideConnections.appsCardText(reading: reading, logos: logos),
              size: BoardSize(width: 520, height: Double(min(640, 120 + 64 * rows))), boardID: tour.boardID,
              inView: inView, reveal: reveal)
    }

    /// A read-only task is sent at once; one that changes their apps waits for their Send.
    private func sendAppsTask(_ tour: Tour, writes: Bool, by: String) {
        // Once per tour: a second yes while it is being written sends nothing.
        guard tour.appsTaskState == nil, hasApps(tour), let agent = tour.appsAgent else { return }
        guard !appsNoUsableApp(tour) else {
            Trace.line("guide tour v2 feature apps task not sent: no usable app for \(agent.name)")
            return
        }
        Trace.line("guide tour v2 feature apps task sent by=\(by) writes=\(writes)")
        tour.appsTaskState = "being written"
        let transcript = segmentTranscript(tour)
        let apps = GuideConnections.sentence(tour.connections?.apps ?? [], composio: tour.connections?.composio ?? [])
        let offer = tour.appsOffer
        let usable = tour.appsUsability?.usable
        Task { [weak self] in
            guard let self else { return }
            let started = Date()
            let worded = await GuideLineComposer.line(
                instructions: Self.appsTaskInstructions(agent: agent.name, transcript: transcript, apps: apps,
                                                        offer: offer, usable: usable),
                message: "Write it now.", timeout: .seconds(8))
            // The connector rule is added in code, so the agent never goes to the app's website.
            let task = worded.map { Self.appsTaskWithConnectorRule($0, usable: usable ?? [], offer: offer) }
            if let task {
                let app = Self.appsTaskConnector(task, usable: usable ?? [], offer: offer)
                Trace.line("guide tour v2 feature apps task connector app=\(app?.app ?? "-")"
                           + " server=\(app?.server ?? "-") tools=\(app?.tools.prefix(6).joined(separator: ",") ?? "-")")
            }
            guard self.tours[tour.boardID] === tour else { return }
            guard let task, let app = self.app,
                  let board = app.manager.boards.first(where: { $0.id == tour.boardID }),
                  let session = app.session(for: board),
                  let confirmed = ConfirmedBrief.reviewed(markdown: task),
                  app.presentEditableBrief(session: session, confirmed: confirmed, verb: agent.id,
                                           verbIsChosen: true, title: "Task for \(agent.name)"),
                  let id = app.briefOrigins.first(where: { $0.value.1.operationID == confirmed.operationID })?.key
            else {
                Trace.line("guide tour v2 feature apps task not sent worded=\(false)")
                tour.appsTaskState = "not sent: it could not be put together"
                self.publish(tour)
                return
            }
            tour.appsTask = task
            tour.appsTaskWrites = writes
            tour.appsTaskBriefID = id
            if writes {
                tour.appsTaskState = "open on the board as a brief, for them to check and send"
                Trace.line("guide tour v2 feature apps task writes=true: the brief waits for their Send id=\(id)")
            } else {
                app.performBriefAction(id, action: "send", boardID: tour.boardID)
                tour.appsTaskState = "sent; \(agent.name) works on it in the background"
                Trace.line("guide tour v2 feature apps task sent id=\(id)")
            }
            Trace.line("guide tour v2 feature apps task worded ms=\(Int(Date().timeIntervalSince(started) * 1000))"
                       + " words=\"\(task.prefix(80))\"")
            tour.trace?.event("feature_apps_task", ["writes": .bool(writes), "sent": .bool(!writes)])
            self.save(tour)
            self.publish(tour)
            self.watchAppsTask(tour, briefID: id)
        }
    }

    private func watchAppsTask(_ tour: Tour, briefID: SurfaceID) {
        Task { [weak self] in
            guard let self, let app = self.app else { return }
            var runID: UUID?
            for _ in 0..<3000 where runID == nil {
                guard self.tours[tour.boardID] === tour else { return }
                runID = app.canvasRegistry.coordinator(for: tour.boardID)?.editableDocument(briefID)?.sent?.runID
                if runID == nil { try? await Task.sleep(for: .milliseconds(200)) }
            }
            guard let runID else {
                Trace.line("guide tour v2 feature apps task never started")
                return
            }
            tour.appsTaskRunID = runID
            // The tour says this result itself; the normal report path keeps it off the live call.
            ChatReplayBoards.shared.markTourVoiced(run: runID)
            if tour.appsTaskWrites {
                tour.appsTaskState = "sent after they checked it; \(tour.appsAgent?.name ?? "the agent") works on it"
            }
            self.save(tour)
            self.publish(tour)
            Trace.line("guide tour v2 feature apps task started run=\(runID.uuidString.prefix(8))")
            while self.tours[tour.boardID] === tour {
                guard let run = app.manager.lookups.runs.first(where: { $0.id == runID }) else { return }
                switch run.state {
                case let .answered(answer):
                    tour.appsTaskState = "done: its answer is on the board"
                    self.publish(tour)
                    Trace.line("guide tour v2 feature apps task answered stop=\(tour.stop.traceName)")
                    tour.trace?.event("feature_apps_task_done", ["stop": .string(tour.stop.traceName)])
                    await self.resultLanded(tour, .init(island: WorkRun.workingIslandID(for: run), failed: false,
                                                        task: tour.appsTask ?? "", apps: true,
                                                        answer: Self.answerText(answer)))
                    return
                case let .failed(reason):
                    tour.appsTaskState = "it did not work out"
                    self.publish(tour)
                    Trace.line("guide tour v2 feature apps task failed: \(reason)")
                    await self.resultLanded(tour, .init(island: WorkRun.workingIslandID(for: run), failed: true,
                                                        task: tour.appsTask ?? "", apps: true))
                    return
                case .cancelled:
                    tour.appsTaskState = "cancelled"
                    self.publish(tour)
                    return
                case .queued, .running:
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    /// Never voiced by the normal report path. During a segment or the walkthrough it waits for that to end (`sayHeldResults`).
    /// At any other stop it lands silently and the guide block says it is on the board.
    private func resultLanded(_ tour: Tour, _ result: HeldResult) async {
        guard tours[tour.boardID] === tour, !(result.apps && tour.appsTaskAnnounced) else { return }
        if tour.stop == .walkthrough || tour.stop == .walkthroughPaused {
            tour.resultsHeld.append(result)
            Trace.line("guide tour v2 feature \(result.traceName) landed at \(tour.stop.traceName): held until "
                       + "the walkthrough ends failed=\(result.failed)")
            return
        }
        if tour.stop == .features, tour.segment != nil {
            tour.resultsHeld.append(result)
            Trace.line("guide tour v2 feature \(result.traceName) landed in segment=\(tour.segment?.rawValue ?? "-"): "
                       + "held until the segment ends failed=\(result.failed)")
            return
        }
        guard tour.stop == .features, callIsUp, !tour.heldByStop else {
            Trace.line("guide tour v2 feature \(result.traceName) landed at \(tour.stop.traceName): not announced")
            return
        }
        await sayResult(tour, result, key: "feature_apps_task_landed")
    }

    private func sayResult(_ tour: Tour, _ result: HeldResult, key: String) async {
        if result.apps { tour.appsTaskAnnounced = true }
        for _ in 0..<40 where app?.voice.isSpeaking == true { try? await Task.sleep(for: .milliseconds(250)) }
        if !result.failed, let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID),
           coordinator.document[result.island] != nil {
            tour.revealOnLine[key, default: []].append(result.island)
        }
        let agent = (result.apps ? tour.appsAgent : tour.agent)?.name ?? "your agent"
        let worded = await GuideLineComposer.line(
            instructions: result.failed
                ? Self.appsTaskFailedInstructions(agent: agent, task: result.task)
                : Self.appsTaskLandedInstructions(agent: agent, task: result.task, answer: result.answer),
            message: "Say it now.", timeout: .seconds(4))
        Trace.line("guide tour v2 feature \(result.traceName) landed: pointed out worded=\(worded != nil) "
                   + "island=\(result.island) failed=\(result.failed) key=\(key)")
        // The fallback claims nothing about how it went: the answer is on the board.
        let fallback = result.failed ? "The task for \(agent) didn't work out."
            : "\(agent) answered. It's on the board."
        await say(worded ?? fallback, key: key, tour: tour)
    }

    private func sayHeldResults(_ tour: Tour, key: String = "apps_task_after_walkthrough") async {
        guard !tour.resultsHeld.isEmpty, tours[tour.boardID] === tour else { return }
        let held = tour.resultsHeld
        tour.resultsHeld = []
        guard callIsUp, !tour.heldByStop else {
            Trace.line("guide tour v2 feature held results dropped: the call is not up count=\(held.count)")
            return
        }
        for (index, result) in held.enumerated() {
            guard tours[tour.boardID] === tour else { return }
            await sayResult(tour, result, key: index == 0 ? key : "\(key)_\(index + 1)")
        }
    }

    /// Its reports are kept off the live call and its result is held like the apps task's.
    func workReleased(boardID: UUID, brief: String, runsBefore: Set<UUID>) {
        guard let tour = tours[boardID], let app else { return }
        Trace.line("guide tour v2 feature work released stop=\(tour.stop.traceName) brief_chars=\(brief.count)")
        Task { [weak self] in
            var run: WorkRun?
            for _ in 0..<150 where run == nil {
                guard let self, self.tours[boardID] === tour else { return }
                run = app.manager.lookups.runs.first { $0.scope.boardID == boardID && !runsBefore.contains($0.id) }
                if run == nil { try? await Task.sleep(for: .milliseconds(200)) }
            }
            guard let runID = run?.id else {
                Trace.line("guide tour v2 feature released work never started")
                return
            }
            ChatReplayBoards.shared.markTourVoiced(run: runID)
            Trace.line("guide tour v2 feature released work started run=\(runID.uuidString.prefix(8))")
            while let self, self.tours[boardID] === tour {
                guard let current = app.manager.lookups.runs.first(where: { $0.id == runID }) else { return }
                let island = WorkRun.workingIslandID(for: current)
                switch current.state {
                case let .answered(answer):
                    await self.resultLanded(tour, .init(island: island, failed: false, task: brief, apps: false,
                                                        answer: Self.answerText(answer)))
                    return
                case .failed:
                    await self.resultLanded(tour, .init(island: island, failed: true, task: brief, apps: false))
                    return
                case .cancelled:
                    return
                case .queued, .running:
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    nonisolated static func answerText(_ answer: LookupAnswer) -> String {
        [answer.spoken, String(answer.detail.prefix(800))]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    struct HeldResult {
        var island: String
        var failed: Bool
        var task: String
        var apps: Bool
        var answer: String = ""
        var traceName: String { apps ? "apps task" : "released work" }
    }

    // MARK: C · The browser

    /// Once per tour, through the browser button's path (`revealBrowserTab`).
    private func openBrowserPage(_ tour: Tour) {
        guard tour.browserPage == nil, let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID) else { return }
        let connected = Set(externalApps(tour).map(AgentAppUsage.appKey))
        let page = BrowserPage.pick(told: tour.otherToolsTold, connected: connected)
        guard let url = URL(string: page.url) else { return }
        do {
            try coordinator.revealBrowserTab(url: url)
            tour.browserPage = page
            Trace.line("guide tour v2 browser opened url=\(page.url) told=\(tour.otherToolsTold.count)")
            tour.trace?.event("browser_opened", ["host": .string(url.host ?? "-")])
        } catch {
            Trace.line("guide tour v2 browser open failed url=\(page.url): \(error.localizedDescription)")
        }
    }

    func pageLoaded(boardID: UUID, url: URL, title: String, text: String) {
        guard let tour = tours[boardID], tour.stop == .features else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        tour.page = (title.trimmingCharacters(in: .whitespacesAndNewlines), url.absoluteString,
                     String(body.prefix(Self.pageCharacterLimit)))
        tour.pageLoadedAt = Date()
        Trace.line("guide tour v2 feature browser page loaded chars=\(body.count) url=\(url.host ?? "-")")
        publish(tour)
    }

    static let pageCharacterLimit = 4000

    // MARK: The segment in the guide block

    private func featureSnapshot(_ tour: Tour) -> FeatureSnapshot? {
        guard tour.stop == .features, let segment = tour.segment else { return nil }
        var f = FeatureSnapshot(segment: segment)
        f.apps = tour.connections?.apps ?? []
        f.composio = tour.connections?.composio ?? []
        f.hasApps = hasApps(tour)
        f.permissions = tour.permissions
        f.transcript = segmentTranscript(tour)
        f.otherToolsAnswers = tour.segmentLines.filter { $0.role == "person" }.count
        f.otherToolsTold = tour.otherToolsTold
        if segment == .browser { f.opened = tour.browserPage }
        if segment == .browser, let page = tour.page {
            f.pageTitle = page.title
            f.pageURL = page.url
            f.pageText = page.text
        }
        f.task = tour.appsTask
        f.taskWrites = tour.appsTaskWrites
        f.taskState = tour.appsTaskState
        if segment == .apps {
            f.usage = tour.appUsage?.facts() ?? []
            f.offer = tour.appsOffer?.sentence
        }
        f.shownApps = tour.shownApps
        f.moreApps = tour.moreApps
        f.onBoard = onBoard(tour)
        f.asks = !tour.featuresQuiet
        f.ending = tour.segmentEndPending != nil
        f.sideQuestions = tour.sideQuestions
        return f
    }

    /// What the tour put on the board, and why, so the voice can answer "why did it show this?".
    private func onBoard(_ tour: Tour) -> [String] {
        guard let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID) else { return [] }
        func present(_ id: String?) -> Bool { id.map { coordinator.document[$0] != nil } ?? false }
        let agent = tour.agent?.name ?? "their agent"
        var items: [String] = []
        if tour.replayWanted, tour.record == nil, !tour.replayUnavailable, present(tour.resultIslandID) {
            items.append("A working island, \"\(ChatReplayBoards.scriptJobTitle)\": \(agent) is reading one of their "
                         + "recent chats in the background and picking the moments that matter, so the app can replay "
                         + "that chat on its own board as it would have gone on Bicycle. It is what they said yes to; "
                         + "the feature steps fill the wait, and the replay follows when it is ready.")
        }
        if present(Self.appUsageIslandID), let usage = tour.appUsage {
            items.append("A card, \"What your agents did in your apps\": the tour's apps step. A donut of the "
                         + "\(usage.calls) app calls their agents made in the last 30 days, per app, counted from the "
                         + "agents' own saved chats on this Mac, with the top apps listed. It is there to show what "
                         + "Bicycle can do with their apps, from what they already do, while the replay builds.")
        }
        if present(Self.connectedIslandID) {
            items.append("A card, \"Connected here\": the tour's apps step. The apps their agents on this Mac can "
                         + "reach, read from the agents' own settings, each with its logo. It is there to show what "
                         + "Bicycle can do with their apps while the replay builds; it lists connections because "
                         + "there were no app calls in their saved chats to count.")
        }
        if present(tour.appsTaskBriefID), let task = tour.appsTask {
            items.append("A brief, \"Task for \(tour.appsAgent?.name ?? agent)\": the task they agreed to in the apps step (\(task)); it is "
                         + (tour.appsTaskState ?? "being sent") + ".")
        }
        return items
    }

    // MARK: - Stop 5: the wait

    private func toReplayOrNextBoard(_ tour: Tour) async {
        guard tours[tour.boardID] === tour else { return }
        if tour.record != nil, !tour.walkthroughDone {
            Trace.line("guide tour v2 features over, replay ready: to the walkthrough")
            await walkthroughWhenCallIsUp(tour, announce: true)
        } else if tour.replayPending {
            Trace.line("guide tour v2 features over, replay pending: waiting on the agent")
            await toWaiting(tour)
        } else {
            let failed = tour.replayUnavailable && tour.jobSentAt != nil
            Trace.line("guide tour v2 features over, no replay failed=\(failed): to the next board")
            if failed { await say(Self.replayFailedLine, key: "replay_failed", tour: tour) }
            await nextBoardAfterReplay(tour)
        }
    }

    private func nextBoardAfterReplay(_ tour: Tour) async {
        guard let app, tours[tour.boardID] === tour else { return }
        callShownOn = nil
        replayCaption = nil
        if app.selectedBoard?.id != tour.boardID {
            app.manager.selectedSessionID = tour.boardID.uuidString
            try? await Task.sleep(for: .milliseconds(500))
        }
        await sayHeldResults(tour)
        await sayNextBoard(tour)
    }

    private func showNextBoardChoice(_ tour: Tour) {
        guard let model = pickers[tour.boardID] else { return }
        let replayName = canContinue(tour) ? replayBoardName(tour) : nil
        model.replayBoardName = replayName
        model.onBackToReplay = { [weak self] in
            guard let self, let tour = self.tours[tour.boardID], tour.stop == .sessions else { return }
            Trace.line("guide tour v2 next board by click=back_to_replay stop=\(tour.stop)")
            tour.trace?.event("next_board", ["choice": .string("continue_chat"), "source": .string("click")])
            Task { await self.continueChat(tour) }
        }
        mintCloseIsland(tour)
        let placed = app?.canvasRegistry.coordinator(for: tour.boardID)?
            .document[NativeIslandCatalog.guideFirstBoard.objectID] != nil
        Trace.line("guide tour v2 next board choice shown stop=\(tour.stop) placed=\(placed)"
                   + " back_to_replay=\(replayName != nil) sessions=\(model.sessions.shown?.count ?? 0)")
        tour.trace?.event("next_board_choice_shown", ["stop": .string(tour.stop.traceName),
                                                      "placed": .bool(placed)])
    }

    private func sayNextBoard(_ tour: Tour) async {
        let fixed = toNextBoard(tour)
        showDocsCard(reason: "next_board")
        // The voice model words the choice; the fixed line when it cannot.
        let replayName = canContinue(tour) ? replayBoardName(tour) : nil
        let wording = Task {
            await GuideLineComposer.line(
                instructions: Self.nextBoardInstructions(canContinue: replayName != nil, replayBoard: replayName),
                message: "Say it now.", timeout: .seconds(5))
        }
        if !tour.sidebarShown {
            tour.sidebarShown = true
            save(tour)
            await sayBugReportLine(tour)
            guard tours[tour.boardID] === tour, tour.stop == .sessions else { return }
            let wasCollapsed = UserDefaults.standard.bool(forKey: Self.sidebarCollapsedKey)
            if wasCollapsed { UserDefaults.standard.set(false, forKey: Self.sidebarCollapsedKey) }
            highlightsNewBoard = true
            Trace.line("guide tour v2 sidebar rows shown opened=\(wasCollapsed)")
            tour.trace?.event("sidebar_rows_shown", ["opened": .bool(wasCollapsed)])
            _ = await say(Self.sidebarLine, key: "sidebar_rows", tour: tour)
            let boardID = tour.boardID
            Task { [weak self] in
                try? await Task.sleep(for: Self.sidebarHighlightHold)
                guard let self, self.tours[boardID] != nil else { return }
                self.highlightsNewBoard = false
            }
            guard tours[tour.boardID] === tour, tour.stop == .sessions else { return }
        }
        let worded = await wording.value
        guard tours[tour.boardID] === tour, tour.stop == .sessions else { return }
        let line = worded.flatMap { $0.contains("?") ? $0 : nil } ?? fixed
        tour.nextBoardAsked = line
        publish(tour)
        Trace.line("guide tour v2 next board line worded=\(worded != nil)")
        _ = await say(line, key: "next_board", tour: tour)
    }

    /// A circle holds 2.6 s, so each is lit again until its line ends.
    private func sayBugReportLine(_ tour: Tour) async {
        let record = ControlPointer.recordButton
        let email = ControlPointer.emailFoundersButton
        Trace.line("guide tour v2 bug report line shown target=\(record),\(email)"
                   + " address=\(Self.bugReportAddress)")
        let recordShown = await sayPointing(Self.bugReportRecordLine, key: "bug_report", at: record, tour: tour)
        let emailShown = await sayPointing(Self.bugReportSendLine, key: "bug_report_send", at: email, tour: tour)
        Trace.line("guide tour v2 bug report rings record_on_screen=\(recordShown) email_on_screen=\(emailShown)")
        tour.trace?.event("bug_report_line", ["on_screen": .bool(recordShown),
                                              "email_on_screen": .bool(emailShown)])
    }

    /// True when the control was on screen to circle.
    private func sayPointing(_ line: String, key: String, at control: String, tour: Tour) async -> Bool {
        let shown = ControlPointerStore.shared.point(control)
        let relight = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2300))
                if Task.isCancelled { break }
                _ = ControlPointerStore.shared.point(control)
            }
        }
        _ = await say(line, key: key, tour: tour)
        relight.cancel()
        return shown
    }

    /// `BoardSidebarDock`'s `@AppStorage` key.
    static let sidebarCollapsedKey = "sidebarCollapsed"

    private func prepareIsland(_ tour: Tour) async {
        let boardID = tour.boardID
        guard pickers[boardID] == nil else { return }
        let sessions = FirstBoardSessions()
        await sessions.load(harnesses: Set(tour.agents.map(\.id)))
        let model = GuideFirstBoardModel(agents: tour.agents.map(\.id), sessions: sessions)
        model.onChoice = { [weak self] choice in self?.picked(choice, boardID: boardID, source: "click") }
        pickers[boardID] = model
    }

    private func mintCloseIsland(_ tour: Tour) {
        guard let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID) else { return }
        let entry = NativeIslandCatalog.guideFirstBoard
        if coordinator.document[entry.objectID] == nil {
            let result = coordinator.mintIsland(id: entry.objectID, type: entry.type, title: entry.title,
                                                document: nil, parentIslandID: nil,
                                                size: entry.defaultFrame.size, cause: "guide_tour")
            guard case .applied = result else {
                Trace.line("guide tour v2 next board island not placed result=\(result)")
                tour.trace?.event("next_board_island_not_placed")
                return
            }
        }
        _ = coordinator.showRequested(Address(surface: entry.objectID))
    }

    /// During the segments it waits for them to end; at the next board the card goes in view. The next board's question still stands.
    private func replayReadyAtStop(_ tour: Tour) async {
        switch tour.stop {
        case .features:
            // The segment in hand finishes first.
            Trace.line("guide tour v2 replay ready, held until segments end left=\(segmentsLeft(tour).count)"
                       + " segment=\(tour.segment?.rawValue ?? "-")")
            tour.trace?.event("replay_ready_in_features", ["segment": .string(tour.segment?.rawValue ?? "none")])
            publish(tour)
            return
        case .sessions:
            break
        case .optionKey, .walk, .walkPaused, .agentOffer, .brief, .waiting, .walkthrough, .walkthroughPaused, .done:
            Trace.line("guide tour v2 replay ready stop=\(tour.stop): nothing to show here")
            return
        }
        guard !tour.replayReadyShown else { return }
        tour.replayReadyShown = true
        let callOn = callIsUp
        refreshReplayCTA(tour)
        Trace.line("guide tour v2 replay ready at \(tour.stop.traceName): card in view call_up=\(callOn)"
                   + " said=\(callOn)")
        tour.trace?.event("replay_ready_at_stop", ["stop": .string(tour.stop.traceName), "call_up": .bool(callOn)])
        guard callOn else { return }
        await say(Self.replayReadyLine, key: "replay_ready_at_stop", tour: tour)
    }

    static let replyWait: TimeInterval = 6

    /// What was left (the next board) follows the walkthrough.
    private func showReplayPressed(_ tour: Tour, source: String) async {
        let from = tour.stop
        guard tours[tour.boardID] === tour, tour.record != nil, !tour.walkthroughDone, !tour.showingReplay,
              ![.waiting, .walkthrough, .walkthroughPaused, .done].contains(from) else {
            Trace.line("guide tour v2 show me the replay source=\(source) stop=\(from): not taken")
            return
        }
        let callWasUp = callIsUp
        tour.showingReplay = true
        tour.unansweredStop = nil
        Trace.line("guide tour v2 show me the replay pressed source=\(source) stop=\(from) call_up=\(callWasUp)")
        tour.trace?.event("replay_ready_pressed", ["source": .string(source), "stop": .string(from.traceName),
                                                   "call_up": .bool(callWasUp)])
        // The stop's question ends first, so no answer to it is read.
        tour.stop = .waiting
        save(tour)
        publish(tour)
        updatePatience(reason: "show_replay")
        endPendingQuestion(tour, at: from)
        refreshReplayCTA(tour)
        if !callWasUp, tours[tour.boardID] === tour {
            let live = await startCall(tour)
            Trace.line("guide tour v2 call started for the replay live=\(live) stop=\(from)")
            tour.trace?.event("call_restarted", ["live": .bool(live), "source": .string("show_replay")])
            // The call's greeting state settles first.
            try? await Task.sleep(for: .milliseconds(600))
        }
        tour.showingReplay = false
        refreshReplayCTA(tour)
        guard tours[tour.boardID] === tour, tour.stop == .waiting else { return }
        await walkthroughWhenCallIsUp(tour)
    }

    private func endPendingQuestion(_ tour: Tour, at stop: Stop) {
        guard stop == .features else { return }
        Trace.line("guide tour v2 feature segments ended by show me the replay"
                   + " segment=\(tour.segment?.rawValue ?? "-")")
        tour.featuresDone = true
        tour.segment = nil
        save(tour)
    }

    private func reaskLine(_ tour: Tour) -> String? {
        switch tour.stop {
        case .agentOffer:
            return tour.agent.map { Self.offerLine($0.name) }
        case .features:
            guard let last = tour.segmentLines.last, last.role == "bicycle", last.text.contains("?") else { return nil }
            return last.text
        case .sessions:
            if let folder = tour.chosenFolder {
                return Self.folderChatsLine(count: tour.folderSessions.count,
                                            folder: URL(fileURLWithPath: folder).lastPathComponent)
            }
            if let asked = tour.nextBoardAsked { return asked }
            let name = canContinue(tour) ? replayBoardName(tour) : nil
            return Self.nextBoardLine(canContinue: name != nil)
        case .optionKey, .walk, .walkPaused, .brief, .waiting, .walkthrough, .walkthroughPaused, .done:
            return nil
        }
    }

    /// A call that stopped right after a question asks it once more on return, unless the person spoke first.
    private func reaskOnResume(_ tour: Tour, stop: Stop) async {
        let resumed = Date()
        for _ in 0..<50 where app?.voice.conversation.status != .live {
            try? await Task.sleep(for: .milliseconds(200))
        }
        // The call's greeting state settles first.
        try? await Task.sleep(for: .milliseconds(600))
        guard tours[tour.boardID] === tour, tour.stop == stop, !tour.reaskedAtThisStop, !tour.showingReplay,
              app?.voice.conversation.status == .live, let line = reaskLine(tour) else { return }
        guard tour.lastTurn < resumed else {
            Trace.line("guide tour v2 call back at \(stop.traceName): the person spoke first, not asked again")
            return
        }
        tour.reaskedAtThisStop = true
        Trace.line("guide tour v2 call back at \(stop.traceName) with its question unanswered: asked again")
        tour.trace?.event("question_reasked", ["stop": .string(stop.traceName)])
        await say(line, key: "reask_\(stop.traceName)", tour: tour)
    }

    private func toWaiting(_ tour: Tour) async {
        tour.stop = .waiting
        save(tour)
        publish(tour)
        if let id = tour.resultIslandID, let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID),
           coordinator.document[id] != nil {
            // Boards saved by an older build may hold it minimized.
            if coordinator.document[id]?.island?.minimized == true {
                _ = coordinator.setMinimized(islandID: id, false)
                Trace.line("guide tour v2 waiting: working island restored id=\(id)")
            }
            let shown = coordinator.showRequested(Address(surface: id))
            tour.workingPlace = coordinator.canvas.placeInView(id)
            Trace.line("guide tour v2 waiting: camera on the working island id=\(id) shown=\(shown)"
                       + " place=\(tour.workingPlace ?? "unknown")")
            publish(tour)
        }
        tour.trace?.event("waiting", ["scripted": .bool(tour.script != nil), "replaying": .bool(tour.replayRunning)])
        let agent = tour.picked.flatMap { picked in tour.agents.first { $0.id == picked.agent }?.name }
            ?? tour.agent?.name ?? "Your agent"
        await say(Self.waitingLine(agent, scripted: tour.script != nil, place: tour.workingPlace),
                  key: "waiting", tour: tour)
        // It may have landed during the line.
        await replayLanded(tour)
    }

    // MARK: - Stop 6: the walkthrough of the replayed chat

    private func startWalkthrough(_ tour: Tour, pressedAt: Date? = nil) async {
        guard let app, let record = tour.record, let script = tour.script, let id = tour.replayBoardID,
              app.manager.boards.contains(where: { $0.id == id }) else {
            Trace.line("guide tour v2 walkthrough not possible: to the next board")
            await nextBoardAfterReplay(tour)
            return
        }
        releaseReplayBoard(tour)
        Trace.line("guide tour v2 walkthrough starts board=\(id.uuidString.prefix(8)) "
                   + "steps=\(min(record.steps.count, ChatReplayScript.stepRange.upperBound))")
        tour.openingReplay = false
        minimizeReplayCard(tour)
        tour.stop = .walkthrough
        tour.walkthroughIndex = 0
        save(tour)
        publish(tour)
        tour.trace?.event("walkthrough_started", ["steps": .int(record.steps.count),
                                                  "shown_steps": .int(record.steps.filter(Self.showsSomething).count)])
        // The intro is said while the board opens, which takes ~2 s.
        let agent = tour.agents.first { $0.id == tour.picked?.agent }?.name ?? tour.agent?.name ?? "your agent"
        // No overview; the first step's island is maximized while the intro is said.
        tour.saidInputKinds = []
        tour.askedLines = [:]
        if let first = record.steps.first(where: { $0.failure == nil }) { prepareAskedLine(tour, first, agent: agent) }
        let opening = Task { @MainActor in
            await self.showReplayBoard(tour)
            if let first = record.steps.firstIndex(where: { $0.failure == nil }) {
                self.presentStep(tour, record.steps[first])
            }
        }
        let first = record.steps.first(where: { $0.failure == nil })
        let firstScript = first.flatMap { step in
            script.steps.indices.contains(step.index - 1) ? script.steps[step.index - 1] : nil
        }
        let original = firstScript?.recordedAnswer.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let framing = Task { @MainActor () -> String? in
            guard !original.isEmpty, let first else { return nil }
            await opening.value
            let document = Self.primaryIsland(first).flatMap {
                app.canvasRegistry.coordinator(for: id)?.document[$0]?.island?.document?.text
            }
            return await GuideLineComposer.line(
                instructions: Self.beforeAfterInstructions(agent: agent, person: first.person, original: original,
                                                           island: document),
                message: "Say it now.", timeout: .seconds(6))
        }
        await sayOrRetry(Self.walkthroughLine(script, agent: agent), key: "walkthrough_intro", tour: tour,
                         onStart: pressedAt.map { pressed in { @Sendable in
                             Trace.line("guide tour v2 show me to narration ms="
                                        + "\(Int(Date().timeIntervalSince(pressed) * 1000))")
                         } }, pane: first.map { (boardID: id, step: $0) })
        await opening.value
        let framed = await framing.value.map {
            Self.checkedAgentName($0, agent: agent, key: "walkthrough_before_after")
        }
        Trace.line("guide tour v2 walkthrough before-after line worded=\(framed != nil)")
        if let framed, tour.stop == .walkthrough {
            let reply = ReplayChatPane.Part.reply.rawValue
            let island = first.flatMap { narrationIsland($0, boardID: id) } ?? ""
            await sayOrRetry("⟨hl:\(reply)⟩" + framed, key: "walkthrough_before_after", tour: tour,
                             cues: (boardID: id, island: island, keys: [reply]))
        }
        guard tour.stop == .walkthrough else { return }
        await walkthroughOn(tour)
    }

    nonisolated static func beforeAfterInstructions(agent: String, person: String, original: String,
                                                    island: String?) -> String {
        """
        You are Ada, the voice of Bicycle and the guide of a short tour, on a live voice call with a person. You have already introduced yourself: never say your name or "this is Bicycle". You now show them a \
        replay of a past chat they had with \(agent). On the left of the screen, the chat shows as it looked in \
        \(agent): their message and the text reply. On the right, the board shows the same answer as an island.
        Goal: one or two short sentences, 30 words or fewer in all. In the chat the answer came back as a long \
        text reply; say what the picture on the board lets them see at a glance about their own topic that the \
        text hid (for example, where the time goes, or which option wins). Use the words of their topic. Do not \
        explain the answer yet, and do not say their question.
        \(walkthroughPlainRule)
        \(agentNameRule(agent))
        Use plain words. No markdown, no lists, no quotes, and never the character "|".
        The person's message in the chat: \(String(person.prefix(300)))
        The original text reply: \(String(original.prefix(1_200)))
        The island, in its own markup: \(String((island ?? "(not drawn yet)").prefix(2_500)))
        """
    }

    /// Said again once when it was cut with no turn: a call starting behind the walkthrough restarts the audio engine.
    @discardableResult
    private func sayOrRetry(_ line: String, key: String, tour: Tour,
                            onStart: (@Sendable () -> Void)? = nil, cues: LineCues? = nil,
                            pane: LinePane? = nil) async -> String {
        let started = Date()
        let heard = await say(line, key: key, tour: tour, onStart: onStart, cues: cues, pane: pane)
        guard heard == "cut" || heard == "not_played", tour.lastTurn < started, !tour.heldByStop,
              tours[tour.boardID] === tour, tour.stop == .walkthrough else { return heard }
        Trace.line("guide tour v2 walkthrough line \(key) \(heard) with no turn; saying it again")
        try? await Task.sleep(for: .milliseconds(300))
        return await say(line, key: key + "_again", tour: tour, cues: cues, pane: pane)
    }

    /// Leading `⟨…⟩` markers and spaces are skipped.
    nonisolated static func capitalizedStart(_ line: String) -> String {
        var index = line.startIndex
        while index < line.endIndex {
            if line[index] == "⟨", let close = line[index...].firstIndex(of: "⟩") {
                index = line.index(after: close)
            } else if line[index].isWhitespace {
                index = line.index(after: index)
            } else {
                break
            }
        }
        guard index < line.endIndex, line[index].isLowercase else { return line }
        return line.replacingCharacters(in: index...index, with: line[index].uppercased())
    }

    typealias LineCues = (boardID: UUID, island: String, keys: Set<String>)
    typealias LinePane = (boardID: UUID, step: ReplayRecord.Step)

    struct StepNarration: Sendable {
        let line: String
        let island: String
        let keys: Set<String>
    }

    /// Nil when the step left no document island, there is no route, or the call failed: the script's narration is said.
    private func stepNarration(_ tour: Tour, _ step: ReplayRecord.Step, scriptStep: ReplayScript.Step?,
                               boardID: UUID, agent: String) async -> StepNarration? {
        guard step.walkRoot == nil, step.videoIslandID == nil,
              let coordinator = app?.canvasRegistry.coordinator(for: boardID),
              let island = narrationIsland(step, boardID: boardID),
              let document = coordinator.document[island]?.island?.document?.text, !document.isEmpty else {
            return nil
        }
        let rows = Self.narrationCueRows(CueTable.island(island, document: document), document: document)
        let started = Date()
        let composed = await GuideLineComposer.line(
            instructions: Self.stepNarrationInstructions(
                agent: agent, person: step.person, recordedAnswer: scriptStep?.recordedAnswer ?? "",
                plannedLine: step.narration, document: document, rows: rows),
            message: "Say it now.", timeout: .seconds(8))
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let raw = composed else {
            Trace.line("guide tour v2 walkthrough step \(step.index) narration worded=false ms=\(ms)")
            return nil
        }
        let worded = Self.checkedAgentName(raw, agent: agent, key: "walkthrough_step_\(step.index)")
        let keys = Set(rows.map(\.key))
        let paneKeys = Set(ReplayChatPane.Part.allCases.map(\.rawValue))
        let named = WalkPlayer.cues(in: worded, surface: island).cues.compactMap(\.address.part)
        Trace.line("guide tour v2 walkthrough step \(step.index) narration worded=true ms=\(ms) island=\(island) "
                   + "offered=\(rows.count) marked=\(named.joined(separator: ",")) "
                   + "pane=\(named.filter(paneKeys.contains).joined(separator: ",")) "
                   + "unknown=\(named.filter { !keys.contains($0) && !paneKeys.contains($0) }.joined(separator: ","))")
        return StepNarration(line: worded, island: island, keys: keys)
    }

    private func narrationIsland(_ step: ReplayRecord.Step, boardID: UUID) -> String? {
        guard let coordinator = app?.canvasRegistry.coordinator(for: boardID) else { return nil }
        return step.islandIDs.first { coordinator.document[$0]?.island?.document != nil }
    }

    /// Leaves out `root` (a plain show of it ends the boxes' glow) and arrows (no element of their own).
    nonisolated static func narrationCueRows(_ table: CueTable, document: String) -> [CueTable.Row] {
        let edges = Set(document.split(separator: "\n").compactMap { raw -> String? in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let equals = line.firstIndex(of: "=") else { return nil }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("FlowEdge(") else { return nil }
            return line[..<equals].trimmingCharacters(in: .whitespaces)
        })
        return table.rows.filter { $0.key != "root" && $0.address.part != nil && !edges.contains($0.key) }
    }

    /// Nothing here is said as it stands.
    nonisolated static func stepNarrationInstructions(agent: String, person: String, recordedAnswer: String,
                                                      plannedLine: String, document: String,
                                                      rows: [CueTable.Row]) -> String {
        let list = rows.isEmpty ? "(no blocks to mark)" : rows.map { "- \($0.key): \($0.label)" }
            .joined(separator: "\n")
        let markerExample = rows.first.map { "⟨hl:\($0.key)⟩ before the words about \"\($0.label.prefix(40))\"" }
            ?? "a marker with a real id"
        return """
        You are Ada, the voice of Bicycle and the guide of a short tour, on a live voice call with a person. You have already introduced yourself: never say your name or "this is Bicycle". The screen shows one \
        step of a past chat they had with \(agent), replayed. On the left, a chat pane shows the step as it \
        looked in \(agent): the person's message on top and \(agent)'s text reply under it. On the right, the \
        board shows the same answer as a Bicycle island. The person's message was just said aloud, and it lit \
        in the chat pane while it played.
        Goal: finish the step in two short sentences, 35 words or fewer in all. The line is about them and \
        what they were trying to figure out, not about the drawing.
        - First, in a few words, what \(agent)'s reply was like for them (for example, a long wall of text to \
        dig through). Write ⟨hl:\(ReplayChatPane.Part.reply.rawValue)⟩ right before those words, once, so the \
        reply lights in the chat pane.
        - Then the benefit: what the picture lets them see at a glance about their own topic that the text \
        hid (for example, where the delay comes from, or what broke first). Use the words of their topic. \
        Right before the words about one part of the answer, you may write a marker with the id of the part \
        that shows it, from the list below, for example \(markerExample); it lights while those words play. \
        At most one marker in each sentence, two in all. Use only ids from the list. The markers are not \
        spoken.
        - \(walkthroughPlainRule)
        - \(agentNameRule(agent))
        - When something went wrong for them, say what went wrong, in their terms.
        - Do not read numbers, scores, times or lists aloud. They stay on the screen for the person to read.
        - Use only facts on the island or in the recorded answer. Do not add facts.
        - Talk to the person as "you". Use plain words. No markdown, no lists, no quotes, never the \
        character "|".
        - Do not say the person's message again, and do not mark their message.
        Blocks you can mark:
        \(list)
        The person's message: \(String(person.prefix(300)))
        The recorded answer from the chat: \(String(recordedAnswer.prefix(1_200)))
        A line the replay planned for this step, as a hint only: \(String(plannedLine.prefix(300)))
        The island, in its own markup: \(String(document.prefix(3_500)))
        """
    }

    /// Waits for the board's own canvas to replace the one the replay built off screen.
    private func showReplayBoard(_ tour: Tour) async {
        guard let app, let id = tour.replayBoardID else { return }
        callShownOn = id
        guard app.selectedBoard?.id != id else { return }
        let before = app.canvasRegistry.coordinator(for: id)
        app.manager.selectedSessionID = id.uuidString
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(150))
            if let now = app.canvasRegistry.coordinator(for: id), now !== before { break }
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// A turn pauses it; the step plays again on "carry on". Failed steps are skipped.
    private func walkthroughOn(_ tour: Tour) async {
        guard let app, let id = tour.replayBoardID, tour.stop == .walkthrough else { return }
        await showReplayBoard(tour)
        var waitingFor: Int?
        while tour.stop == .walkthrough, tours[tour.boardID] === tour {
            await holdWhileStopped(tour, before: "walkthrough_step_\(tour.walkthroughIndex + 1)")
            guard tour.stop == .walkthrough, tours[tour.boardID] === tour else { return }
            guard let record = tour.record else { return }
            let index = tour.walkthroughIndex
            // At most two steps.
            guard index < ChatReplayScript.stepRange.upperBound else { break }
            if index >= record.steps.count {
                guard tour.replayRunning || tour.makingReplayBoard else { break }
                if waitingFor != index {
                    waitingFor = index
                    Trace.line("guide tour v2 walkthrough waits for step \(index + 1) to be drawn")
                    tour.trace?.event("walkthrough_waits", ["step": .int(index + 1)])
                }
                try? await Task.sleep(for: .milliseconds(300))
                continue
            }
            let step = record.steps[index]
            let n = index + 1
            let total = max(record.steps.count, tour.feed?.expectedCount ?? 0)
            guard step.failure == nil else {
                tour.trace?.event("walkthrough_step", ["n": .int(n), "of": .int(total), "skipped": .bool(true)])
                tour.walkthroughIndex += 1
                continue
            }
            let scriptStep = tour.script?.steps.indices.contains(index) == true ? tour.script?.steps[index] : nil
            let coordinator = app.canvasRegistry.coordinator(for: id)
            replayCaption = (id, step.person)
            let agentName = tour.agents.first { $0.id == tour.picked?.agent }?.name ?? tour.agent?.name ?? "your agent"
            let narrating = Task { @MainActor in
                await self.stepNarration(tour, step, scriptStep: scriptStep, boardID: id, agent: agentName)
            }
            // The view goes to this step's island before its question, so nothing of the previous step stays on screen.
            coordinator?.canvas.litEdgeID = tour.stepEdges[n]
            var shown: String?
            if step.walkRoot == nil {
                shown = presentStep(tour, step)
                Trace.line("guide tour v2 walkthrough step \(n) shows island=\(shown ?? "-") shown=\(shown != nil)")
            }
            let island = narrationIsland(step, boardID: id) ?? ""
            let asked = await askedLine(tour, step, agent: agentName)
            if index + 1 < record.steps.count { prepareAskedLine(tour, record.steps[index + 1], agent: agentName) }
            await sayOrRetry("⟨hl:\(ReplayChatPane.Part.question.rawValue)⟩" + asked,
                             key: "walkthrough_question_\(n)", tour: tour,
                             cues: (boardID: id, island: island, keys: [ReplayChatPane.Part.question.rawValue]),
                             pane: (boardID: id, step: step))
            guard tour.stop == .walkthrough else { return }
            if let line = inputKindLine(tour, scriptStep) {
                await sayOrRetry(line, key: "walkthrough_input_\(n)", tour: tour)
                guard tour.stop == .walkthrough else { return }
            }
            var walked = false
            if let root = step.walkRoot.map(Self.address) {
                putAwayPresented(tour)
                let outcome = await app.stagingFactory.walkPlayer(for: id).play(root: root, from: 0)
                if case .noWalk = outcome {} else { walked = true }
                guard tour.stop == .walkthrough else { return }
                if !walked {
                    shown = presentStep(tour, step)
                    Trace.line("guide tour v2 walkthrough step \(n) shows island=\(shown ?? "-") shown=\(shown != nil)")
                }
            }
            tour.trace?.event("walkthrough_step", [
                "n": .int(n), "of": .int(total), "skipped": .bool(false), "walk": .bool(walked),
                "islands": .int(step.islandIDs.count), "island_shown": .bool(shown != nil),
                "video": .bool(step.videoIslandID != nil), "arrow": .bool(tour.stepEdges[n] != nil),
                "input_kind": .string(scriptStep?.inputKind ?? "none")])
            let narration = await narrating.value
            guard tour.stop == .walkthrough else { return }
            if let narration, !walked {
                await sayOrRetry(narration.line, key: "walkthrough_step_\(n)", tour: tour,
                                 cues: (boardID: id, island: narration.island,
                                        keys: narration.keys.union(ReplayChatPane.Part.allCases.map(\.rawValue))))
            } else {
                await sayOrRetry(step.narration, key: "walkthrough_step_\(n)", tour: tour)
            }
            coordinator?.canvas.litEdgeID = nil
            guard tour.stop == .walkthrough else { return }
            tour.walkthroughIndex += 1
            save(tour)
            publish(tour)
        }
        app.canvasRegistry.coordinator(for: id)?.canvas.litEdgeID = nil
        if let coordinator = app.canvasRegistry.coordinator(for: id) {
            let lit = coordinator.keptIslandCues.values.flatMap { $0 } + coordinator.keptCueIDs
            coordinator.resetCues(.replyOpened)
            Trace.line("walk highlight on=- off=\(lit.isEmpty ? "-" : lit.joined(separator: ",")) reason=walkthrough_ended")
        }
        guard tour.stop == .walkthrough, tours[tour.boardID] === tour else { return }
        endStepPresentation(tour)
        replayChat = nil
        tour.trace?.event("walkthrough_done", ["steps": .int(tour.record?.steps.count ?? 0)])
        tour.walkthroughDone = true
        Trace.line("guide tour v2 walkthrough done: to the next board")
        await nextBoardAfterReplay(tour)
    }

    /// Lines talked about the drawing and read the message aloud; they must talk about the person.
    nonisolated static let walkthroughPlainRule = "Talk about them and their work, never about the drawing's "
        + "parts. Never use these words: router, scored, score, pipeline, block, node, island, schema, root cause, "
        + "markup, unit, flow chart. Say what things mean, not which box shows them. Never read their message "
        + "word for word; never say an image tag such as [Image #1], a file path or a typo."

    /// The agent's name is given as data, never left to the model: it once said "Alex's reply" for a Codex chat.
    nonisolated static func agentNameRule(_ agent: String) -> String {
        "The agent in the chat is \(agent). Call it only \(agent); never give it, or the person, any other name."
    }

    /// Names that are part of the agent's name ("Claude's" for Claude Code) stay.
    nonisolated static func agentNameCorrected(_ line: String, agent: String) -> (line: String, wrong: [String]) {
        let pattern = #"\b([A-Z][A-Za-z0-9-]*)['’]s(?=\s+(?:[A-Za-z-]+\s+){0,2}(?:reply|replies|answer|answers|"#
            + #"response|responses|text|explanation|explanations|message|messages|words|output)\b)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return (line, []) }
        let own = Set(agent.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let name = agent.trimmingCharacters(in: .whitespaces)
        var out = line
        var wrong: [String] = []
        let ns = line as NSString
        for match in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)).reversed() {
            let found = ns.substring(with: match.range(at: 1))
            guard !own.contains(found.lowercased()), found != "Bicycle", !name.isEmpty,
                  let range = Range(match.range(at: 1), in: out) else { continue }
            out.replaceSubrange(range, with: name)
            wrong.append(found)
        }
        return (out, wrong.reversed())
    }

    nonisolated static func checkedAgentName(_ line: String, agent: String, key: String) -> String {
        let checked = agentNameCorrected(line, agent: agent)
        guard !checked.wrong.isEmpty else { return line }
        Trace.line("guide tour v2 agent name corrected key=\(key) from=\(checked.wrong.joined(separator: ","))"
                   + " to=\"\(agent)\"")
        return capitalizedStart(checked.line)
    }

    nonisolated static func askedLineInstructions(agent: String, person: String, recordedAnswer: String,
                                                  first: Bool) -> String {
        """
        You are Ada, the voice of Bicycle and the guide of a short tour, on a live voice call with a person. You have already introduced yourself: never say your name or "this is Bicycle". The screen shows a \
        past chat they had with \(agent), replayed one moment at a time.
        Goal: one short sentence, 15 words or fewer, on what they were trying to figure out at this point in \
        the chat, in a few plain words of their own topic. Start with "Here you" \
        \(first ? "" : "or \"Then you\" ")and speak to them as "you" (for example: Here you wanted to know \
        why the morning logs showed a delay). If they pasted a screenshot, say what they wanted to know about \
        it.
        \(walkthroughPlainRule)
        \(agentNameRule(agent))
        No markdown, no quotes, never the character "|".
        Their message in the chat: \(String(person.prefix(600)))
        \(agent)'s reply, for context only: \(String(recordedAnswer.prefix(800)))
        """
    }

    private func prepareAskedLine(_ tour: Tour, _ step: ReplayRecord.Step, agent: String) {
        guard tour.askedLines[step.index] == nil else { return }
        let scriptStep = tour.script.flatMap { script in
            script.steps.indices.contains(step.index - 1) ? script.steps[step.index - 1] : nil
        }
        let instructions = Self.askedLineInstructions(agent: agent, person: scriptStep?.person ?? step.person,
                                                      recordedAnswer: scriptStep?.recordedAnswer ?? "",
                                                      first: tour.askedLines.isEmpty)
        tour.askedLines[step.index] = Task {
            await GuideLineComposer.line(instructions: instructions, message: "Say it now.", timeout: .seconds(6))
        }
    }

    private func askedLine(_ tour: Tour, _ step: ReplayRecord.Step, agent: String) async -> String {
        prepareAskedLine(tour, step, agent: agent)
        let worded = await tour.askedLines[step.index]?.value
        Trace.line("guide tour v2 walkthrough step \(step.index) asked line worded=\(worded != nil)")
        return worded.map { Self.checkedAgentName($0, agent: agent, key: "walkthrough_question_\(step.index)") }
            ?? Self.questionLine(step.person)
    }

    /// Their message is never read out.
    nonisolated static func questionLine(_ person: String) -> String {
        person.trimmingCharacters(in: .whitespaces) == "(a screenshot)"
            ? "Here you pasted a screenshot." : "Here's what you asked."
    }

    /// URLs as "this link", no "|", at most `limit` words.
    nonisolated static func spokenWords(_ text: String, limit: Int) -> String {
        var flat = text.replacingOccurrences(of: #"https?://\S+"#, with: "this link", options: .regularExpression)
        flat = flat.replacingOccurrences(of: "|", with: ",")
        let words = flat.split(whereSeparator: \.isWhitespace)
        return words.prefix(limit).joined(separator: " ") + (words.count > limit ? "…" : "")
    }

    nonisolated static func arrowLabel(_ person: String) -> String {
        spokenWords(person, limit: 8)
    }

    /// Each kind is explained once per replay, the first time it comes up.
    static let typedLine = "On Bicycle, you'd just say that out loud."
    static let screenshotLine = "On Bicycle, you'd paste that screenshot on the board and just talk about it."
    static let linkLine = "On Bicycle, you'd paste that link on the board, and the page opens right there."

    private func inputKindLine(_ tour: Tour, _ step: ReplayScript.Step?) -> String? {
        let kind = step?.inputKind ?? "typed"
        guard !tour.saidInputKinds.contains(kind) else { return nil }
        let line: String
        switch kind {
        case "screenshot": line = Self.screenshotLine
        case "link": line = Self.linkLine
        default: line = Self.typedLine
        }
        tour.saidInputKinds.insert(kind)
        return line
    }

    /// The step's island is maximized, the previous one minimized. Nil when the step left none.
    @discardableResult
    private func presentStep(_ tour: Tour, _ step: ReplayRecord.Step) -> String? {
        guard let id = tour.replayBoardID, let coordinator = app?.canvasRegistry.coordinator(for: id),
              let island = ([step.videoIslandID].compactMap { $0 } + step.islandIDs)
                .first(where: { coordinator.document[$0] != nil }) else { return nil }
        if tour.walkthroughPresented != island { putAwayPresented(tour) }
        let presented = coordinator.presentIsland(island)
        if !presented { _ = coordinator.showRequested(Address(surface: island)) }
        tour.walkthroughPresented = island
        Trace.line("guide tour v2 walkthrough step \(step.index) maximized island=\(island) presented=\(presented)")
        return island
    }

    private func putAwayPresented(_ tour: Tour) {
        guard let id = tour.replayBoardID, let coordinator = app?.canvasRegistry.coordinator(for: id),
              let previous = tour.walkthroughPresented else { return }
        tour.walkthroughPresented = nil
        if coordinator.canvas.presentedIslandID == previous {
            coordinator.canvas.endPresentation("guide tour put the walkthrough island away")
        }
        if coordinator.document[previous]?.island?.minimized == false,
           case .applied = coordinator.setMinimized(islandID: previous, true) {
            tour.walkthroughMinimized.insert(previous)
        }
        Trace.line("guide tour v2 walkthrough minimized island=\(previous)")
    }

    private func endStepPresentation(_ tour: Tour) {
        guard let id = tour.replayBoardID, let coordinator = app?.canvasRegistry.coordinator(for: id) else { return }
        if let presented = tour.walkthroughPresented, coordinator.canvas.presentedIslandID == presented {
            coordinator.canvas.endPresentation("guide tour walkthrough ended")
        }
        tour.walkthroughPresented = nil
        for island in tour.walkthroughMinimized where coordinator.document[island]?.island?.minimized == true {
            _ = coordinator.setMinimized(islandID: island, false)
        }
        tour.walkthroughMinimized = []
        layOutReplay(tour, boardID: id)
    }

    private func arrangeReplayStep(_ tour: Tour, _ step: ReplayRecord.Step, boardID: UUID) {
        guard let coordinator = app?.canvasRegistry.coordinator(for: boardID) else { return }
        coordinator.onIslandFittedToContent = { [weak self, weak tour] id in
            guard let self, let tour, tour.liveSteps.contains(where: { $0.islandIDs.contains(id) }) else { return }
            self.queueReplayLayout(tour, boardID: boardID)
        }
        defer { layOutReplay(tour, boardID: boardID) }
        guard let steps = tour.feed?.steps, steps.indices.contains(step.index - 1),
              let island = Self.primaryIsland(step), coordinator.document[island] != nil else { return }
        let scriptStep = steps[step.index - 1]
        var parentIndex = scriptStep.parent(at: step.index)
        var parentIsland: String?
        while let p = parentIndex, parentIsland == nil {
            parentIsland = tour.liveSteps.first { $0.index == p }.flatMap(Self.primaryIsland)
                .flatMap { coordinator.document[$0] != nil ? $0 : nil }
            parentIndex = steps.indices.contains(p - 1) ? steps[p - 1].parent(at: p) : nil
        }
        guard let parentIsland else { return }
        let branch = scriptStep.follows.map { $0 != step.index - 1 } ?? false
        let result = coordinator.addConversationEdge(from: parentIsland, to: island,
                                                     label: Self.arrowLabel(scriptStep.person))
        if case .applied = result { tour.stepEdges[step.index] = "edge-\(parentIsland)-\(island)" }
        Trace.line("guide tour v2 replay arrow step=\(step.index) from=\(parentIsland) branch=\(branch)")
    }

    /// A quarter second after the last request, so a burst of resizes moves the board once.
    private func queueReplayLayout(_ tour: Tour, boardID: UUID) {
        guard !tour.replayLayoutQueued else { return }
        tour.replayLayoutQueued = true
        Task { @MainActor [weak self, weak tour] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, let tour else { return }
            tour.replayLayoutQueued = false
            self.layOutReplay(tour, boardID: boardID)
        }
    }

    /// Gaps are sized so each question label fits at the zoom that shows the whole replay.
    /// Nothing moves while an island is presented, or once the person has moved a replay island.
    private func layOutReplay(_ tour: Tour, boardID: UUID) {
        guard let coordinator = app?.canvasRegistry.coordinator(for: boardID) else { return }
        guard coordinator.canvas.presentedIslandID == nil else { return }
        let document = coordinator.document
        var cells: [[String]] = []
        var seen = Set<String>()
        for step in tour.liveSteps.sorted(by: { $0.index < $1.index }) {
            let ids = ([Self.primaryIsland(step)].compactMap { $0 } + step.islandIDs).filter { id in
                guard !seen.contains(id), let object = document[id], object.kind == .island, !object.hidden
                else { return false }
                seen.insert(id)
                return true
            }
            if !ids.isEmpty { cells.append(ids) }
        }
        let all = cells.flatMap { $0 }
        guard !all.isEmpty else { return }
        if let moved = all.first(where: { document[$0]?.author == .user }) {
            Trace.line("guide tour v2 replay layout skipped: the person moved island=\(moved)")
            return
        }
        if let anchor = all.first(where: { coordinator.openTaskID(holding: $0) != nil }) {
            for id in all where coordinator.openTaskID(holding: id) == nil {
                coordinator.joinTask(of: anchor, island: id, cause: "replay_layout")
            }
        }
        let frames = all.compactMap { id in coordinator.document[id].map { (id, $0.frame) } }
        let sizes = cells.map { $0.compactMap { coordinator.document[$0]?.frame.size } }
        let viewport = coordinator.canvas.viewportSize.width > 0 ? coordinator.canvas.viewportSize
            : BoardSize(width: 1440, height: 900)
        let grid = Self.replayGrid(cells: sizes, viewport: viewport)

        var origin = BoardPoint(x: frames.map(\.1.minX).min() ?? 0, y: frames.map(\.1.minY).min() ?? 0)
        let replaySet = Set(all)
        let others = coordinator.document.objects.values
            .filter { $0.kind == .island && !$0.hidden && !replaySet.contains($0.id) }.map(\.frame)
            + coordinator.canvas.taskAreas.filter { Set($0.islandIDs).isDisjoint(with: replaySet) }.map(\.rect)
        for _ in 0..<20 {
            let rect = BoardRect(origin: origin, size: grid.size).insetBy(dx: -60, dy: -60)
            let blocking = others.filter { $0.intersects(rect) }
            guard let right = blocking.map(\.maxX).max() else { break }
            origin.x = right + 120
        }
        var moved = 0
        for (cell, ids) in cells.enumerated() {
            for (item, id) in ids.enumerated() where grid.origins[cell].indices.contains(item) {
                let target = BoardPoint(x: origin.x + grid.origins[cell][item].x,
                                     y: origin.y + grid.origins[cell][item].y)
                if coordinator.document[id]?.frame.origin != target,
                   coordinator.moveIsland(id, to: target, cause: "replay_layout") { moved += 1 }
            }
        }
        Trace.line("guide tour v2 replay layout cells=\(cells.count) columns=\(grid.columns) "
                   + "row_gap=\(Int(grid.rowGap)) column_gap=\(Int(grid.columnGap)) zoom=\(String(format: "%.2f", grid.zoom)) "
                   + "size=\(Int(grid.size.width))x\(Int(grid.size.height)) moved=\(moved)")
    }

    /// Cells fill columns top to bottom; the column count gives the largest zoom in `viewport`. Gaps fit a 240 × 36 pt label.
    nonisolated static func replayGrid(cells: [[BoardSize]], viewport: BoardSize)
        -> (origins: [[BoardPoint]], size: BoardSize, columns: Int, rowGap: Double, columnGap: Double, zoom: Double) {
        let pill = BoardSize(width: 240, height: 36)
        let margin: Double = 16
        let itemGap = TaskAreaLayout.islandGap
        let cellSizes = cells.map { sizes in
            BoardSize(width: sizes.map(\.width).reduce(0, +) + itemGap * Double(max(0, sizes.count - 1)),
                   height: sizes.map(\.height).max() ?? 0)
        }
        let n = cellSizes.count
        guard n > 0 else { return ([], .zero, 0, 0, 0, 1) }
        let chrome = 2 * (BaseCanvasModel.fitPadding + TaskAreaLayout.padding)

        func layout(columns: Int) -> (origins: [BoardPoint], size: BoardSize, rowGap: Double, columnGap: Double,
                                      zoom: Double) {
            let rows = Int((Double(n) / Double(columns)).rounded(.up))
            let groups = stride(from: 0, to: n, by: rows).map { Array($0..<min($0 + rows, n)) }
            let widths = groups.map { $0.map { cellSizes[$0].width }.max() ?? 0 }
            var zoom: Double = 1
            var rowGap: Double = 0
            var columnGap: Double = 0
            var size = BoardSize.zero
            for _ in 0..<6 {
                // A little under the fitted zoom: the gaps widen the grid, which lowers the zoom.
                let scale = zoom * 0.9
                rowGap = (pill.height + 2 * margin) / scale
                // A label wider than its column adds its overhang to the gap.
                let overhang = widths.map { max(0, (pill.width / scale - $0) / 2) }
                let sticking = zip(overhang, overhang.dropFirst()).map { $0 + $1 }.max() ?? 0
                columnGap = (pill.width + 2 * margin) / scale + sticking
                let heights = groups.map { group in
                    group.map { cellSizes[$0].height }.reduce(0, +) + rowGap * Double(max(0, group.count - 1))
                }
                size = BoardSize(width: widths.reduce(0, +) + columnGap * Double(max(0, groups.count - 1)),
                              height: heights.max() ?? 0)
                let fitted = min(viewport.width / (size.width + chrome),
                                 viewport.height / (size.height + chrome + TaskAreaLayout.labelBand))
                zoom = max(0.05, min(1, fitted))
            }
            var origins = Array(repeating: BoardPoint.zero, count: n)
            var x: Double = 0
            for (column, group) in groups.enumerated() {
                var y: Double = 0
                for index in group {
                    origins[index] = BoardPoint(x: x + (widths[column] - cellSizes[index].width) / 2, y: y)
                    y += cellSizes[index].height + rowGap
                }
                x += widths[column] + columnGap
            }
            return (origins, size, rowGap, columnGap, zoom)
        }

        var best = layout(columns: 1)
        var bestColumns = 1
        if n > 1 {
            for columns in 2...n {
                let candidate = layout(columns: columns)
                if candidate.zoom > best.zoom + 0.001 { best = candidate; bestColumns = columns }
            }
        }
        let origins = cells.indices.map { index -> [BoardPoint] in
            var x = best.origins[index].x
            return cells[index].map { size in
                defer { x += size.width + itemGap }
                return BoardPoint(x: x, y: best.origins[index].y)
            }
        }
        return (origins, best.size, bestColumns, best.rowGap, best.columnGap, best.zoom)
    }

    nonisolated static func primaryIsland(_ step: ReplayRecord.Step) -> String? {
        step.videoIslandID ?? step.islandIDs.first
    }

    private func stopReplayWalk(_ tour: Tour) async {
        guard let id = tour.replayBoardID else { return }
        await app?.stagingFactory.existingWalkPlayer(for: id)?.stop()
    }

    static func address(_ key: String) -> Address {
        guard let mark = key.firstIndex(of: "#") else { return Address(surface: key) }
        return Address(surface: String(key[..<mark]), part: String(key[key.index(after: mark)...]))
    }

    // MARK: - Stop 7: the next board

    /// Returns its line, for the caller to say.
    private func toNextBoard(_ tour: Tour) -> String {
        tour.stop = .sessions
        replayCaption = nil
        save(tour)
        publish(tour)
        let replayName = canContinue(tour) ? replayBoardName(tour) : nil
        Task {
            await self.prepareIsland(tour)
            self.showNextBoardChoice(tour)
        }
        return Self.nextBoardLine(canContinue: replayName != nil)
    }

    private func replayBoardName(_ tour: Tour) -> String? {
        guard let id = tour.replayBoardID else { return nil }
        return app?.manager.boards.first(where: { $0.id == id })?.name
            ?? tour.script.map { String($0.title.prefix(60)) + " on Bicycle" }
    }

    private func nextBoard(_ choice: NextChoice, tour: Tour) async {
        guard tours[tour.boardID] === tour, tour.stop == .sessions else { return }
        switch choice {
        case .continueChat:
            await continueChat(tour)
        case .otherChat:
            await showPicker(tour)
        case .folder:
            await chooseFolder(tour, by: "voice")
        case .freshInFolder:
            guard let folder = tour.chosenFolder else { return }
            pickers[tour.boardID]?.picked = .folder
            await openFolderBoard(URL(fileURLWithPath: folder), boardID: tour.boardID)
        case let .session(session):
            pickers[tour.boardID]?.picked = .session(session)
            await open(.session(session), boardID: tour.boardID)
        case let .folderNamed(url):
            tour.askingFolder = false
            pickers[tour.boardID]?.picked = .folder
            await openFolderBoard(url, boardID: tour.boardID)
        case .otherFolder:
            tour.askingFolder = false
            await chooseFolder(tour, by: "voice")
        case let .openBoard(id):
            await openRecentBoard(tour, id: id)
        }
    }

    private func showPicker(_ tour: Tour) async {
        guard let app else { return }
        callShownOn = nil
        replayCaption = nil
        if app.selectedBoard?.id != tour.boardID { app.manager.selectedSessionID = tour.boardID.uuidString }
        await prepareIsland(tour)
        mintCloseIsland(tour)
        await say(Self.pickAnotherLine, key: "pick_another", tour: tour)
    }

    /// The call moves to the replay board so the person stays hands-free.
    private func continueChat(_ tour: Tour) async {
        guard let app, let id = tour.replayBoardID, let board = app.manager.boards.first(where: { $0.id == id })
        else { return }
        ChatReplayBoards.shared.end(id)
        await say(Self.continueChatLine, key: "continue_chat", tour: tour)
        if let trace = tour.trace {
            let last = trace.lastStop
            trace.end(outcome: "completed", attributes: ["guide_tour.choice": .string("continue_chat")])
            ProductAnalytics.shared.guideTourCompleted(traceID: trace.traceID, lastStop: last,
                                                       choice: "continue_chat", msSinceStart: trace.msSinceStart)
        }
        Trace.line("guide tour v2 finished choice=continue_chat")
        finish(tour.boardID)
        // Selecting this board ends the tour board's call once the tour no longer keeps it; it starts again here.
        if app.selectedBoard?.id != id {
            app.manager.selectedSessionID = id.uuidString
        } else {
            await app.voice.stopConversation(reason: "selection_moved")
        }
        for _ in 0..<50 {
            let status = app.voice.conversation.status
            if status == .idle || status == .failed { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let session = app.session(for: board) else { return }
        await app.voice.startConversation(session: session, repoPath: session.cwd)
        Trace.line("guide tour v2 call on the replayed chat's board live="
                   + "\(app.voice.conversation.status == .live || app.voice.conversation.status == .starting)")
    }

    /// False when no tour points at it.
    func newBoardFromSidebar() -> Bool {
        guard let tour = tours.values.first(where: { $0.stop == .sessions }) else { return false }
        Trace.line("guide tour v2 new board from the sidebar")
        tour.trace?.event("next_board", ["choice": .string("new_session"), "source": .string("sidebar")])
        picked(.newSession, boardID: tour.boardID, source: "sidebar")
        return true
    }

    private func picked(_ choice: GuideTour.Choice, boardID: UUID, source: String) {
        guard let model = pickers[boardID], model.picked == nil else { return }
        if let tour = tours[boardID] {
            // A folder is chosen first; its recent chats, or a fresh start, come after.
            if case .folder = choice {
                Trace.line("guide tour v2 choice=folder source=\(source): the folder dialog")
                tour.trace?.event("next_board", ["choice": .string("new_board"), "source": .string(source)])
                Task { await self.chooseFolder(tour, by: source) }
                return
            }
            if case .newSession = choice, let folder = tour.chosenFolder {
                model.picked = choice
                Trace.line("guide tour v2 choice=fresh_in_folder source=\(source)")
                tour.trace?.event("next_board", ["choice": .string("fresh_in_folder"), "source": .string(source)])
                Task { await self.openFolderBoard(URL(fileURLWithPath: folder), boardID: boardID) }
                return
            }
        }
        model.picked = choice
        Trace.line("guide tour v2 choice=\(choice) source=\(source)")
        if source == "click" {
            tours[boardID]?.trace?.event("next_board", ["choice": .string(Self.choiceKind(choice)),
                                                        "source": .string(source)])
        }
        Task { await self.open(choice, boardID: boardID) }
    }

    private func open(_ choice: GuideTour.Choice, boardID: UUID) async {
        guard let app else { return }
        let note = tours[boardID].flatMap(Self.continuityNote)
        switch choice {
        case .newSession:
            app.createNewBoard(source: "guide_tour", introduction: note)
        case .folder:
            guard let url = Self.runFolderPanel() else {
                pickers[boardID]?.picked = nil
                if let tour = tours[boardID] {
                    tour.trace?.event("folder_panel_cancelled")
                    await say(Self.nextBoardLine(canContinue: canContinue(tour)),
                              key: "next_board", tour: tour)
                }
                return
            }
            await openFolderBoard(url, boardID: boardID)
            return
        case let .session(session):
            let resumed = await OffPool.run { ResumedSession.read(session) }
            let board = Board.headless(name: String(session.title.prefix(60)), cwd: session.cwd,
                                       agent: session.harness)
            app.createBoard(name: board.name, cwd: board.cwd, target: board.target, source: "guide_tour",
                            resuming: resumed, introduction: note)
        }
        completed(Self.choiceKind(choice), boardID: boardID)
    }

    private func completed(_ choice: String, boardID: UUID) {
        Trace.line("guide tour v2 finished choice=\(choice)")
        if let trace = tours[boardID]?.trace {
            let last = trace.lastStop
            trace.end(outcome: "completed", attributes: ["guide_tour.choice": .string(choice)])
            ProductAnalytics.shared.guideTourCompleted(traceID: trace.traceID, lastStop: last,
                                                       choice: choice, msSinceStart: trace.msSinceStart)
        }
        pickers[boardID]?.picked = nil
        finish(boardID)
    }

    static func runFolderPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }

    private func openFolderBoard(_ url: URL, boardID: UUID) async {
        guard let app else { return }
        let note = tours[boardID].flatMap(Self.continuityNote)
        let board = Board.headless(name: url.lastPathComponent, cwd: url.path, agent: AppSettings.baseHarness)
        app.createBoard(name: board.name, cwd: board.cwd, target: board.target, source: "guide_tour",
                        introduction: note)
        completed("new_board", boardID: boardID)
    }

    /// A chosen folder shows its recent chats or a fresh start; one with no chats gets a blank board at once.
    private func chooseFolder(_ tour: Tour, by: String) async {
        guard tours[tour.boardID] === tour else { return }
        let boardID = tour.boardID
        pickers[boardID]?.picked = .folder
        Trace.line("guide tour v2 next board folder chooser opened by=\(by)")
        tour.trace?.event("folder_chooser_opened", ["by": .string(by)])
        if by == "voice" {
            Task { _ = await self.say(Self.pickFolderLine, key: "pick_folder", tour: tour) }
            // The line starts before the modal window takes the main thread.
            try? await Task.sleep(for: .milliseconds(250))
            guard tours[boardID] === tour else { return }
        }
        guard let url = Self.runFolderPanel() else {
            pickers[boardID]?.picked = nil
            tour.trace?.event("folder_panel_cancelled")
            Trace.line("guide tour v2 next board folder chooser result=cancelled by=\(by)")
            await say(tour.nextBoardAsked ?? Self.nextBoardLine(canContinue: canContinue(tour)),
                      key: "next_board", tour: tour)
            return
        }
        Trace.line("guide tour v2 next board folder chooser result=chosen by=\(by) name=\(url.lastPathComponent)")
        let folder = url.standardizedFileURL.path
        let harnesses = Set(tour.agents.map(\.id))
        let found = await OffPool.run { RecentAgentSessions.newestPerHarness(40, harnesses: harnesses) }
        let inFolder = RecentAgentSessions.newest(FirstBoardSessions.count, from: found.mapValues { sessions in
            sessions.filter { URL(fileURLWithPath: $0.cwd).standardizedFileURL.path == folder }
        })
        Trace.line("guide tour v2 folder chosen name=\(url.lastPathComponent) chats=\(inFolder.count)")
        tour.trace?.event("folder_chosen", ["chats": .int(inFolder.count)])
        guard tours[boardID] === tour else { return }
        guard !inFolder.isEmpty else {
            await openFolderBoard(url, boardID: boardID)
            return
        }
        tour.stop = .sessions
        tour.chosenFolder = folder
        tour.folderSessions = inFolder
        if let model = pickers[boardID] {
            model.picked = nil
            model.sessions.only = inFolder
            model.folder = url.lastPathComponent
        }
        mintCloseIsland(tour)
        save(tour)
        publish(tour)
        await say(Self.folderChatsLine(count: inFolder.count, folder: url.lastPathComponent),
                  key: "folder_chats", tour: tour)
    }

    static func choiceKind(_ choice: GuideTour.Choice) -> String {
        switch choice {
        case .newSession: "new_session"
        case .folder: "new_board"
        case .session: "session"
        }
    }

    /// Runs before telemetry's last flush. The checkpoint stays, so a resume continues the same trace.
    func appWillQuit() {
        for tour in tours.values {
            guard let trace = tour.trace else { continue }
            let last = trace.lastStop
            trace.end(outcome: "quit", attributes: [
                "guide_tour.quit_reason": .string("app_quit")])
            ProductAnalytics.shared.guideTourAbandoned(traceID: trace.traceID, lastStop: last, reason: "quit",
                                                       msSinceStart: trace.msSinceStart)
        }
    }

    private func finish(_ boardID: UUID) {
        if let tour = tours[boardID] {
            cancelChatPrep(tour, reason: "tour_end")
            if let id = tour.replayBoardID, !tour.replayRunning { ChatReplayBoards.shared.end(id) }
            if let id = tour.replayBoardID { ChatReplayBoards.shared.setQuiet(id, false) }
            releaseReplayBoard(tour)
        }
        callShownOn = nil
        replayCaption = nil
        tours[boardID]?.stop = .done
        tours[boardID] = nil
        prompts.set(boardID, nil)
        updatePatience(reason: "tour_end")
        highlightsNewBoard = false
        Self.deleteCheckpoint()
    }

    private static func continuityNote(_ tour: Tour) -> String? {
        guard tour.record != nil, let script = tour.script else { return nil }
        return [
            "Before this board, the person took Bicycle's tour.",
            "Bicycle replayed one of their past chats on a board: \"\(script.title)\".",
            "On this board, refer to that chat in one sentence and offer to start on it.",
        ].joined(separator: "\n")
    }

    // MARK: - Resume

    static var savedCheckpoint: Checkpoint? {
        guard let raw = try? AppSettings.shared.value(.app, checkpointKey), let data = raw.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(Checkpoint.self, from: data)
    }

    static func deleteCheckpoint() {
        try? AppSettings.shared.remove(.app, checkpointKey)
    }

    private func save(_ tour: Tour) {
        var checkpoint = Checkpoint(
            stop: tour.stop, boardID: tour.boardID,
            agents: tour.agents.map { .init(id: $0.id, name: $0.name, signedIn: $0.signedIn) },
            briefID: tour.briefID, briefText: tour.briefText, jobRunID: tour.jobRunID,
            jobFinished: tour.jobFinished, resultIslandID: tour.resultIslandID,
            replayWanted: tour.replayWanted, replayUnavailable: tour.replayUnavailable, picked: tour.picked,
            script: tour.script, replayBoardID: tour.replayBoardID, record: tour.replayDone ? tour.record : nil,
            sidebarShown: tour.sidebarShown ? true : nil,
            trace: tour.trace?.saved)
        checkpoint.segment = tour.segment
        checkpoint.segmentsDone = FeatureSegment.allCases.filter(tour.segmentsDone.contains)
        checkpoint.featuresDone = tour.featuresDone ? true : nil
        checkpoint.appsTask = tour.appsTask
        checkpoint.appsTaskRunID = tour.appsTaskRunID
        checkpoint.featuresQuiet = tour.featuresQuiet ? true : nil
        checkpoint.relaunchExpected = tour.relaunchExpected ?? Self.pendingRelaunch
        Self.write(checkpoint)
        tour.trace?.event("checkpoint_saved", ["stop": .string(tour.stop.traceName)])
    }

    private static func write(_ checkpoint: Checkpoint) {
        guard let data = try? JSONEncoder().encode(checkpoint), let raw = String(data: data, encoding: .utf8)
        else { return }
        try? AppSettings.shared.set(.app, checkpointKey, raw)
    }

    /// Ten minutes covers finding the switch in System Settings and reopening.
    static let relaunchResumeWindow: TimeInterval = 10 * 60

    /// Set by "Quit and reopen", so a save during the quit keeps the mark.
    private static var pendingRelaunch: Checkpoint.RelaunchMark?

    static func markRelaunchExpected(kind: String) {
        let mark = Checkpoint.RelaunchMark(kind: kind, at: Date())
        pendingRelaunch = mark
        guard var saved = savedCheckpoint else { return }
        saved.relaunchExpected = mark
        write(saved)
        Trace.line("guide tour v2 relaunch expected kind=\(kind) stop=\(saved.stop.rawValue)")
    }

    func resumeAtLaunch() {
        guard let app, var saved = Self.savedCheckpoint else { return }
        guard app.manager.boards.contains(where: { $0.id == saved.boardID }) else {
            Trace.line("guide tour v2 checkpoint dropped: its board is gone")
            if let trace = saved.trace {
                GuideTourTrace.dropped(trace, lastStop: saved.stop.traceName, reason: "board_gone")
            }
            Self.deleteCheckpoint()
            return
        }
        let agents = saved.agents.map { GuideTour.Agent(id: $0.id, name: $0.name, signedIn: $0.signedIn) }
        let mark = saved.relaunchExpected
        if mark != nil {
            saved.relaunchExpected = nil
            Self.write(saved)
        }
        if let mark {
            let age = Date().timeIntervalSince(mark.at)
            if age >= 0, age <= Self.relaunchResumeWindow {
                Trace.line("guide tour v2 auto-resumed stop=\(saved.stop.rawValue): relaunch for \(mark.kind)"
                           + " permission asked \(Int(age)) s ago")
                resume(saved, agents: agents)
                return
            }
            Trace.line("guide tour v2 relaunch mark too old kind=\(mark.kind) age_s=\(Int(age)): resume prompt")
        }
        let alert = NSAlert()
        alert.messageText = "Pick up the tour where you left off?"
        alert.informativeText = "You were partway through the Bicycle tour."
        alert.addButton(withTitle: "Resume")
        alert.addButton(withTitle: "Start over")
        alert.addButton(withTitle: "Skip")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Trace.line("guide tour v2 resume chosen stop=\(saved.stop.rawValue)")
            resume(saved, agents: agents)
        case .alertSecondButtonReturn:
            Trace.line("guide tour v2 start over chosen")
            if let trace = saved.trace {
                GuideTourTrace.dropped(trace, lastStop: saved.stop.traceName, reason: "start_over")
            }
            Self.deleteCheckpoint()
            start(agents: agents)
        default:
            Trace.line("guide tour v2 skipped at launch")
            if let trace = saved.trace {
                GuideTourTrace.dropped(trace, lastStop: saved.stop.traceName, reason: "skipped")
            }
            Self.deleteCheckpoint()
        }
    }

    private func resume(_ saved: Checkpoint, agents: [GuideTour.Agent]) {
        guard let app else { return }
        let tour = Tour(boardID: saved.boardID, agents: agents)
        tour.stop = saved.stop
        tour.briefID = saved.briefID
        tour.briefText = saved.briefText
        tour.jobRunID = saved.jobRunID
        tour.jobFinished = saved.jobFinished
        tour.resultIslandID = saved.resultIslandID
        tour.replayWanted = saved.replayWanted ?? false
        tour.replayUnavailable = saved.replayUnavailable ?? false
        tour.picked = saved.picked
        tour.script = saved.script
        tour.replayBoardID = saved.replayBoardID
        if let id = saved.replayBoardID { ChatReplayBoards.shared.setQuiet(id, true) }
        tour.record = saved.record
        tour.replayDone = saved.record != nil
        tour.sidebarShown = saved.sidebarShown ?? false
        tour.segment = saved.segment
        tour.segmentsDone = Set(saved.segmentsDone ?? [])
        tour.featuresDone = saved.featuresDone ?? false
        tour.appsTask = saved.appsTask
        tour.appsTaskRunID = saved.appsTaskRunID
        tour.featuresQuiet = saved.featuresQuiet ?? false
        if saved.appsTaskRunID != nil { tour.appsTaskState = "sent" }
        tour.trace = GuideTourTrace(continuing: saved.trace, boardID: saved.boardID, agents: agents,
                                    resumedFrom: saved.stop.traceName)
        app.manager.selectedSessionID = saved.boardID.uuidString
        begin(tour)
        tour.trace?.event("resumed", ["from_stop": .string(saved.stop.traceName),
                                      "job_sent": .bool(saved.jobRunID != nil),
                                      "job_finished": .bool(saved.jobFinished),
                                      "replay_ready": .bool(saved.record != nil)])
        Task { await self.resumeStop(tour, saved: saved) }
    }

    private func resumeStop(_ tour: Tour, saved: Checkpoint) async {
        if tour.stop == .optionKey {
            await optionKey(tour)
            return
        }
        await waitForBoard(tour)
        await say(Self.resumeLine, key: "resume", tour: tour)
        guard let app else { return }
        while tours[tour.boardID] === tour {
            if app.voice.conversation.status == .live, app.selectedBoard?.id == tour.boardID { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard tours[tour.boardID] === tour else { return }
        tour.trace?.event("call_live", ["after_resume": .bool(true)])
        // After the call is live: a voice call starting stops the text-only pipeline the replay's turns run on.
        resumeReplay(tour)
        let resumedAt = tour.stop.traceName
        if let line = await lineOnResume(tour), !line.isEmpty {
            await say(line, key: "resume_\(resumedAt)", tour: tour)
        }
    }

    /// Nil when the stop says its own line.
    private func lineOnResume(_ tour: Tour) async -> String? {
        switch tour.stop {
        case .optionKey, .done:
            return nil
        case .walk, .walkPaused:
            return afterWalk(tour)
        case .agentOffer:
            if let agent = tour.agent { return Self.offerLine(agent.name) }
            tour.stop = .features
            Task { await self.toFeatures(tour) }
            return nil
        case .brief, .features:
            Task { await self.resumeFeatures(tour) }
            return nil
        case .waiting, .walkthrough, .walkthroughPaused:
            Task { await self.toReplayOrNextBoard(tour) }
            return nil
        case .sessions:
            return toNextBoard(tour)
        }
    }

    /// A job sent whose script never came is given up, so stop 6 is skipped.
    private func resumeReplay(_ tour: Tour) {
        guard tour.replayWanted, !tour.replayUnavailable else { return }
        let boardExists = tour.replayBoardID.map { id in
            app?.manager.boards.contains(where: { $0.id == id }) ?? false
        } ?? false
        if tour.record != nil, boardExists { return }
        tour.record = nil
        if tour.script != nil, boardExists {
            Trace.line("guide tour v2 replay run again after a relaunch")
            tour.trace?.event("chat_replay_rerun")
            runReplay(tour)
        } else {
            giveUpReplay(tour, reason: "relaunch")
        }
    }

    // MARK: - Islands and speech

    /// `inView` puts the island in free space within the current view; centring covered the brief.
    enum PlaceReveal {
        case now
        case onLine(String)
        case none
    }

    private func place(_ id: String, title: String, text: String, size: BoardSize, boardID: UUID,
                       inView: Bool = false, reveal: PlaceReveal = .now) {
        guard let coordinator = app?.canvasRegistry.coordinator(for: boardID) else {
            Trace.line("guide tour v2 island not placed id=\(id): no canvas")
            return
        }
        let canvas = coordinator.canvas
        let view: BoardRect? = canvas.viewportSize.width > 0 && canvas.viewportSize.height > 0
            ? canvas.settledViewport.visibleRect(viewportSize: canvas.viewportSize) : nil
        if coordinator.document[id] != nil {
            _ = coordinator.updateDocument(islandID: id, journal: true, title: title) {
                $0.text = text
                $0.status = .complete
            }
        } else {
            let result = coordinator.mintIsland(
                id: id, type: "openui", title: title,
                document: IslandDocument(text: text, revision: 0, status: .complete,
                                         source: .authored(jobID: UUID(), model: "guide")),
                parentIslandID: nil, size: size, cause: "guide_tour")
            guard case .applied = result else {
                Trace.line("guide tour v2 island not placed id=\(id) result=\(result)")
                return
            }
        }
        if inView {
            if coordinator.document[id]?.island?.minimized == true {
                _ = coordinator.setMinimized(islandID: id, false)
            }
            if let view {
                let size = coordinator.document[id]?.frame.size ?? size
                let others = Self.occupiedFrames(coordinator.document.objects.values, except: id)
                let frame: BoardRect
                let how: String
                if let free = IslandPlacer.freeSpot(size: size, in: view, occupied: others) {
                    frame = free
                    how = "free_in_view"
                } else {
                    let centre = BoardPoint(x: view.midX, y: view.midY)
                    let nearest = others.min {
                        hypot($0.midX - centre.x, $0.midY - centre.y) < hypot($1.midX - centre.x, $1.midY - centre.y)
                    }
                    frame = IslandPlacer.place(size: size, parent: nearest, occupied: others)
                    how = nearest == nil ? "view_empty" : "beside_nearest"
                }
                let moved = coordinator.moveIsland(id, to: frame.origin, cause: "guide_tour_in_view")
                Trace.line("guide tour v2 island placed in view id=\(id) how=\(how) origin=\(frame.origin) "
                           + "moved=\(moved)")
            } else {
                Trace.line("guide tour v2 island not placed in view id=\(id): the view has no size")
            }
        }
        switch reveal {
        case .now:
            _ = coordinator.showRequested(Address(surface: id))
        case let .onLine(key):
            if let tour = tours[boardID] {
                tour.revealOnLine[key, default: []].append(id)
                Trace.line("guide tour v2 island placed, camera waits for line=\(key) id=\(id)")
            } else {
                _ = coordinator.showRequested(Address(surface: id))
            }
        case .none:
            break
        }
    }

    private func revealForLine(_ tour: Tour, key: String, reason: String = "started") {
        let keys = tour.revealOnLine.keys.filter { key == $0 || key.hasPrefix($0 + "_") }
        guard !keys.isEmpty, let coordinator = app?.canvasRegistry.coordinator(for: tour.boardID) else { return }
        for waiting in keys {
            for id in tour.revealOnLine.removeValue(forKey: waiting) ?? [] where coordinator.document[id] != nil {
                let shown = coordinator.showRequested(Address(surface: id))
                Trace.line("guide tour v2 camera follows line=\(key) id=\(id) shown=\(shown)"
                           + (reason == "started" ? "" : " reason=\(reason)"))
            }
        }
    }

    nonisolated static func occupiedFrames(_ objects: some Sequence<CanvasObject>, except id: String) -> [BoardRect] {
        objects.compactMap { object -> BoardRect? in
            guard object.id != id else { return nil }
            switch object.kind {
            case .island:
                guard object.island?.minimized == true else { return object.frame }
                return BoardRect(x: object.frame.minX, y: object.frame.minY, width: object.frame.width,
                              height: min(object.frame.height, 44))
            case .node, .note, .text: return object.frame
            default: return nil
            }
        }
    }

    /// Returns "complete", "cut", "not_played" (cut before any audio), or "no_speaker".
    @discardableResult
    private func say(_ line: String, key: String, tour: Tour, onStart: (@Sendable () -> Void)? = nil,
                     cues: LineCues? = nil, pane: LinePane? = nil) async -> String {
        await holdWhileStopped(tour, before: key)
        guard tours[tour.boardID] === tour else { return "not_played" }
        let result = await sayOnce(line, key: key, tour: tour, onStart: onStart, cues: cues, pane: pane)
        if result == "not_played" || result == "no_speaker" { revealForLine(tour, key: key, reason: result) }
        // A cut line is said again once the call is back; the stop's tap can land just after the cut.
        if result == "cut" || result == "not_played", !tour.heldByStop, !callIsUp {
            try? await Task.sleep(for: .milliseconds(400))
        }
        guard result != "complete", tour.heldByStop else { return result }
        await holdWhileStopped(tour, before: key + "_after_stop")
        guard tours[tour.boardID] === tour else { return result }
        return await sayOnce(line, key: key + "_after_stop", tour: tour, onStart: nil, cues: cues, pane: pane)
    }

    private func holdWhileStopped(_ tour: Tour, before key: String) async {
        guard tour.heldByStop, tours[tour.boardID] === tour else { return }
        Trace.line("guide tour v2 holds \(key) until the call is back")
        while tour.heldByStop, tours[tour.boardID] === tour {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    @discardableResult
    private func sayOnce(_ line: String, key: String, tour: Tour,
                         onStart: (@Sendable () -> Void)? = nil, cues lineCues: LineCues? = nil,
                         pane: LinePane? = nil) async -> String {
        // Spoken text never holds "|". Every line starts with a capital.
        var line = Self.capitalizedStart(line.replacingOccurrences(of: "|", with: ","))
        var pointerClock: CueClock?
        if line.contains("pt:") {
            let parsed = WalkPlayer.cues(in: line, surface: "")
            let pointers = parsed.cues.filter { ControlPointer.isPointer($0.address) }
            if lineCues == nil { line = parsed.text }
            if !pointers.isEmpty {
                let lineKey = key
                pointerClock = CueClock(cues: pointers, rate: BicycleCloudSpeechSession.fallbackCharactersPerSecond,
                                        fire: { address in
                                            Task { @MainActor in
                                                guard let control = ControlPointer.key(of: address) else { return }
                                                let shown = ControlPointer.point?(control) ?? false
                                                Trace.line("guide tour v2 pointer fired line=\(lineKey) "
                                                           + "control=\(control) shown=\(shown)"
                                                           + (shown ? "" : " retrying=1s"))
                                            }
                                        })
            }
        }
        var clock: CueClock?
        if let lineCues, let app {
            let parsed = WalkPlayer.cues(in: line, surface: lineCues.island)
            line = parsed.text
            var kept = parsed.cues.filter { $0.address.part.map(lineCues.keys.contains) ?? false }
            // Each pane target lights once per step, counted when its cue fires, so a line said again after a cut lights it then.
            var paneSeen = pane == nil ? tour.paneLit : []
            kept = kept.filter { cue in
                guard let part = cue.address.part, ReplayChatPane.Part(rawValue: part) != nil else { return true }
                return paneSeen.insert(part).inserted
            }
            app.canvasRegistry.coordinator(for: lineCues.boardID)?.resetCues(.replyOpened)
            if !kept.isEmpty {
                let registry = app.canvasRegistry
                let fire: @Sendable (Address) -> Void = { address in
                    Task { @MainActor in
                        _ = registry.coordinator(for: lineCues.boardID)?.showKeptCue(address)
                    }
                }
                let lineKey = key
                let boardID = lineCues.boardID
                let lit = LitBlocks()
                clock = CueClock(cues: kept, rate: BicycleCloudSpeechSession.fallbackCharactersPerSecond,
                                 fire: { [weak self] address in
                                     let pane = address.part.flatMap(ReplayChatPane.Part.init(rawValue:))
                                     Trace.line("guide tour v2 walkthrough cue fired line=\(lineKey) "
                                                + (pane != nil ? "pane=\(address.part ?? "-")"
                                                    : "island=\(address.surface) block=\(address.part ?? "-")"))
                                     Task { @MainActor in self?.lightPane(pane, boardID: boardID, at: "playback") }
                                     if pane == nil, let block = address.part {
                                         let off = lit.swap(block)
                                         Trace.line("walk highlight on=\(block) off=\(off ?? "-") line=\(lineKey)")
                                     }
                                     if pane == nil { fire(address) }
                                 })
            }
            Trace.line("guide tour v2 walkthrough line \(key) cues=\(kept.count) "
                       + "blocks=\(kept.compactMap(\.address.part).joined(separator: ","))")
        }
        let started = Date()
        guard let speaker = app?.voice.walkSpeaker else {
            revealForLine(tour, key: key, reason: "no_speaker")
            if let pane { showChatPane(tour, pane.step, boardID: pane.boardID) }
            onStart?()
            tour.trace?.child("line", start: started, attributes: ["line.key": .string(key),
                                                                   "line.result": .string("no_speaker")])
            return "no_speaker"
        }
        let parent = tour.trace?.stopSpanID
        let boardID = tour.boardID
        lineMeter.begin()
        // Sendable closures so the speaker's callback never captures `self` (Swift 6.1 region checks).
        let showPaneNow: @MainActor @Sendable () -> Void = { [weak self] in
            if let pane, let self, let current = self.tours[boardID] {
                self.showChatPane(current, pane.step, boardID: pane.boardID)
            }
        }
        let lineKey = key
        let revealNow: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, let current = self.tours[boardID] else { return }
            self.revealForLine(current, key: lineKey)
        }
        let hasPane = pane != nil
        let heard = await speaker.say(Utterance(line, owner: GuideTour.speechOwner), as: .announcement(.waitForPause),
                                      onPartStarted: { [clock, pointerClock] index in
                                          guard index == 0 else { return }
                                          if hasPane {
                                              Task { @MainActor in
                                                  showPaneNow()
                                                  clock?.start()
                                              }
                                          } else {
                                              clock?.start()
                                          }
                                          pointerClock?.start()
                                          onStart?()
                                          Task { @MainActor in revealNow() }
                                      }, proceed: nil)
        // Unheard or unreached cues are dropped, or a late cue reveals the previous step's island and moves the camera back.
        clock?.cancel()
        pointerClock?.cancel()
        if let lineCues { lightPane(nil, boardID: lineCues.boardID, at: "line_end") }
        let reading = lineMeter.finish()
        let complete = heard.chunks.filter { $0.playback == .complete }.count
        let nothingPlayed = heard.chunks.allSatisfy { $0.playback == .notPlayed } && reading.framesPlayed == 0
        let result = !heard.wasCut ? "complete" : nothingPlayed ? "not_played" : "cut"
        if result != "not_played", let app,
           let board = app.manager.boards.first(where: { $0.id == tour.boardID }) {
            let shown = result == "complete" ? CueMarkers.strip(line) : CueMarkers.strip(heard.text)
            await app.voice.recordSpokenLine(shown, scope: .board(id: board.id, sessionID: board.sessionID))
            Trace.line("guide tour v2 line in chat key=\(key) result=\(result) chars=\(shown.count)")
        }
        guard let trace = tour.trace else { return result }
        var attributes: [String: ProductEventValue] = [
            "line.key": .string(key), "line.result": .string(result),
            "line.parts_complete": .int(complete), "line.parts_total": .int(heard.chunks.count),
            "line.frames_played": .int(reading.framesPlayed), "line.frames_generated": .int(reading.framesGenerated),
            "line.reports": .int(reading.reports), "line.estimated": .bool(heard.isEstimate || reading.estimated),
            "guide_tour.stop": .string(tour.stop.traceName)]
        if let seconds = heard.playedSeconds { attributes["line.played_ms"] = .int(Int(seconds * 1000)) }
        if heard.wasCut {
            let reason = reading.callStopped ? "call_stopped"
                : reading.engineReplaced ? "engine_replaced"
                : tour.lastTurn >= started ? "turn"
                : nothingPlayed ? "dropped_before_audio"
                : "other"
            attributes["line.cut_reason"] = .string(reason)
        }
        if let first = reading.callbackFirst {
            for (name, value) in first { attributes["line.player_first.\(name)"] = value }
        }
        // Sent only as turn traces send text, with "Share prompts and replies" on.
        if TurnTracing.sharesText { attributes["line.text"] = .string(line) }
        trace.child("line", start: started, attributes: attributes, parent: parent)
        return result
    }

    // MARK: - The guide block

    /// The turn detector waits longer while a segment waits on an open answer; yes-or-no questions keep normal timing.
    private func updatePatience(reason: String) {
        let open = callIsUp && tours.values.contains { $0.stop == .features }
        TurnPatience.set(open, reason: reason)
    }

    private func publish(_ tour: Tour) {
        updatePatience(reason: "stop=\(tour.stop.traceName)")
        refreshReplayCTA(tour)
        var jobState: String?
        if tour.replayWanted {
            if tour.replayUnavailable {
                jobState = "it did not work out; the app skips the replay"
            } else if tour.record != nil {
                jobState = "done: the chat is replayed on its own board, and the app walks them through it"
            } else if tour.script != nil {
                jobState = "the agent picked the moments; the app is replaying the chat on a new board"
            } else if tour.stop == .brief {
                jobState = "the app is picking the chat and sending the agent"
            } else {
                jobState = "the agent is reading the chat and picking the moments that matter"
            }
        }
        prompts.set(tour.boardID, GuideTourV2Snapshot(
            stop: tour.stop, agentName: tour.agent?.name, jobState: jobState,
            replayTitle: tour.script?.title,
            replaySteps: tour.record?.steps.map(\.person) ?? [], walkthroughStep: tour.walkthroughIndex,
            canContinueChat: canContinue(tour), workingPlace: tour.workingPlace,
            nextBoardAsked: tour.nextBoardAsked,
            chosenFolder: tour.chosenFolder.map { URL(fileURLWithPath: $0).lastPathComponent },
            folderChats: tour.folderSessions.count, features: featureSnapshot(tour),
            appsTaskDone: tour.appsTaskState?.hasPrefix("done") == true ? tour.appsTask : nil))
    }

    nonisolated static func prompt(_ s: GuideTourV2Snapshot) -> String {
        let agent = s.agentName ?? "their coding agent"
        var lines: [String] = [
            "GUIDE BOARD: THE TOUR",
            "This board is Bicycle's guided tour for someone new. You are Ada, the voice of Bicycle. The app says the fixed parts "
                + "of the tour itself and moves it on; you speak in between, in one or two short sentences.",
            "",
            "Where the tour is: " + stopLine(s),
        ]
        if let state = s.jobState {
            lines.append("The replay of one of their recent chats with \(agent): \(state).")
        }
        // During the walkthrough the voice talks only about the replayed chat.
        if let task = s.appsTaskDone, ![.features, .walkthrough, .walkthroughPaused].contains(s.stop) {
            lines.append("Earlier they had \(agent) do a task with their apps (\(task)); its result is on the board. "
                         + "If they ask about it, say so in one sentence.")
        }
        let appsSegment = s.stop == .features && s.features?.segment == .apps
        lines += [
            "",
            "Rules:",
            appsSegment
                ? "- In this part the app sends one more job: the one task they agree to here, to \(agent), through a "
                    + "brief on the board. The app sends it, never you; never say any other work was sent."
                : "- The only job the tour sends is \(agent)'s pick of the key moments of one recent chat, through its "
                    + "brief. Never send other work to an agent, fetch from an app or start a task on this board; the "
                    + "app holds any such request. If they ask for real work, say in one or two sentences how Bicycle "
                    + "would do it on a real board (a brief to check first, then the result as an island), and offer it "
                    + "on their first board at the end of the tour.",
            "- The first time \"session\" comes up, explain it in plain words: \"a session is the work your "
                + "coding agent was already doing in a folder; you can continue it here.\"",
            "- One question at a time. Do not list features. Do not announce the next part or say goodbye; the app "
                + "does those.",
        ]
        return lines.joined(separator: "\n")
    }

    nonisolated static func stopLine(_ s: GuideTourV2Snapshot) -> String {
        let agent = s.agentName ?? "their coding agent"
        let chat = s.replayTitle.map { "\"\($0)\"" } ?? "one of their recent chats"
        switch s.stop {
        case .optionKey:
            return "the app asked them to press the Option key or the microphone button to start. If they ask "
                + "how, say: press the Option key once to talk, and again to stop; or click the microphone button "
                + "on the board, which starts and stops the call the same way."
        case .walk:
            return "the app is walking through how Bicycle works on the whiteboard: you sketch or say an idea and "
                + "Bicycle draws it back, and the three kinds of work it helps with (thinking a problem through, "
                + "quick rounds on work they know, learning something hard)."
        case .walkPaused:
            return "the app was walking through how Bicycle works on the whiteboard, and paused when they spoke. "
                + "Answer what they said in one or two sentences, then ask whether to carry on. Do not go through "
                + "the rest yourself; the app plays it on when they say yes."
        case .agentOffer:
            return "the app said: \"\(offerLine(agent))\" If they ask what that means, answer in one sentence: "
                + "Bicycle reads their recent chats with \(agent) on this Mac, picks one, and \(agent) picks its key "
                + "moments, so Bicycle can show that chat as it would have looked here; nothing is changed. If their "
                + "reply is not a clear yes or no, end by asking again whether to go ahead."
        case .brief:
            return "the app is picking one of their recent chats and sending \(agent) to pick its key moments; the "
                + "brief goes on the board as a record. What is true of briefs: " + briefFacts(agent).joined(separator: " ")
                + " " + personRule + " Answer in one sentence if they ask about it. Do not say that it was sent; the app says so."
        case .features:
            return featureLine(s)
        case .waiting:
            return "the app is waiting for the replay of \(chat) to be ready, and said: \""
                + waitingLine(agent, scripted: false, place: s.workingPlace) + "\" On screen is \(agent)'s "
                + "working window \(s.workingPlace ?? "on the board"): it shows the agent's progress, step by step, "
                + "as it reads their chat and picks the moments to replay. "
                + "If they ask what to watch or what is happening, explain that window in one or two sentences. "
                + "Do not ask questions and do not announce the next part; the app moves on by itself when the replay is ready."
        case .walkthrough:
            return "the app is walking them through \(chat), replayed on its own board as Bicycle would have shown "
                + "it. Their messages in that chat, step by step: "
                + stepsLine(s) + ". Stay quiet unless they speak."
        case .walkthroughPaused:
            return "the app was walking them through \(chat), replayed on its own board, and paused at step "
                + "\(s.walkthroughStep + 1) when they spoke. Their messages in that chat, step by step: "
                + stepsLine(s) + ". Answer what they said in one or two sentences, then ask whether to carry on. "
                + "Do not go through the rest yourself; the app plays it on when they say yes."
        case .sessions:
            if let folder = s.chosenFolder {
                return "they chose the folder \"\(folder)\" for their board. The app said: \""
                    + folderChatsLine(count: s.folderChats, folder: folder) + "\" The list on the board shows those "
                    + "chats. Carrying on with one makes a board that continues that chat; starting fresh makes a "
                    + "blank board in that folder. Why the folder matters: " + folderFacts.joined(separator: " ")
                    + " If they ask, explain in one or two sentences; if their reply names no choice, ask again which "
                    + "one they want. Do not start anything yourself."
            }
            return "the app said: \"\(s.nextBoardAsked ?? nextBoardLine(canContinue: s.canContinueChat))\" "
                + (s.canContinueChat
                    ? "Carrying on with that chat opens its replay board, which continues the same \(agent) "
                        + "session. " : "")
                + "Picking another chat shows the chats they worked on lately; a blank board asks for a folder. Why "
                + "the folder matters: " + folderFacts.joined(separator: " ") + " If they ask, explain the choices "
                + "in one or two sentences; if their reply names no choice, ask again which one they want. Do not "
                + "start anything yourself. Everything here can be answered by voice: \"start a new board\" or "
                + "\"a new session\" (the same thing), \"a new board in\" a folder, \"open\" one of their boards by "
                + "name, or \"go back to the replay\". When they ask for one of these, the app does it; never "
                + "explain what the words mean instead."
        case .done:
            return "over; a board is opening."
        }
    }

    nonisolated static func stepsLine(_ s: GuideTourV2Snapshot) -> String {
        s.replaySteps.enumerated().map { "\($0.offset + 1). \"\($0.element)\"" }.joined(separator: " ")
    }
}

/// Lock-guarded: the cue clock fires off the main actor.
final class LitBlocks: @unchecked Sendable {
    private let lock = NSLock()
    private var current: String?

    func swap(_ block: String) -> String? {
        lock.withLock {
            let previous = current
            current = block
            return previous
        }
    }
}
