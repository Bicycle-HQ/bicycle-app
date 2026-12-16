import Foundation
import Testing

@testable import Base
@testable import Stage

/// `ConversationPresentation` is the whole of the hands-free panel's logic.
///
/// The panel it feeds lives in `CanvasMac`, which has no test target, so every
/// assertion below is one that would otherwise be unverifiable — and each
/// corresponds to a way the panel misleads the user rather than to a crash.
@Suite("Conversation presentation")
struct ConversationPresentationTests {

    @Test func startupShowsTheCurrentModelPreparationStage() {
        var presentation = ConversationPresentation()
        presentation.beginStarting(detail: "Initializing turn detection…")

        #expect(presentation.status == .starting)
        #expect(presentation.control(readiness: .ready).detail == "Initializing turn detection…")

        presentation.updateStarting("Initializing PocketTTS…")
        #expect(presentation.control(readiness: .ready).detail == "Initializing PocketTTS…")

        presentation.markLive()
        #expect(presentation.startingDetail == nil)
    }

    /// The headline requirement: the live partial transcript renders as it
    /// arrives.
    @Test func hearingPublishesThePartialTranscript() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()

        presentation.apply(.hearing("put it in the"))
        #expect(presentation.partialTranscript == "put it in the")

        presentation.apply(.hearing("put it in the downloads folder"))
        #expect(presentation.partialTranscript == "put it in the downloads folder")
    }

    /// `.thinking` carries no text. Reading the state's associated value
    /// directly in the view would blank the transcript here, which reads as
    /// the app having lost what was just said.
    @Test func theTranscriptSurvivesThinkingAndSpeaking() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.apply(.hearing("what changed in the last commit"))

        presentation.apply(.thinking)
        #expect(presentation.partialTranscript == "what changed in the last commit")

        presentation.apply(.speaking)
        #expect(presentation.partialTranscript == "what changed in the last commit")
    }

    /// …and it must NOT survive into the next turn.
    @Test func aNewTurnClearsThePreviousTranscript() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.apply(.hearing("first question"))
        presentation.apply(.thinking)
        presentation.apply(.speaking)

        presentation.apply(.listening)
        #expect(presentation.partialTranscript.isEmpty)
    }

    @Test func assistantResponseStreamsAsModelDeltasArrive() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()

        presentation.beginAssistantResponse()
        presentation.appendAssistantDelta("I can show ")
        presentation.appendAssistantDelta("this immediately.")

        #expect(presentation.assistantResponse == "I can show this immediately.")
        #expect(presentation.assistantResponseIsGenerating)

        presentation.endAssistantResponse()
        #expect(!presentation.assistantResponseIsGenerating)
        #expect(presentation.assistantResponse == "I can show this immediately.")
    }

    @Test func audibleAssistantChunksMarkTheLiveResponseAsSpeaking() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.beginAssistantResponse()
        presentation.appendAssistantDelta("First sentence. Second sentence.")

        presentation.markAssistantSpeechStarted("First sentence. ")

        #expect(presentation.spokenAssistantResponse == "First sentence. ")
        #expect(presentation.isAssistantSpeaking)
    }

    @Test func committingOrStartingANewUserTurnClearsTheProvisionalAssistantResponse() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.beginAssistantResponse()
        presentation.appendAssistantDelta("A completed answer.")

        presentation.commitAssistantResponse()
        #expect(presentation.assistantResponse.isEmpty)
        #expect(presentation.spokenAssistantResponse.isEmpty)

        presentation.beginAssistantResponse()
        presentation.appendAssistantDelta("An interrupted answer.")
        presentation.apply(.hearing("wait"))
        #expect(presentation.assistantResponse.isEmpty)
        #expect(presentation.spokenAssistantResponse.isEmpty)
    }

    /// The guardrail between the model and a write to the user's repository.
    @Test func confirmingIsHeldForTheUserToSee() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()

        presentation.apply(.confirming(ConfirmationPrompt(brief: "push the branch to origin",
                                                          understood: "You want the branch pushed.")))
        #expect(presentation.confirming?.brief == "push the branch to origin")
        #expect(presentation.confirming?.understood == "You want the branch pushed.",
                "the panel renders the sentence the speaker played, not a second paraphrase")
        #expect(presentation.statusLabel == "Waiting for you")
    }

    @Test func confirmingClearsWhenTheConversationMovesOn() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.apply(.confirming(ConfirmationPrompt(brief: "push the branch to origin")))

        presentation.apply(.speaking)
        #expect(presentation.confirming == nil)
    }

    /// The unrecoverable case. A fatal error stops the pipeline; stopping
    /// emits `off`. If `off` cleared the message, the failure would erase its
    /// own explanation and the app would silently stop listening.
    @Test func aFailureSurvivesTheOffThatFollowsIt() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()

        presentation.fail("The microphone was disconnected.")
        presentation.apply(.off)
        presentation.apply(.listening)

        #expect(presentation.status == .failed)
        #expect(presentation.errorMessage == "The microphone was disconnected.")
        #expect(presentation.state == .off)
    }

    /// Starting again is the one action that clears it — the user has just
    /// acted on the message.
    @Test func startingAgainClearsTheError() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.fail("The microphone was disconnected.")

        presentation.beginStarting()
        #expect(presentation.errorMessage == nil)
        #expect(presentation.status == .starting)
    }

    /// `Pipeline.stop()` finishes `states`, and a FATAL `ErrorFrame` is
    /// converted to `stop()` inside `Pipeline.raiseSystem` without ever
    /// traversing the chain. So a stream that ends while nobody asked for it
    /// is the only signal that a fatal error happened at all.
    @Test func theStreamEndingWhileLiveIsTreatedAsAFailure() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()

        presentation.streamEnded()

        #expect(presentation.status == .failed)
        #expect(presentation.errorMessage != nil)
    }

    /// …but a stream that ends because the user asked for it is just the end.
    @Test func theStreamEndingAfterARequestedStopIsNotAFailure() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.beginStopping()

        presentation.streamEnded()

        #expect(presentation.status == .idle)
        #expect(presentation.errorMessage == nil)
    }

    // MARK: - The one control

    /// The whole control, end to end: Talk → Starting → Stop → off.
    @Test func theControlWalksTheWholeConversation() {
        var presentation = ConversationPresentation()

        var control = presentation.control(readiness: .ready)
        #expect(control.title == "Talk")
        #expect(control.isEnabled)
        #expect(!control.isActive)

        presentation.beginStarting()
        control = presentation.control(readiness: .ready)
        #expect(control.title == "Starting…")
        #expect(!control.isEnabled)

        presentation.markLive()
        control = presentation.control(readiness: .ready)
        #expect(control.title == "Stop")
        #expect(control.isEnabled)
        #expect(control.isActive)
        #expect(control.detail == "Listening")

        presentation.beginStopping()
        #expect(!presentation.control(readiness: .ready).isEnabled)

        presentation.streamEnded()
        #expect(presentation.control(readiness: .ready).title == "Talk")
    }

    /// The 73-second cold model load. The control must say what it is doing
    /// and be visibly unavailable — a button that looks pressable and does
    /// nothing for over a minute is indistinguishable from a broken app.
    @Test func theControlIsHonestWhileModelsAreStillLoading() {
        let presentation = ConversationPresentation()

        let control = presentation.control(readiness: .preparing("Loading speech models…"))
        #expect(!control.isEnabled)
        #expect(control.title == "Preparing…")
        #expect(control.detail == "Loading speech models…")
    }

    @Test func theControlNamesWhyItCannotBeUsed() {
        let presentation = ConversationPresentation()

        let control = presentation.control(readiness: .unavailable("Bicycle is not allowed to use the microphone."))
        #expect(!control.isEnabled)
        #expect(control.detail == "Bicycle is not allowed to use the microphone.")
    }

    /// A stale `.preparing` must never be able to disable the button that
    /// stops a running conversation — that would leave the user with a live
    /// microphone and no way to close it.
    @Test func aRunningConversationCanAlwaysBeStopped() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()

        let control = presentation.control(readiness: .preparing("Loading speech models…"))
        #expect(control.title == "Stop")
        #expect(control.isEnabled)
    }

    /// Trying again is the only recovery a hands-free app can offer, so a
    /// failed conversation leaves the control pressable.
    @Test func aFailedConversationCanBeRetried() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.fail("The microphone was disconnected.")

        let control = presentation.control(readiness: .ready)
        #expect(control.title == "Talk")
        #expect(control.isEnabled)
        #expect(!control.isActive)
    }

    /// A pipeline that emits before the caller gets round to `markLive` is
    /// believed rather than dropped.
    @Test func aStateArrivingDuringStartupPromotesToLive() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()

        presentation.apply(.hearing("hello"))

        #expect(presentation.status == .live)
        #expect(presentation.partialTranscript == "hello")
    }

    @Test func theStatusChipNamesEveryState() {
        var presentation = ConversationPresentation()
        #expect(presentation.statusLabel == "Off")

        presentation.beginStarting()
        #expect(presentation.statusLabel == "Starting…")

        presentation.markLive()
        #expect(presentation.statusLabel == "Listening")

        presentation.apply(.hearing("x"))
        #expect(presentation.statusLabel == "Hearing you")

        presentation.apply(.thinking)
        #expect(presentation.statusLabel == "Thinking")

        presentation.apply(.speaking)
        #expect(presentation.statusLabel == "Speaking")
    }
}
