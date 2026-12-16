import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Perceive
@testable import Stage
@testable import Compose

@Suite("Spoken turn continuation")
struct SpokenTurnContinuationTests {
    @Test("speech before two seconds extends one message, even across an interrupted reply")
    func earlyPlayback() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("When I paste")
        await store.finishSpokenReply(playedSeconds: 1.9, interrupted: true)
        await store.appendAssistant("When you… [interrupted]")
        let request = await store.appendSpokenUser("an image")
        #expect(request.last?.role == .user)
        #expect(request.last?.text == "When I paste an image")
        #expect(VoiceRequest.requestMessages(request).first?.role == .user)
        #expect(await store.messages.filter { $0.role == .user }.map(\.text) == ["When I paste an image"])
    }

    @Test("speech onset before the boundary wins over late ASR delivery")
    func decoderDelay() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("first")
        await store.noteSpokenContinuation(playedSeconds: 1.9)
        await store.finishSpokenReply(playedSeconds: 2.4, interrupted: true)
        await store.appendAssistant("heard opening [interrupted]")
        await store.appendSpokenUser("continuation")
        #expect(await store.messages.filter { $0.role == .user }.map(\.text) == ["first continuation"])
    }

    @Test("a decoded continuation that arrives after playback finished uses its original onset")
    func decoderAfterCompletion() async {
        let store = ConversationHistoryStore()
        await store.appendUser("earlier")
        await store.appendAssistant("earlier answer")
        await store.appendSpokenUser("first")
        await store.noteSpokenContinuation(playedSeconds: 1.9)
        await store.finishSpokenReply(playedSeconds: 2.4, interrupted: false)
        await store.appendAssistant("short answer")
        await store.confirmSpokenContinuation()
        let request = await store.appendSpokenUser("continuation")
        #expect(await store.messages.filter { $0.role == .user }.map(\.text) == ["earlier", "first continuation"])
        // The reply played to its end, so it stays the model's own reply;
        // only a reply the continuation cut short becomes a note.
        #expect(await store.messages.map(\.role) == [.user, .assistant, .user, .assistant])
        #expect(request.contains(ConversationMessage(role: .assistant, text: "short answer")))
        #expect(!request.contains { $0.text.hasPrefix("[Canvas interrupted reply]") })
        #expect(request.last == ConversationMessage(role: .user, text: "first continuation"))
    }

    @Test("system voice playback gaps do not advance the continuation boundary")
    func systemPlaybackDuration() {
        var duration = AudiblePlaybackDuration()
        duration.start(at: 10)
        #expect(duration.seconds(at: 11) == 1)
        duration.stop(at: 11)
        #expect(duration.seconds(at: 20) == 1)
        duration.start(at: 20)
        #expect(duration.seconds(at: 21) == 2)
    }

    @Test("a completed reply nobody spoke over ends the turn, whatever its length")
    func shortCompletedReplies() async {
        for seconds in [0.0, 0.8, 1.29, 1.9] {
            let store = ConversationHistoryStore()
            await store.appendSpokenUser("first")
            await store.finishSpokenReply(playedSeconds: seconds, interrupted: false)
            await store.appendAssistant("short answer")
            await store.noteSpokenContinuation(playedSeconds: 0)
            await store.confirmSpokenContinuation()
            await store.appendSpokenUser("continuation")
            #expect(await store.messages.map(\.text) == ["first", "short answer", "continuation"],
                    "\(seconds) s")
        }
    }

    /// /tmp/with-backend-post-refactor-v58.log: "Got it." played 1.29 s and
    /// completed; the next question started ten seconds later and was folded
    /// into the previous user message, the reply between became an
    /// "[Canvas interrupted reply]" note, and the model, seeing only tiny
    /// replies, answered "It".
    @Test("v58: a new question after a completed short reply is its own message, with the reply between")
    func v58ShortReplyLoop() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("Remember that the launch moved to Friday.")
        await store.finishSpokenReply(playedSeconds: 1.29, interrupted: false)
        await store.appendAssistant("Got it.")
        // Ten seconds of silence, then a new question: its onset comes with
        // no reply pending.
        await store.noteSpokenContinuation(playedSeconds: 0)
        await store.confirmSpokenContinuation()
        let request = await store.appendSpokenUser("What should we tell the beta users?")
        let expected = [
            ConversationMessage(role: .user, text: "Remember that the launch moved to Friday."),
            ConversationMessage(role: .assistant, text: "Got it."),
            ConversationMessage(role: .user, text: "What should we tell the beta users?"),
        ]
        let messages = await store.messages
        #expect(messages == expected)
        #expect(request == expected)
    }

    @Test("speech that starts 1.9 s into a reply still playing joins the user message")
    func onsetInsidePlayingReply() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("When I paste")
        await store.noteSpokenContinuation(playedSeconds: 1.9)
        await store.confirmSpokenContinuation()
        await store.finishSpokenReply(playedSeconds: 2.3, interrupted: true)
        await store.appendAssistant("When you paste… [interrupted]")
        let request = await store.appendSpokenUser("an image")
        #expect(await store.messages.filter { $0.role == .user }.map(\.text) == ["When I paste an image"])
        #expect(request.last == ConversationMessage(role: .user, text: "When I paste an image"))
        #expect(request.contains(ConversationMessage(role: .context,
            text: "[Canvas interrupted reply] When you paste… [interrupted]")))
    }

    @Test("speech that starts after a completed 0.8 s reply is a separate message")
    func onsetAfterCompletedReply() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("first")
        await store.finishSpokenReply(playedSeconds: 0.8, interrupted: false)
        await store.appendAssistant("Sure.")
        await store.noteSpokenContinuation(playedSeconds: nil)
        await store.confirmSpokenContinuation()
        await store.appendSpokenUser("second")
        #expect(await store.messages.map(\.role) == [.user, .assistant, .user])
        #expect(await store.messages.filter { $0.role == .user }.map(\.text) == ["first", "second"])
    }

    @Test("two seconds and later starts another message")
    func boundary() async {
        for seconds in [2.0, 2.1] {
            let store = ConversationHistoryStore()
            await store.appendSpokenUser("first")
            await store.finishSpokenReply(playedSeconds: seconds, interrupted: true)
            await store.appendSpokenUser("second")
            #expect(await store.messages.filter { $0.role == .user }.map(\.text) == ["first", "second"])
        }
    }

    @Test("an interruption before any model output preserves the pending user turn")
    func whileThinking() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("first half")
        let replies = SpokenReplyHistory(store: store)
        await replies.interrupted(reason: .bargeIn)
        await store.appendSpokenUser("second half")
        #expect(await store.messages.map(\.text) == ["first half second half"])
    }

    @Test("the replacement request and forwarded transcript carry the entire sentence")
    func mergedRequest() async {
        actor Captured {
            var requests: [LLMRequestFrame] = []
            var transcripts: [TranscriptionFrame] = []
            func add(_ frame: any Frame) {
                if let request = frame as? LLMRequestFrame { requests.append(request) }
                if let transcript = frame as? TranscriptionFrame { transcripts.append(transcript) }
            }
        }
        let store = ConversationHistoryStore()
        let user = UserContextAggregator(store: store)
        let captured = Captured()
        let push = Push { frame, _ in await captured.add(frame) }
        _ = await user.process(TranscriptionFrame(text: "When I paste"), push: push)
        await store.finishSpokenReply(playedSeconds: 0, interrupted: true)
        _ = await user.process(TranscriptionFrame(text: "an image"), push: push)
        #expect(await captured.requests.last?.userUtterance == "When I paste an image")
        #expect(await captured.transcripts.last?.text == "When I paste an image")
    }

    @Test("typed messages separate spoken turns")
    func typedBoundary() async {
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("speech")
        await store.finishSpokenReply(playedSeconds: 0, interrupted: true)
        await store.appendUser("typed")
        await store.appendSpokenUser("new speech")
        #expect(await store.messages.map(\.text) == ["speech", "typed", "new speech"])
    }

    @Test("decoded speech interrupts a pending answer before playback, once")
    func interruptionWhileThinking() async {
        actor Captured {
            var count = 0
            func add(_ frame: any Frame) { if frame is StartInterruptionFrame { count += 1 } }
        }
        let store = ConversationHistoryStore()
        await store.appendSpokenUser("first")
        let controller = InterruptionController()
        await controller.setReplyPending { store.hasPendingSpokenReplyNow }
        let captured = Captured()
        let push = Push { frame, _ in
            await captured.add(frame)
            if frame is StartInterruptionFrame {
                await store.finishSpokenReply(playedSeconds: 0, interrupted: true)
                await controller.interrupted(push: Push { _, _ in })
            }
        }
        _ = await controller.process(VoiceActivityFrame(probability: 1, isAboveThreshold: true), push: push)
        _ = await controller.process(InterimTranscriptionFrame(text: "and"), push: push)
        _ = await controller.process(InterimTranscriptionFrame(text: "and then"), push: push)
        #expect(await captured.count == 1)
    }
}

/// The interruption stage reads these on every partial, so they are read
/// without a hop into the store's or the queue's actor.
@Suite("Playing and pending, read without waiting")
struct PlayingAndPendingNowTests {
    @Test("the store's pending reply, read without waiting, follows the store")
    func pendingReplyNow() async {
        let store = ConversationHistoryStore()
        #expect(!store.hasPendingSpokenReplyNow)
        await store.appendSpokenUser("first")
        #expect(await store.hasPendingSpokenReply)
        #expect(store.hasPendingSpokenReplyNow)
        await store.finishSpokenReply(playedSeconds: 0, interrupted: true)
        #expect(!(await store.hasPendingSpokenReply))
        #expect(!store.hasPendingSpokenReplyNow)
    }

    /// Plays each chunk for a fifth of a second.
    struct SlowPlayer: UtterancePlaying {
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            onStart()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        func cancelCurrent() async {}
    }

    @Test("the speech queue's playing, read without waiting, follows the queue")
    func playingNow() async {
        let queue = SpeechQueue(player: SlowPlayer())
        #expect(!queue.isPlayingNow)
        await queue.enqueue(SpeechChunk(text: "Hello there.", isMidSentence: false), owner: nil)
        #expect(await queue.isPlaying)
        #expect(queue.isPlayingNow)
        let deadline = Date().addingTimeInterval(3)
        while await queue.isPlaying, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(!(await queue.isPlaying))
        #expect(!queue.isPlayingNow)
    }
}
