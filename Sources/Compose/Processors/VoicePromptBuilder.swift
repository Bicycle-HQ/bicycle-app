import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

// The voice prompt: the instruction block a voice reply is sent with.

extension ReplyProcessor {
    /// With no action this turn, one rule for every action, searching and checking included.
    static let noActionLine = "- Bicycle takes no action this turn. Do not say you are doing, about to do, or have "
        + "done anything: no searching, checking, looking up, showing, drawing, sending or changing."
    /// The reply may say the work is starting, and claims no other action.
    static func startingLine(_ work: [String]) -> String {
        "- Starting this turn: " + work.joined(separator: "; ") + ". You may say it is starting. Do not say it is "
            + "done, and do not say you showed, moved, drew or sent anything else, or that you changed, updated or "
            + "added to a document or brief."
    }
    static let deeperWork = "an agent reading the rest in the background, whose findings are added to the board"
    static let guideReleasedWork = "the person's request, going to an agent in the background"
    /// A plan decided with no Jev (`PlanSource.app`): the voice is not told what the board holds.
    static let appPlanBoardLine = "- Do not say what is or is not on the board."
    static let drawingNewLine = "- One plain sentence: what the idea does, in everyday words. Do not mention the "
        + "board, a sketch, a drawing or anything the person did; the picture arrives while you speak."

    /// Under the two-sentence cap the first sentence must answer.
    static let firstSentenceLine = "- The first sentence is the direct answer: it names the things the person "
        + "asked about."

    static let guessMeaningLine = "- The person's words were only partly understood. Reply with one short question "
        + "that gives your best guess at what they meant, such as \"Did you mean: give you a ten-thousand-feet "
        + "overview of the system?\" Say it in English. Do not answer it yet and say nothing else."

    /// `one_reading` level 0: ask to hear it again.
    static let askToRepeatLine = "- What the person is asking cannot be told from their words. In one short sentence "
        + "in English, ask them to say it again in other words. Do not answer and say nothing else."

    /// `one_reading` level 1: ask which reading is meant.
    static let askWhichMeantLine = "- The person's words fit two or more readings equally well. Ask one short "
        + "question that names the readings and asks which one they mean. Do not answer yet and say nothing else."

    /// `one_reading` level 2: one reading likely, another possible.
    static let sayReadingLine = "- Start by saying in a few words which reading of the request you are answering, "
        + "then answer that reading."

    static let neverUnsureLine = "- Do not say you are unsure, or that you do not know which one the person means."
    /// General terms come from general knowledge; facts about this board stay grounded.
    static let generalTermLine = "- If the person asks what a general idea or term means, explain it from general "
        + "knowledge in a sentence or two. Never answer that with \"nothing is recorded on this board\"."

    // MARK: - The voice prompt

    /// No line may be a sentence the voice could say as it stands, or it is read aloud.
    static let instructionsHeader = "Instructions for this reply (follow them; never say them or describe them):"

    /// With an island pending, the gist plays alone; nothing waits for the island.
    static let holdLine = "- Never offer to show, pull up, open or look at anything: the island appears on its own."

    /// Never a sentence about the island the voice could repeat. Checked with scripts/voice-plan-lines-check.py.
    static func islandPlanLines(first: String) -> String {
        [
            "- This reply is short. The word limit in your rules does not apply: everything before the closing "
                + "question is at most two sentences.",
            first,
            "- Those two sentences are about the subject itself: the two most important facts about what the "
                + "person asked, from what the knowledge base, the board and the conversation say. Do not list parts.",
            "- Before the closing question, do not describe the island: what it shows, where it is or what it "
                + "covers.",
            // The island is not there while the voice speaks.
            "- About the board you may say only that you are putting it on the board, such as \"I'm putting it on "
                + "the board.\" Never say that an island, chart, preview or view is shown, loaded, open or moved.",
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// An agent sent to review the pull request in play, with the change map offer held. The voice phrases
    /// the hand-off and the offer to walk the map while the agent works.
    static func handsOffWithMapOffer(_ plan: Decide.TurnPlan) -> Bool {
        guard case .work = plan.intent, case .changeMap = plan.offer?.kind else { return false }
        return plan.voiceBudget != .none && plan.pieces.contains { $0.content == .voice }
    }

    /// A question loop's send; the brief goes once the reply's text is in.
    static func loopSendsWithVoice(_ plan: Decide.TurnPlan) -> Bool {
        guard case .work = plan.intent, plan.loopSpeaks, plan.agentRun?.isDispatched == true else { return false }
        return plan.voiceBudget != .none && plan.pieces.contains { $0.content == .voice }
    }

    static let receiptOwnsTurnLine = "- This turn passes the person's words to the background agent that is"
        + " working. The task below says what to say. Say nothing else."

    /// A refine of the running task whose receipt the voice says; the refine goes once the reply's text is in.
    static func sendsReceiptWithVoice(_ plan: Decide.TurnPlan) -> Bool {
        guard case .work = plan.intent else { return false }
        let sends = plan.actions.contains { if case let .send(ref) = $0 { ref.voiceSaysReceipt } else { false } }
        return sends && plan.voiceBudget != .none && plan.pieces.contains { $0.content == .voice }
    }

    static func handsOffWithVoice(_ plan: Decide.TurnPlan) -> Bool {
        handsOffWithMapOffer(plan) || loopSendsWithVoice(plan) || sendsReceiptWithVoice(plan)
    }

    static let handOffMapOfferLine = "- An agent was sent to look deeper into the pull request, and it works in the "
        + "background. Nothing said it yet this turn, so say it once, in one short hand-off line. Then offer, in your own words, to walk the person through the "
        + "map of the changes while the agent works. The offer is a question, and it ends the reply."

    /// The voice reply is only the short setup; it must not teach the mechanism a second time.
    static func preparesTeachingWalk(_ plan: Decide.TurnPlan) -> Bool {
        guard let id = plan.authorSkill, let pack = PresentationSkillRegistry.shared.skill(id)?.presentation,
              pack.whiteboardMayOwnPicture else { return false }
        // A whiteboard-first pack's island walk is its teaching walk too; any
        // other pack's island walk stays an island Loop (`walksIslandLoop`).
        return (pack.whiteboardFirst && plan.skillSection?.walksLoop == true)
            || (plan.packWalk != nil && plan.pieces.contains {
                if case .whiteboard = $0.content { return true }
                return false
            })
    }

    /// Held to one sentence by the reply guard (`Decide.walkGetsOneLine`).
    static func walksIslandLoop(_ plan: Decide.TurnPlan) -> Bool {
        plan.skillSection?.walksLoop == true && !preparesTeachingWalk(plan)
    }

    static func recordOwnsTeachingOpening(_ plan: Decide.TurnPlan) -> Bool {
        ExampleFormMode.current == .primitives && plan.intent == .answer
            && plan.voiceBudget == .gistAndNudge && preparesTeachingWalk(plan)
            && plan.packWalk != nil && plan.packWalk?.record == nil
            && plan.skillSection == nil && plan.sourceAnswer == nil
            && plan.explanation?.supports.contains(.code) != true && !sendsWork(plan)
    }

    /// On a teaching opening whose pack has an opening prompt, the voice speaks the scene itself.
    static func voiceSpeaksScene(_ plan: Decide.TurnPlan) -> Bool {
        plan.voiceBudget == .gistAndNudge && preparesTeachingWalk(plan)
            && plan.packWalk != nil && plan.packWalk?.record == nil
            && skillPrompt(plan, "voice_opening") != nil
    }

    static let teachingSetupLine = "- Say exactly one setup sentence, at most twelve words, in everyday language."
        + " Name the idea's purpose only. Its example and mechanism are narrated by the walk immediately afterward."
        + " Ask no question, give no mechanism or values, and add no second sentence."

    static func walksAfterReply(_ plan: Decide.TurnPlan) -> Bool {
        plan.skillSection?.walksLoop == true && plan.voiceBudget != .oneAcknowledgingLine
    }

    /// A plan that lands later still feeds the island; the voice says only what the title and description state.
    static let gistWaitSeconds: TimeInterval = 2

    /// Records that the subject's opening was given; set when the gist is said.
    static func noteOpening(board: Decide.BoardState, trace: (String) -> Void, operationID: String) {
        guard let subject = board.openingSubject else { return }
        PresentationSkillRegistry.shared.noteOpeningGiven(subject: subject, revision: board.openingRevision,
                                                          diff: board.openingDiff)
        trace("voice opening said subject=\(subject) op=\(operationID)")
    }

    static func opensSkillIsland(_ plan: Decide.TurnPlan) -> Bool {
        plan.authorSkill != nil && plan.voiceBudget == .gistAndNudge
            && plan.actions.contains(where: { if case .openIsland = $0 { true } else { false } })
            && plan.pieces.contains(where: { if case .island = $0.content { true } else { false } })
    }

    /// Falls back to the board's skill island when the plan writes with no skill.
    static func skillPrompt(_ plan: Decide.TurnPlan, _ role: String, board: Decide.BoardState? = nil,
                            filling values: [String: String] = [:]) -> String? {
        (plan.authorSkill ?? board?.skillIsland?.skill).flatMap { PresentationSkillRegistry.shared.skill($0) }?
            .presentation.prompt(role, filling: values)
    }

    static func sceneMaterial(_ scene: String?) -> String {
        (scene ?? "").split(whereSeparator: \.isNewline).map { "  " + $0 }.joined(separator: "\n")
    }

    /// The pack's `voice_nudge`, unless its contract keeps the generic endings.
    static func packNudge(_ plan: Decide.TurnPlan) -> String? {
        guard let skill = plan.authorSkill.flatMap({ PresentationSkillRegistry.shared.skill($0) }),
              !skill.isGeneral, !skill.presentation.keepsGenericEndings else { return nil }
        return skill.presentation.prompt("voice_nudge")
    }

    static func speaksForSkill(_ plan: Decide.TurnPlan) -> Bool {
        skillPrompt(plan, "voice_island_gist") != nil
    }

    static func spokenGistToSay(_ plan: Decide.TurnPlan, board: Decide.BoardState,
                                waited: String? = nil) -> String? {
        guard plan.authorSkill != nil else { return nil }
        let opens = opensSkillIsland(plan)
        // A bare walk request (one acknowledging line) does not speak the gist.
        let continuesAndWalks = walksAfterReply(plan)
        guard opens || continuesAndWalks else { return nil }
        // The gist is spoken once per subject; the plan stays in the voice's context for later turns.
        guard plan.skillSection?.opening == true else { return nil }
        // Read live: the plan can land after the turn was decided.
        let live = plan.skillSection.flatMap { PresentationSkillRegistry.shared.spokenGist(island: $0.island) }
        guard let gist = (live ?? board.spokenGist ?? waited)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !gist.isEmpty else { return nil }
        return gist
    }

    /// Waits at most `gistWaitSeconds` so the voice never makes up what the change does.
    static func waitForOpeningGist(_ plan: Decide.TurnPlan, board: Decide.BoardState,
                                   trace: (String) -> Void) async -> String? {
        guard opensSkillIsland(plan), plan.skillSection?.opening == true, board.spokenGist == nil,
              let pr = board.pullRequest, pr.source == .paste else { return nil }
        let started = Date()
        let gist = await PullRequestMaterialStore.shared.waitForPlan(pr: pr.ref, atMost: gistWaitSeconds)?.spokenGist
        trace("voice gist waited ms=\(Int(Date().timeIntervalSince(started) * 1000)) got=\(gist != nil)"
              + " pr=\(pr.ref.shortName)")
        return gist
    }

    static func gistFrameLines(_ text: String) -> [String] {
        CueMarkers.strip(text).split(whereSeparator: \.isNewline).map { raw -> String in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let colon = line.firstIndex(of: ":"), line[..<colon].lowercased().hasPrefix("line") {
                line = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
            while let first = line.first, first.isNumber || first == "." || first == "-" || first == ")" {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            return OnlyWordsFilter.strip(line).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    static func echoesGist(_ line: String, gist: String) -> Bool {
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 3 })
        }
        let own = words(line)
        guard own.count >= 4 else { return false }
        return Double(own.intersection(words(gist)).count) / Double(own.count) > 0.6
    }

    /// A lead-in is a few words; a longer first line is not said before the gist.
    static func isShortLeadIn(_ line: String) -> Bool {
        line.split(whereSeparator: \.isWhitespace).count <= 6
    }

    static func isSpokenGistTurn(_ plan: Decide.TurnPlan, board: Decide.BoardState) -> Bool {
        guard skillPrompt(plan, "voice_spoken_gist") != nil, board.hasSpokenGist, plan.voiceBudget == .gistAndNudge
        else { return false }
        return plan.pieces.contains { if case .island = $0.content { true } else { false } }
    }

    /// A `deeper: always` pack sends its deep run on the turn that writes its island.
    static func sendsPackDeepRun(_ plan: Decide.TurnPlan) -> Bool {
        guard let id = plan.authorSkill, let skill = PresentationSkillRegistry.shared.skill(id),
              !skill.isGeneral, skill.deeper == "always" else { return false }
        return plan.actions.contains { if case let .dispatch(ref) = $0 { ref.task == nil } else { false } }
    }

    static func startsDeeperCheck(_ plan: Decide.TurnPlan) -> Bool {
        skillPrompt(plan, "voice_deeper_check") != nil
            && plan.actions.contains { if case let .dispatch(ref) = $0 { ref.task == nil } else { false } }
    }

    /// A list answer on an island names the items.
    static let listIslandPlanLine = "- This reply is short. The word limit in your rules does not apply.\n"
        + "- The answer is a list. Name its items in one sentence, at most five, by name only, with no detail "
        + "about any of them.\n"
        + "- When there are more than five items, then say in a few words that the rest are on the island.\n"
        + "- Before the closing question, do not describe the island in any other way.\n"
        + "- About the board you may say only that you are putting it on the board, such as \"I'm putting it on "
        + "the board.\" Never say that an island, chart, preview or view is shown, loaded, open or moved."

    /// The whiteboard walk explains the parts, so the voice says one line.
    static let processPlanLine = "- Say one short line only, such as \"Let me walk you through it on the "
        + "whiteboard.\" Do not explain the parts and do not ask a question: the walk on the whiteboard explains "
        + "them one step at a time."

    static let redrawPlanLine = "- The person already saw this example walked on its island. The same example is "
        + "now drawn and walked on the whiteboard. Do not retell or sum up that walk, do not say the drawing "
        + "changed, and do not compare the two pictures: only say, in your own words, that you will walk it on "
        + "the whiteboard."

    /// The voice model is not called, so no place is named.
    static let processHoldingLine = "Let me walk you through it."

    /// Said when the reply claimed an agent was sent on a turn whose plan sent none.
    static let noAgentSentLine = "I haven't sent an agent. What should the agent do?"

    /// The explain facts may still put the walk on an island, so no place is named.
    static let processPlanLinePlaceOpen = "- Say one short line only, such as \"Let me walk you through it.\" "
        + "Do not say where it goes. Do not explain the parts and do not ask a question: the walk explains "
        + "them one step at a time."

    /// With no URL, or one that is not an address, nothing opens and Bicycle asks which page.
    static let openBrowserLine = "- Call open_browser_tab with url set to the full address of the page that does "
        + "what the person asked: the link they gave, the site's address, or that site's own search page for "
        + "their words, such as https://example.org/search?q=their+words. Leave url out only when you cannot "
        + "tell which page."

    static let browserPageLineCap = 80

    static func browserPageBlock(_ snapshot: String) -> (text: String, lines: Int) {
        let all = snapshot.split(separator: "\n", omittingEmptySubsequences: false)
        var kept = all.prefix(browserPageLineCap).joined(separator: "\n")
        if all.count > browserPageLineCap { kept += "\n(more of the page is not listed)" }
        let text = "The island in view is a browser tab. Its page, one element per line with a ref:\n" + kept
            + "\n- To click, scroll, go back or forward, or load an address the person named, call the matching "
            + "browser_ tool with a ref from this list. One step only; for anything that needs more than one "
            + "step, do not use the browser_ tools."
        return (text, min(all.count, browserPageLineCap))
    }

    /// Said when the voice took a page step and said nothing, so the turn is not asked again.
    static let browserStepLine = "Okay."

    /// An action turn, so it gets no grounding lines.
    static func opensBrowserTab(_ plan: Decide.TurnPlan) -> Bool {
        plan.intent == .openBrowser || plan.actions.contains {
            if case .openBrowserTab = $0 { return true }
            return false
        }
    }

    static func browserTabsBlock(_ tabs: [BrowserTabSummary]) -> String? {
        guard !tabs.isEmpty else { return nil }
        var lines = ["Browser tabs on the board:"]
        for tab in tabs {
            let title = tab.trimmedTitle
            lines.append("- tab \(tab.id): " + (title.isEmpty ? tab.untitledName : String(title.prefix(80)))
                         + (tab.url.isEmpty ? "" : " (" + String(tab.url.prefix(160)) + ")"))
        }
        lines.append("- If one of these tabs is the site the person means, pass its id as tab in open_browser_tab, "
                     + "so the page loads there instead of in a new tab.")
        return lines.joined(separator: "\n")
    }

    /// Only then may the reply say work was sent.
    static func sendsWork(_ plan: Decide.TurnPlan) -> Bool {
        if case .work = plan.intent { return true }
        if case .sendAgent = plan.offer?.kind { return true }
        return plan.actions.contains {
            switch $0 {
            case .dispatch, .send, .reroute: true
            default: false
            }
        }
    }

    /// The history keeps the question as said; only this line marks it unanswered.
    static let droppedQuestionLine = "- Your earlier question is still open on screen; the person asked something new. "
        + "Do not answer your earlier question yourself; answer only the new request."

    /// Only the plan target's cue rows, so a cue never moves the camera back to another island. A new island gets no table.
    static func targetedCueTable(plan: Decide.TurnPlan, whiteboardTurn: Bool, anchor: TurnAnchor?,
                                 read: (TurnAnchor?, Bool) -> CueTable?) -> CueTable? {
        if plan.report != nil { return reportCueTable(plan) }
        if whiteboardTurn { return read(anchor, true) }
        let opens = plan.actions.contains { if case .openIsland = $0 { true } else { false } }
        if plan.placement == .newIsland || opens { return nil }
        var target: Address?
        if case let .amend(address) = plan.placement { target = address }
        if target == nil {
            target = plan.actions.lazy.compactMap { action -> Address? in
                switch action {
                case let .amend(address), let .show(address): address
                default: nil
                }
            }.first
        }
        guard let target else { return read(anchor, false) }
        let block = anchor?.islandID == target.surface ? anchor?.blockID : target.part
        guard let table = read(TurnAnchor(islandID: target.surface, blockID: block ?? "root"), false),
              !table.isEmpty, table.rows.allSatisfy({ $0.address.surface == target.surface }) else { return nil }
        return table
    }

    static func sketchPlanLines(first: String) -> String {
        [
            "- This reply is short: everything before the closing question is at most two sentences, because the "
                + "sketch carries the rest.",
            first,
            "- In those two sentences, explain the idea itself, from what the knowledge base, the board and the "
                + "conversation say.",
            "- Bicycle is drawing a sketch of it on the whiteboard.",
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Before a picture: plain words, and no term the picture has not shown yet.
    static let plainWordsBeforePictureLine = "- Plain words only: one or two short sentences about the idea. The "
        + "picture is not on the board yet: never describe it or say what is on the whiteboard. Use no term the "
        + "picture has not shown yet (no name of a family of methods, no helper step); the example comes first and "
        + "the terms after it."

    /// The voice reads the named source first or says it does not have it; never answers from notes about something else.
    static func specificUncoveredLines(canRecall: Bool, ways: [String], agentSent: Bool = false,
                                       offerEnds: Bool = true) -> String {
        var lines = [
            "- The person asks about something specific (something on the board, something they pasted, this "
                + "project, or a named file, page or pull request), and your context does not hold the answer. "
                + "This comes before every line above: do not answer from notes, passages or memory about anything "
                + "else, however close they look, and do not give a gist.",
        ]
        if canRecall {
            lines.append("- If no source about that exact thing is in your context, call recall once with its exact "
                         + "name, number or path before you answer. Use a passage only if it is about that exact "
                         + "thing (the same name, number or path); a passage about a different one does not count.")
        }
        lines.append("- If a pasted item's content says it could not be read or is still being read, say so in a few "
                     + "words.")
        let others = ways.isEmpty ? "" : " You may also " + ways.joined(separator: ", or ") + "."
        if agentSent {
            lines.append("- When you still do not have it, say plainly that you do not have that information yet, "
                         + "and that an agent is finding it now. Do not offer to look it up: it is already being "
                         + "looked up." + others)
        } else {
            lines.append("- When you still do not have it, say plainly that you do not have that information, and "
                         + "offer to look it up." + others + (offerEnds ? " The offer ends the reply." : ""))
        }
        return lines.joined(separator: "\n")
    }

    /// The context does not hold the answer itself, and a lookup agent was sent.
    static let answerAndCheckLine = "- Your context does not hold the answer to this question itself. In one or two "
        + "sentences, say only what your context states about it. Do not state any fact, name, path, number or rule "
        + "your context does not hold, and do not guess the rest.\n"
        + "- Then, only when the BACKGROUND WORK block says a background check started, say in a few words that you "
        + "are checking the rest and that the answer will appear on an island. Do not ask a question."

    static let guideSpeaksLine = "- Say what the guide board block asks for at this point of the tour. It sets "
        + "the length, and whether to end on a question."
    static let guideReleasedWorkLine = "- Their request went to an agent in the background; its result shows on "
        + "the board when this part of the tour ends. Say so in one short sentence, then ask this part's question "
        + "again, as the guide block says. End with that question."
    static let guideHeldWorkLine = "- No agent was sent this turn and nothing was started. Do not say that an agent "
        + "started, is working, or will report back."

    static let guideFeaturesShortLine = "- Keep this reply short: one or two short sentences, whatever was asked. "
        + "The guide board block decides whether it ends on a question, and on which one."

    /// A plan the app decided counts: its words may say "draw" without asking for a picture.
    static func makesPicture(_ plan: Decide.TurnPlan, ran: [Decide.Action], board: Decide.BoardState) -> Bool {
        if plan.source == .app { return true }
        // A mockup is drawn off the plan, so the plan has no picture piece.
        if plan.mockupRender != nil { return true }
        let visualPiece = plan.pieces.contains { piece in
            switch piece.content {
            case .voice, .line: return false
            case .island, .whiteboard, .steps, .decision: return true
            }
        }
        if visualPiece || plan.walk != nil || plan.skillSection != nil || plan.answersOnFrame != nil { return true }
        if let answer = plan.sourceAnswer, answer.island != nil, answer.section != nil { return true }
        return ran.contains { describe($0, board: board) != nil }
    }

    static func asksForPicture(_ plan: Decide.TurnPlan, text: String) -> Bool {
        if let format = plan.presentation?.namedFormat, format.confidence >= 0.5,
           format.value == .diagram || format.value == .chart { return true }
        return text.range(of: #"(?i)\b(?:draw|drawing|sketch|picture|diagram|illustrate|visuali[sz]e)\b"#,
                          options: .regularExpression) != nil
    }

    /// Its voice task is the whole instruction: no no-picture line, no length line, no closing.
    static func asksBeforePicture(_ plan: Decide.TurnPlan) -> Bool {
        switch plan.offer?.kind {
        case .chooseAction?, .chooseIsland?, .walkOrFresh?: true
        default: false
        }
    }

    static func noPictureLine(asked: Bool) -> String {
        asked
            ? "- No picture, drawing or island section could be made this turn. Say in one short sentence that you "
                + "couldn't draw it this time, then give the answer in words. Do not say a picture, drawing or "
                + "island section is coming or going up."
            : "- Nothing new is drawn or added to an island or the whiteboard this turn. Do not say a picture, "
                + "drawing or island section is coming or going up."
    }

    /// Said after the holding line.
    static let afterHoldingLine = "- You already said \"" + Decide.Line.lookingAtIt + "\" this turn. "
        + "Do not say that you are looking at it again."

    static func voicePrompt(_ plan: Decide.TurnPlan, ran: [Decide.Action], board: Decide.BoardState,
                            canRecall: Bool, questionDropped: Bool = false, placeOpen: Bool = false,
                            voiceOwnsHandOff: Bool = false, dispatchHeld: Bool = false,
                            noPictureAsked: Bool = false, gistFrame: String? = nil) -> String {
        replyBrief(plan, ran: ran, board: board, canRecall: canRecall, questionDropped: questionDropped,
                   placeOpen: placeOpen, voiceOwnsHandOff: voiceOwnsHandOff, dispatchHeld: dispatchHeld,
                   noPictureAsked: noPictureAsked, gistFrame: gistFrame).rendered
    }

    /// Replaces `firstSentenceLine` when the context does not hold the answer.
    static let uncoveredFirstSentenceLine = "- The first sentence says what your context really holds about the "
        + "question. When it does not hold the answer, say that plainly. Never state a guess as the answer."

    /// The reply is the walk: each block opens with its cue marker, so the view moves as its sentences play.
    static func walkPlanLines(_ plan: Decide.TurnPlan, board: Decide.BoardState) -> String {
        guard let walk = plan.walk, let first = walkStart(plan),
              let start = walk.steps.firstIndex(of: first) else {
            return "- The person has already heard every part of this island. Say so in one sentence, and ask "
                + "whether to start again from the top."
        }
        if let lines = flowWalkLines(walk, from: start, board: board) { return lines }
        let blocks = walk.steps[start...].compactMap { step -> String? in
            guard let key = step.part, CueTable.isOfferableKey(key) else { return nil }
            let name = blockName(step, board: board)
            return "⟨hl:\(key)⟩" + (name.map { " (\($0))" } ?? "")
        }
        // One array, not a chain of `+`, which is slow to type-check.
        let lines: [String] = [
            "- This reply walks the person through the island one block at a time, in this order: ",
            blocks.joined(separator: ", "), ". The word limit in your rules does not apply to this reply.\n",
            "- For each block, write its marker first, then one or two sentences on what that block says. Keep ",
            "this order and skip no block.\n",
            "- Start with the first block's marker, with nothing before it. End after the last block, without a ",
            "question.",
        ]
        return lines.joined()
    }

    /// The groups of a flowchart walk on its island; `nil` for any other walk.
    static func flowGroups(_ walk: Walk, board: Decide.BoardState) -> [[Address]]? {
        let groups = board.flowWalkGroups(walk.root.surface)
        guard !groups.isEmpty, walk.steps == groups.compactMap(\.first) else { return nil }
        return groups
    }

    /// What a person calls a flowchart box: its node title from the part's
    /// label ("the Mic node, in the flow diagram …" gives "Mic").
    static func flowBoxName(_ address: Address, board: Decide.BoardState) -> String? {
        guard var label = board.place(at: address)?.label else { return nil }
        if let comma = label.range(of: ", in ") { label = String(label[..<comma.lowerBound]) }
        if label.hasPrefix("the ") { label = String(label.dropFirst(4)) }
        if label.hasSuffix(" node") { label = String(label.dropLast(5)) }
        return label.isEmpty ? nil : label
    }

    /// Each step is one box, or consecutive boxes when the flowchart has more boxes than steps.
    static func flowWalkLines(_ walk: Walk, from start: Int, board: Decide.BoardState) -> String? {
        guard let groups = flowGroups(walk, board: board) else { return nil }
        let steps = groups[start...].enumerated().map { index, group -> String in
            let boxes = group.compactMap { box -> String? in
                guard let key = box.part, CueTable.isOfferableKey(key) else { return nil }
                return "⟨hl:\(key)⟩" + (flowBoxName(box, board: board).map { " (\($0))" } ?? "")
            }
            return "step \(index + 1): " + boxes.joined(separator: " ")
        }
        let lines: [String] = [
            "- This reply walks the person through the flowchart on the island, following its arrows, in these ",
            "steps: ", steps.joined(separator: "; "), ". The word limit in your rules does not apply to this ",
            "reply.\n",
            "- For each step, write the markers of its boxes first, together, then one or two sentences on what ",
            "those boxes do and what passes along the arrow to the next step. Keep this order and skip no box.\n",
            "- Start with the first step's markers, with nothing before them. End after the last step, without a ",
            "question.",
        ]
        return lines.joined()
    }

    static func walkStart(_ plan: Decide.TurnPlan) -> Address? {
        plan.actions.lazy.compactMap { action -> Address? in
            if case let .show(address) = action { address } else { nil }
        }.first
    }

    /// Never an id, a code name or an underscore, which the voice would write back as a tool call.
    static func spokenName(_ address: Address, board: Decide.BoardState) -> String {
        if let name = blockName(address, board: board) { return name }
        switch board.place(at: address)?.kind {
        case .whiteboardElement: return "that part of the whiteboard"
        case .control: return "that control"
        case .island: return "the island"
        case .block, nil: return address.part == nil ? "the island" : "that part of the island"
        }
    }

    /// The place's label as plain words: the title it quotes (`Callout "The title"` gives “The title”),
    /// or the whole label when it is plain words. `nil` for a label that reads as an id.
    static func blockName(_ address: Address, board: Decide.BoardState) -> String? {
        guard let label = board.place(at: address)?.label else { return nil }
        if let quoted = CueTable.quotedText(of: label), isPlainWords(quoted) { return "“\(quoted)”" }
        return isPlainWords(label) ? label : nil
    }

    /// Text a person would say: no underscore, `#`, angle bracket or colon-joined name, and not one
    /// id-shaped token (with a digit, hyphen, dot or capital inside it).
    static func isPlainWords(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains(where: { "_#<>{}`".contains($0) }) else { return false }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard tokens.count == 1, let token = tokens.first else { return true }
        let inner = token.dropFirst()
        return !token.contains(where: { $0.isNumber || $0 == "-" || $0 == "." || $0 == ":" })
            && !inner.contains(where: \.isUppercase)
    }

    /// The voice owns the hand-off (`HandOffLine`); nobody else says it.
    static let voiceHandOffAction = "the request went to an agent that checks the rest in the background; nothing "
        + "said it yet this turn, so say it once, in one plain clause of your own, without naming a model or a "
        + "route"

    /// The request stops for the person before it is sent; nothing went to an agent yet.
    static let heldDispatchAction = "the request is waiting for the person to choose how it is sent; nothing went "
        + "to an agent yet, so do not say that an agent is working on it or checking it"

    /// One action as the voice may claim it, in plain words: no action
    /// names, ids or underscores.
    static func describe(_ action: Decide.Action, board: Decide.BoardState) -> String? {
        switch action {
        case let .show(address): return "the view moved to \(spokenName(address, board: board))"
        case let .present(address): return "\(spokenName(address, board: board)) fills the screen"
        case .restorePresentation: return "the whole board is back in view"
        case let .serve(control, address):
            let name = spokenName(address, board: board)
            switch control {
            case .start: return "\(name) is starting"
            case .restart: return "\(name) is starting again"
            case .stop: return "\(name) was stopped"
            case .retry: return "\(name) is trying its setup again"
            case .downloadNode: return "the Node.js download page opened in the browser"
            case .applyComments: return "an agent is applying the comments on \(name)"
            case let .page(number): return "\(name) shows slide \(number)"
            case .next: return "\(name) shows the next slide"
            case .previous: return "\(name) shows the previous slide"
            case .present: return "\(name) is presenting"
            case .exitPresent: return "\(name) is back to the deck"
            }
        case let .move(address): return "\(spokenName(address, board: board)) was moved"
        case .draw: return "a drawing is being made on the whiteboard"
        // An island being written is not shown yet.
        case .openIsland: return "an island with the details is being written and is not shown yet"
        case let .amend(address):
            return "the details are being added to \(spokenName(Address(surface: address.surface), board: board))"
                + " and are not shown yet"
        // One hand-off line per dispatch.
        case .dispatch: return "the request went to an agent (already said this turn; do not say it again)"
        case let .send(ref):
            switch ref.action {
            case .confirm: return "told the running task to go ahead"
            case .refine, .new: return "passed the change to the running task"
            case .cancel, .stop: return "asked the running task to stop"
            case .reroute: return "moved the work to the route named"
            }
        case .reroute: return "moved the work to the route named"
        case .stopSpeaking, .say: return nil
        // What the build does this turn; the map's recorded state is `mapFactLine`.
        case .changeMap(.build):
            switch board.pullRequest?.mapStage {
            case .quick?: return mapStatus("quick", board: board)
            case .full?: return mapStatus("full", board: board)
            default: return mapStatus("build", board: board)
            }
        case .changeMap(.walk): return mapStatus("walk", board: board)
        case .changeMap(.openFile): return mapStatus("open_file", board: board)
        case .openBrowserTab: return "a browser tab is opening on the board"
        case .guide: return nil
        case .answerAgent: return "the answer went back to the agent that asked"
        }
    }

    static func mapStatus(_ key: String, board: Decide.BoardState) -> String? {
        let skills = PresentationSkillRegistry.shared
        let skill = board.pullRequest.flatMap { skills.skill(presenting: $0.ref) }
            ?? board.skillIsland.flatMap { skills.skill($0.skill) }
            ?? skills.skill(forSubject: PresentationSkill.pullRequestSubject)
        return skill?.presentation.map?.status[key]
    }

    /// The recorded state of the pull request's code map; with no pull request, says there is nothing to map while a pack that maps is held.
    static func mapFactLine(_ board: Decide.BoardState) -> String? {
        guard let pr = board.pullRequest else {
            guard let held = board.skillIsland,
                  PresentationSkillRegistry.shared.skill(held.skill)?.presentation.map != nil else { return nil }
            return "- No pull request is in play, so there is no code map of changes to show or build."
        }
        let subject = "pull request \(pr.ref.shortName)"
        if let island = pr.mapOnBoard {
            let name = spokenName(Address(surface: island), board: board)
            let shown = "- The code map of \(subject) is on the board, as \(name)."
            return pr.mapStage == .quick
                ? shown + " It shows each changed file and function; the links between the files are not drawn yet."
                : shown
        }
        switch pr.mapStage {
        case .none: return "- No code map of \(subject) exists yet; none is on the board."
        case .quick, .full: return "- A code map of \(subject) is built but is not on the board."
        }
    }

    /// The presenting skill's `voice_ready` line, filled with what is ready and not shown on the board;
    /// `nil` when nothing is, or the skill has no such prompt.
    static func readyLine(_ board: Decide.BoardState) -> String? {
        guard !board.ready.isEmpty else { return nil }
        let skills = PresentationSkillRegistry.shared
        let skill = board.pullRequest.flatMap { skills.skill(presenting: $0.ref) }
            ?? board.skillIsland.flatMap { skills.skill($0.skill) }
            ?? skills.skill(forSubject: PresentationSkill.pullRequestSubject)
        let list = board.ready.map { "  - " + $0.label }.joined(separator: "\n")
        return skill?.presentation.prompt("voice_ready", filling: ["ready": list])
    }
}
