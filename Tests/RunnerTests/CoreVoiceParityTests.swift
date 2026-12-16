import Foundation
import Testing
import Base
import RuntimeCore
import AssemblyCore

/// Phase 5: spoken turns in the shared engine. Runs on the Mac and, symlinked into PortableTests, under wasmtime.
@Suite("Core parity: spoken turns through CoreAssembler", .serialized)
@MainActor
struct CoreVoiceParityTests {
    typealias P = CoreParityTests

    // Its own board: the typed parity suite runs beside this one.
    static let boardID = UUID(uuidString: "5C0A1D2E-3F40-4152-8364-758697A8B9CA")!

    /// The mic session opens; the person's question arrives as Flux events.
    static func listened(_ received: [CoreCommand]) -> Bool {
        received.contains { if case .listen(true, _) = $0 { true } else { false } }
    }

    /// A spoken reply was captioned and the conversation went back to listening.
    static func replied(_ received: [CoreCommand]) -> Bool {
        guard let spoke = received.lastIndex(where: { if case .speak = $0 { true } else { false } }),
              let caption = received[spoke...].lastIndex(where: { if case .caption = $0 { true } else { false } })
        else { return false }
        return received[caption...].contains { if case .turnState(.listening) = $0 { true } else { false } }
    }

    static func speaks(_ received: [CoreCommand]) -> [(id: String, text: String)] {
        received.compactMap { command in
            if case let .speak(id, text, _, owner, _) = command, owner == BicycleEngine.voiceOwner { return (id, text) }
            return nil
        }
    }

    static func cancelled(_ received: [CoreCommand]) -> Bool {
        received.contains { if case .cancelSpeech(BicycleEngine.voiceOwner, _) = $0 { true } else { false } }
    }

    /// How long a test waits for its exchange. Under wasmtime, beside the other suites, a short timer can
    /// fire many seconds late (the process sits idle, not busy), so the bound is wide; on the Mac each test
    /// takes well under a second.
    static let exchangeSeconds: Double = 600

    /// Lets the engine's tasks run for a while. One sleep: under wasmtime each timer can wake late, so many
    /// short ones add up.
    static func settle(_ milliseconds: Int = 150) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    /// Waits up to `seconds` for `condition`.
    static func wait(seconds: Double = exchangeSeconds, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    static func flux(_ engine: BicycleEngine, _ event: TranscriptEvent?, _ text: String, turn: Int = 0) async {
        let ends = event == .endOfTurn
        await engine.handle(.transcript(partial: ends ? nil : text, final: ends ? text : nil, turnEnd: ends,
                                        event: event, turnIndex: turn))
    }

    /// The host plays a `speak` at once, to its end.
    static func playOut(_ engine: BicycleEngine, _ id: String) async {
        await engine.handle(.speechStarted(id: id))
        await engine.handle(.speechEnded(id: id, heard: Heard(parts: [])))
    }

    @Test("startOfTurn, partials, endOfTurn: one spoken reply, then listening again")
    func fluxTurnReplies() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true, level: 0.8))
                await Self.flux(engine, .startOfTurn, "What")
                await Self.flux(engine, nil, "What is a")
                await Self.flux(engine, nil, "What is a heap")
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "What is a heap?")
            case let .speak(id, _, _, _, _):
                await Self.playOut(engine, id)
            default:
                break
            }
        }, done: Self.replied)
        await engine.finish()

        #expect(Self.listened(received), "the core opened the mic")
        #expect(models.replyCalls.count == 1, "one reply")
        let body = models.replyCalls.first.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(body.contains("What is a heap?"), "the request carries the spoken words")
        #expect(Self.speaks(received).map(\.text).joined(separator: " ").contains("smallest item"), "spoken, owner voice")
        #expect(engine.ledger.rows.map(\.speaker) == [.user, .canvas])
        #expect(engine.ledger.rows.first?.text == "What is a heap?")
        // The states the Mac's trace node reports, in order.
        let states = received.compactMap { command -> ConversationState? in
            if case let .turnState(state) = command { return state }
            return nil
        }
        let thinking = states.firstIndex(of: .thinking)
        let speaking = states.firstIndex(of: .speaking)
        #expect(states.first == .listening, "listening once the mic opened: \(states)")
        #expect(thinking != nil && speaking != nil && thinking! < speaking!, "thinking, then speaking: \(states)")
        #expect(states.last == .listening, "back to listening: \(states)")
    }

    @Test("eagerEndOfTurn starts the reply but says nothing; turnResumed cancels it and the sentence is answered whole")
    func eagerThenResumed() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        final class Flags: @unchecked Sendable { var endSent = false; var spokeEarly = false }
        let flags = Flags()
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "What is")
                await Self.flux(engine, nil, "What is a heap")
                await Self.flux(engine, .eagerEndOfTurn, "What is a heap")
                // The speculative reply was asked for, and its text has streamed (held from the speaker): a
                // resume before it ends cuts a reply with no text, and no row is written. Waited out in short
                // sleeps: under wasmtime one long sleep held back the engine's own short timers until it
                // ended, and the reply's text came only with the resume.
                await Self.wait { models.replyCalls.count == 1 }
                await Self.wait(seconds: 0.6) { false }
                await Self.flux(engine, .turnResumed, "What is a heap")
                await Self.flux(engine, nil, "What is a heap and how does it work")
                await Self.settle()
                flags.endSent = true
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "What is a heap and how does it work?")
            case let .speak(id, _, _, _, _):
                if !flags.endSent { flags.spokeEarly = true }
                await Self.playOut(engine, id)
            default:
                break
            }
        }, done: Self.replied)
        await engine.finish()

        #expect(!flags.spokeEarly, "nothing was said before the turn really ended")
        #expect(models.replyCalls.count == 2, "the speculative reply, then the real one")
        let last = models.replyCalls.last.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(last.contains("What is a heap and how does it work"), "the resumed sentence is answered whole")
        #expect(!Self.speaks(received).isEmpty, "the real reply was spoken")
        let users = engine.ledger.rows.filter { $0.speaker == .user }.map(\.text)
        #expect(users.last == "What is a heap and how does it work?", "one merged message: \(users)")
        // The Mac's record of a reply cut before any of it played: the whole text, marked as not heard from
        // its start; then the real reply.
        let canvas = engine.ledger.rows.filter { $0.speaker == .canvas }.map(\.text)
        #expect(canvas.count == 2, "the cut reply, then the real one: \(canvas)")
        #expect(canvas.first?.hasPrefix("[not heard from here]") == true, "nothing of the speculative reply was heard")
        #expect(canvas.last?.hasPrefix("A heap is a tree") == true)
    }

    @Test("eagerEndOfTurn then endOfTurn: the reply started early is said at the end of turn, with no second call")
    func eagerThenEnd() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        final class Flags: @unchecked Sendable { var endSent = false; var spokeEarly = false }
        let flags = Flags()
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "What is a heap")
                await Self.flux(engine, .eagerEndOfTurn, "What is a heap?")
                await Self.wait { models.replyCalls.count == 1 }
                await Self.settle()
                flags.endSent = true
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "What is a heap?")
            case let .speak(id, _, _, _, _):
                if !flags.endSent { flags.spokeEarly = true }
                await Self.playOut(engine, id)
            default:
                break
            }
        }, done: Self.replied)
        await engine.finish()

        #expect(!flags.spokeEarly, "held until the end of turn")
        #expect(models.replyCalls.count == 1, "the early reply is the reply")
        #expect(!Self.speaks(received).isEmpty)
        #expect(engine.ledger.rows.map(\.speaker) == [.user, .canvas])
    }

    /// The core asked `island`'s page to show `block` (`IslandMessage.show`).
    static func showsBlock(_ received: [CoreCommand], _ block: String, on island: String) -> Bool {
        received.contains { command in
            guard case let .board(.islandMessage(_, id, .object(message))) = command, id == island else { return false }
            return message["type"] == "show" && message["blockID"] == .string(block)
        }
    }

    @Test("a spoken reply that points at the island in view: its cue markers are not spoken, and the cue fires")
    func spokenCue() async throws {
        P.useTemporarySupport()
        // At offset 0 the cue fires as its line starts; the host here ends each line at once, before a later
        // offset would be reached.
        let reply = "⟨hl:h⟩ The header says the smallest item is on top."
        let models = P.CannedModels(reply: reply, route: P.islandOnlyRoute)
        models.laterRoutes = [P.voiceAloneRoute]
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models, http: P.AuthorHTTP()))
        await engine.handle(.start(StartConfig()))
        // A typed question puts an answer island (header block `h`) in view.
        await engine.handle(.userText(text: "How does a heap work?", boardID: Self.boardID))
        let typed = await P.collect(engine, seconds: Self.exchangeSeconds) { received in
            P.answerIsland(received) != nil && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        let island = try #require(P.answerIsland(typed), "the typed turn filled an answer island")
        // The island's page is up: what the core posts to it now goes out.
        await engine.handle(.islandAction(islandID: island, action: ["type": "ready"], boardID: Self.boardID))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "Which part says that")
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "Which part says that?")
            case let .speak(id, _, _, _, _):
                await Self.playOut(engine, id)
            default:
                break
            }
        }, done: { received in
            // The cue goes to the island's page from the main actor once its line starts: before or after the
            // reply's caption.
            Self.replied(received) && Self.showsBlock(received, "h", on: island)
        })
        await engine.finish()

        let spoken = Self.speaks(received).map(\.text).joined(separator: " ")
        #expect(spoken.contains("header says"), "the reply was spoken: \(spoken)")
        #expect(!spoken.contains("⟨") && !spoken.contains("hl:"), "no cue marker is spoken: \(spoken)")
        let shown = Self.showsBlock(received, "h", on: island)
        #expect(shown, "the cue showed the island's header block")
    }

    @Test("words over Canvas's speech with voice activity barge in: cancelSpeech, and the host's cut is kept")
    func bargeIn() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        final class Flags: @unchecked Sendable { var first: String?; var cut = false }
        let flags = Flags()
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "What is a heap")
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "What is a heap?")
            case let .speak(id, _, _, _, _):
                guard flags.first == nil else {
                    await Self.playOut(engine, id)
                    return
                }
                // The first line starts playing; the person talks over it.
                flags.first = id
                await engine.handle(.speechStarted(id: id))
                await Self.settle()
                await engine.handle(.voiceActivity(speaking: true, level: 0.9))
                await Self.flux(engine, .startOfTurn, "Wait", turn: 1)
                await Self.flux(engine, nil, "Wait stop that", turn: 1)
            case .cancelSpeech(BicycleEngine.voiceOwner, _):
                guard let id = flags.first, !flags.cut else { return }
                flags.cut = true
                // As the page sends it: the line was cut a few words in.
                let json = #"{"chunks":[{"text":"\#(P.reply)","playback":"cut","playedText":"A heap is a tree"}],"#
                    + #""isEstimate":true,"playedSeconds":1.2}"#
                let heard = try? CoreProtocol.makeDecoder().decode(Heard.self, from: Data(json.utf8))
                await engine.handle(.speechEnded(id: id, heard: heard ?? Heard(parts: [])))
            default:
                break
            }
        }, done: { _ in flags.cut })
        await Self.settle(300)
        let heard = await engine.voiceHeard(for: flags.first ?? "")
        await engine.finish()

        #expect(Self.cancelled(received), "the barge-in cut Canvas's speech")
        #expect(heard?.wasCut == true, "the host's account of the cut was kept")
        #expect(heard?.text == "A heap is a tree")
    }

    @Test("Canvas's own words coming back through the mic do not barge in")
    func ownEchoDoesNotBargeIn() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        final class Flags: @unchecked Sendable { var echoed = false }
        let flags = Flags()
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "What is a heap")
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "What is a heap?")
            case let .speak(id, text, _, _, _):
                await engine.handle(.speechStarted(id: id))
                if !flags.echoed {
                    flags.echoed = true
                    await Self.settle()
                    // A short stretch of the line, heard back off the speakers.
                    let echo = text.split(separator: " ").prefix(4).joined(separator: " ")
                    await engine.handle(.voiceActivity(speaking: true, level: 0.4))
                    await Self.flux(engine, .startOfTurn, echo, turn: 1)
                    await Self.settle(400)
                    await engine.handle(.voiceActivity(speaking: false))
                }
                await engine.handle(.speechEnded(id: id, heard: Heard(parts: [])))
            default:
                break
            }
        }, done: Self.replied)
        await engine.finish()

        #expect(flags.echoed, "the echo was played back")
        #expect(!Self.cancelled(received), "no barge-in on Canvas's own words")
        #expect(engine.ledger.rows.map(\.speaker) == [.user, .canvas], "the reply was heard whole and recorded")
    }

    @Test("speech the page cannot play (speechEnded notPlayed, no speechStarted) still ends the turn: back to listening")
    func unplayableSpeech() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                // As the page maps Flux: StartOfTurn carries an empty partial.
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "")
                await Self.flux(engine, nil, "What is a heap")
                await engine.handle(.voiceActivity(speaking: false))
                await Self.flux(engine, .endOfTurn, "What is a heap?")
            case let .speak(id, text, _, _, _):
                let json = #"{"chunks":[{"text":"\#(text)","playback":"notPlayed","playedText":""}],"isEstimate":false}"#
                let heard = try? CoreProtocol.makeDecoder().decode(Heard.self, from: Data(json.utf8))
                await engine.handle(.speechEnded(id: id, heard: heard ?? Heard(parts: [])))
            default:
                break
            }
        }, done: Self.replied)
        await engine.finish()
        #expect(models.replyCalls.count == 1)
        #expect(Self.replied(received), "the turn ended and the mic is listening again")
    }

    @Test("a reply held on eagerEndOfTurn is never said once the mic closes")
    func heldReplyDroppedAtClose() async throws {
        let models = P.CannedModels(reply: P.reply)
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            switch command {
            case .listen(true, _):
                await engine.handle(.voiceActivity(speaking: true))
                await Self.flux(engine, .startOfTurn, "What is a heap")
                await Self.flux(engine, .eagerEndOfTurn, "What is a heap?")
                await Self.wait { models.replyCalls.count == 1 }
                await Self.settle()
                await engine.handle(.voiceToggle(on: false))
            case let .speak(id, _, _, _, _):
                await Self.playOut(engine, id)
            default:
                break
            }
        }, done: { received in received.contains { if case .listen(false, _) = $0 { true } else { false } } })
        // Anything the closing let through would come now.
        let after = await P.collect(engine, seconds: 0.5, done: { _ in false })
        await engine.finish()
        #expect(models.replyCalls.count == 1)
        #expect(Self.speaks(received + after).isEmpty, "nothing is said after listen off: \(Self.speaks(received + after))")
    }

    @Test("voiceToggle off closes the mic: listen off, then turnState off")
    func toggleOff() async throws {
        let engine = CoreAssembler.make(capabilities: P.capabilities(models: P.CannedModels(reply: P.reply)))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.voiceToggle(on: true, boardID: Self.boardID))
        let received = await P.collect(engine, seconds: Self.exchangeSeconds, answer: { command in
            if case .listen(true, _) = command { await engine.handle(.voiceToggle(on: false)) }
        }, done: { received in
            received.contains { if case .listen(false, _) = $0 { true } else { false } }
                && received.last == .turnState(.off)
        })
        await engine.finish()
        #expect(Self.listened(received))
        #expect(!engine.isListening)
    }
}
