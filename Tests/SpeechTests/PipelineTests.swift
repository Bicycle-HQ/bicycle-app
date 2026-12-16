import Foundation
import Testing
@testable import Base
@testable import TestSupport

/// The engine (Q2) deliberately cannot propagate a system frame raised mid-chain: a node reaches its
/// successors and never its predecessors, so self-propagation splits the chain and kills the conversation
/// silently.
struct PipelineTests {

    // MARK: - Wiring

    @Test("start() reaches every node, including the terminal state sink")
    func startReachesEveryNode() async {
        let scripted = await ScriptedPipeline.passThrough(4)

        let rows = await scripted.allTypes()
        for (index, row) in rows.enumerated() {
            #expect(row.contains("StartFrame"), "node \(index) never saw StartFrame — \(row)")
        }
        // The state sink is a node like any other; the epoch vector is one longer than the caller's processor
        // list because of it.
        let epochs = await scripted.epochs()
        #expect(epochs == [0, 0, 0, 0, 0])
    }

    @Test("a pushed frame traverses the whole chain")
    func aPushedFrameTraversesTheWholeChain() async {
        let scripted = await ScriptedPipeline.passThrough(4)

        await scripted.push(ProbeFrame(1))
        // `waitUntil` on the condition, not `settle`'s quiescence guess.
        _ = await waitUntil(5) { await scripted.allProbeIDs() == [[1], [1], [1], [1]] }

        let seen = await scripted.allProbeIDs()
        #expect(seen == [[1], [1], [1], [1]])
    }

    // MARK: - The raise sink — the whole task

    @Test("a mid-chain raise converges EVERY node on one epoch")
    func aMidChainRaiseConvergesEveryNodeOnOneEpoch() async {
        // The raiser sits at index 2 of 5 — `InterruptionController`'s real position, two nodes from each
        // end, so a half-propagation is visible as a split vector rather than as a uniform one.
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            PassThroughProcessor(),
            ScriptedRaiser(),
            PassThroughProcessor(),
            PassThroughProcessor(),
        ])

        await scripted.push(ProbeFrame(1))
        await waitUntil { await scripted.epochs().allSatisfy { $0 == 1 } }

        // Six: five processors plus the `Pipeline`'s own state sink.
        let epochs = await scripted.epochs()
        #expect(epochs == [1, 1, 1, 1, 1, 1])
    }

    @Test("a fresh frame reaches the TAIL after a mid-chain raise")
    func aFreshFrameReachesTheTailAfterAMidChainRaise() async {
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            PassThroughProcessor(),
            ScriptedRaiser(),
            PassThroughProcessor(),
            PassThroughProcessor(),
        ])

        await scripted.push(ProbeFrame(1))
        await waitUntil { await scripted.epochs().allSatisfy { $0 == 1 } }
        // The precondition, stated: without it this test passes on a pipeline where the raise went nowhere
        // and no interruption ever happened, which is not the situation it claims to measure.
        let epochs = await scripted.epochs()
        #expect(epochs == [1, 1, 1, 1, 1, 1], "the raise never converged the chain")

        await scripted.push(ProbeFrame(2))
        await waitUntil { await scripted.probeIDs(at: 4).contains(2) }

        // Asserting frame 1 is gone is only half the property, and it is the half that passes on a corpse.
        let seen = await scripted.allProbeIDs()
        #expect(seen == [[1, 2], [1, 2], [1, 2], [2], [2]])
    }

    @Test("two interruptions back to back leave every node in agreement")
    func twoInterruptionsLeaveEveryNodeInAgreement() async {
        let parking = ParkingProcessor()
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            parking,
            PassThroughProcessor(),
            PassThroughProcessor(),
        ])

        // Frame 1 is held mid-delivery at node 1, so it is still in flight when both interruptions land — the
        // only way an old-epoch frame can try to reach the tail AFTER the flush.
        await scripted.pipeline.push(ProbeFrame(1))
        await waitUntil { await parking.isParked }

        await scripted.pipeline.interrupt(reason: .bargeIn)
        await scripted.pipeline.interrupt(reason: .superseded)
        await waitUntil { await scripted.epochs().allSatisfy { $0 == 2 } }
        let epochs = await scripted.epochs()
        #expect(epochs == [2, 2, 2, 2, 2])

        await parking.release()
        await scripted.settle()

        // Nothing from epoch 0 or epoch 1 reaches the tail…
        let atTail = await scripted.probeIDs(at: 3)
        #expect(atTail == [])
        // …and the chain is alive: a frame minted at the current epoch arrives.
        await scripted.push(ProbeFrame(9))
        let seen = await scripted.allProbeIDs()
        #expect(seen == [[1, 9], [1, 9], [9], [9]])
    }

    @Test("stop() completes while a processor is parked mid-process")
    func stopCompletesWhileAProcessorIsParked() async {
        let parking = ParkingProcessor()
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            parking,
            PassThroughProcessor(),
        ])

        await scripted.pipeline.push(ProbeFrame(1))
        await waitUntil { await parking.isParked }

        // A processor parked on a model call must not be able to hold teardown open.
        let pipeline = scripted.pipeline
        let completed = await finishes(within: 4) { await pipeline.stop(teardownTimeout: 0.3) }
        #expect(completed, "stop() did not return while a processor was parked")

        await parking.release()
    }

    // MARK: - The UI's stream

    @Test("states are derived from StateFrames at the tail")
    func statesAreDerivedFromStateFramesAtTheTail() async {
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            PassThroughProcessor(),
            StateEmittingProcessor(.thinking),
        ])

        let collected = StateCollector()
        let states = scripted.pipeline.states
        Task { for await state in states { await collected.append(state) } }

        await scripted.push(ProbeFrame(1))
        await waitUntil { await collected.states.count == 1 }

        let states2 = await collected.states
        #expect(states2 == [.thinking])
    }

    actor StateCollector {
        private(set) var states: [ConversationState] = []
        func append(_ state: ConversationState) { states.append(state) }
    }

    // MARK: - The script

    @Test("every event in the eleven-kind vocabulary reaches the chain")
    func everyEventKindReachesTheChain() async {
        let scripted = await ScriptedPipeline.passThrough(2)

        await scripted.run([
            .audio,
            .partial("hel"),
            .voiceActivity(true),
            .turnEnd,
            .llmEnd,
            .ttsStart,
            .confirm("yes"),
            .error("asr failed"),
            .advanceClock(0.9),
            .interrupt,
            .stop,
        ])

        let clockNow = await scripted.clock.now
        #expect(clockNow == 0.9)
        let types = await scripted.types(at: 1)
        #expect(types == [
            "StartFrame",
            "AudioFrame",
            "InterimTranscriptionFrame",
            "VoiceActivityFrame",
            "UserStoppedSpeakingFrame",
            "LLMResponseEndFrame",
            "TTSTextFrame",
            "TranscriptionFrame",
            "ErrorFrame",
            "StopFrame",
        ])
        // The head saw exactly what node 1 saw — **once each**.
        let headTypes = await scripted.types(at: 0)
        #expect(headTypes == types)
        // `.interrupt` is not in that list on purpose: `StartInterruptionFrame` never reaches `process`, it
        // goes down the `interrupted(push:)` channel — which the tap counts separately.
        let interruptions = await scripted.taps[1].interruptions
        #expect(interruptions == 2)
    }

    @Test("the speaker's TTS frames travel upstream to nodes nearer the head")
    func ttsFramesTravelUpstream() async {
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            PassThroughProcessor(),
            FakeSpeaker(),
        ])

        await scripted.run(.ttsStart)
        // On the condition rather than on quiescence (I7): upstream travel is two extra hops, and `settle`
        // cannot tell "not yet" from "never". Index 0, the FARTHEST hop — waiting on index 1 and then reading
        // index 0 is the same off-by-one-hop race in miniature.
        _ = await waitUntil(5) { await scripted.types(at: 0).contains("SpokenTextFrame") }

        // The controller and the assistant aggregator sit nearer the head and both need these.
        #expect(await scripted.types(at: 0).contains("TTSStartedFrame"))
        #expect(await scripted.types(at: 0).contains("SpokenTextFrame"))
        #expect(await scripted.types(at: 1).contains("SpokenTextFrame"))
    }

    @Test("stop() returns with every consumer already finished")
    func stopReturnsWithEveryConsumerFinished() async {
        let scripted = await ScriptedPipeline.passThrough(4)
        for id in 1...20 { await scripted.pipeline.push(ProbeFrame(id)) }

        await scripted.pipeline.stop()

        // Not decoration: `stop` is what `VoiceModel` awaits before it tells the user the conversation is
        // over, and a consumer still draining is a processor still being handed frames after that point.
        let consuming = await scripted.pipeline.nodesConsuming()
        #expect(consuming == [false, false, false, false, false])
    }

    @Test("stop() completes with a raise already queued, and nothing is raised after")
    func stopCompletesWithARaiseQueuedAndNothingFollows() async {
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            LateRaiser(),
            PassThroughProcessor(),
        ])

        // The raise happens inside `interrupted(push:)`, so the node DEFERS it (its own baton is held) and
        // dispatches it later from an unstructured drain task.
        await scripted.pipeline.interrupt(reason: .bargeIn)

        let pipeline = scripted.pipeline
        let completed = await finishes(within: 4) { await pipeline.stop(teardownTimeout: 0.5) }
        #expect(completed, "stop() did not return with a raise queued in a node's drain")

        await scripted.settle()
        // Every node's last frame is the `StopFrame`.
        for (index, row) in await scripted.allTypes().enumerated() {
            #expect(row.last == "StopFrame", "node \(index) saw \(row.suffix(3)) after teardown")
        }
    }

    @Test("a side effect performed after an interruption is observable")
    func aSideEffectAfterAnInterruptionIsObservable() async {
        let side = SideEffectingProcessor()
        let scripted = await ScriptedPipeline.make([
            PassThroughProcessor(),
            side,
            PassThroughProcessor(),
        ])

        await scripted.pipeline.push(ProbeFrame(1))
        await waitUntil { await side.isParked }

        await scripted.pipeline.interrupt(reason: .bargeIn)
        await side.release()
        await scripted.settle()

        // NOT a claim that the architecture prevents this — it does not, and the doc comment on
        // `interrupted(push:)` says why it must not try.
        let after = await side.effectsAfterInterruption
        #expect(after == ["reset", "speak(1)"])
        let atTail = await scripted.probeIDs(at: 2)
        #expect(atTail == [])
    }

    @Test("nothing is minted after stop()")
    func nothingIsMintedAfterStop() async {
        let scripted = await ScriptedPipeline.passThrough(3)
        await scripted.pipeline.stop()
        // `stop` itself raises ONE `.stopped` interruption before the StopFrame (so the aggregator can commit
        // what was spoken), and that legitimately mints one epoch.
        let afterStop = await scripted.pipeline.mintedEpoch
        #expect(afterStop == 1)

        await scripted.pipeline.interrupt(reason: .bargeIn)
        await scripted.pipeline.interrupt(reason: .superseded)

        // The nodes refuse everything once stopped, so a missing latch here is invisible in their epochs —
        // the pipeline's own counter is the only place it shows.
        let minted = await scripted.pipeline.mintedEpoch
        #expect(minted == afterStop)
    }

    // MARK: - Termination (plan §3.4b)

    @Test("a fatal error terminates the pipeline; one after stop does nothing")
    func aFatalErrorTerminatesAndOneAfterStopDoesNothing() async {
        let scripted = await ScriptedPipeline.passThrough(3)

        await scripted.pipeline.push(ErrorFrame(message: "mic died", fatal: true))
        await waitUntil { await scripted.types(at: 2).contains("StopFrame") }
        let tailTypes = await scripted.types(at: 2)
        #expect(tailTypes.contains("StopFrame"), "tail saw \(tailTypes)")

        // The negative control the plan names by hand: after teardown, a fatal error emits NOTHING.
        let before = await scripted.types(at: 2)
        await scripted.pipeline.push(ErrorFrame(message: "again", fatal: true))
        await scripted.settle()
        let after = await scripted.types(at: 2)
        #expect(after == before)
    }
}
