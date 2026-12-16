import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Perceive
@testable import Decide
@testable import Stage
@testable import TestSupport

// VOI-43 (owner's hand-run 2026-09-04, /tmp/canvas-v20.log). A draw turn
// froze the whole pipeline: the model's own sentence was never spoken, no
// `LLMResponseEndFrame` reached any stage, and the conversation state stayed
// `thinking` until the next utterance. Nothing was spoken in the whole run.
//
// What is left pins the mechanism: turn-ending frames survive the audio
// backlog behind a blocked node.

@Suite("turn-ending frames survive the backlog")
struct DrawTurnPipelineTests {}

/// Slow on every frame — stands in for the production debug tap, which hops
/// to one shared observer actor from fourteen places at once.
private actor SlowTap: FrameProcessor {
    private(set) var seen: [String] = []
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        try? await Task.sleep(nanoseconds: 2_000_000)
        seen.append(String(describing: type(of: frame)))
        return .pass
    }
}

extension DrawTurnPipelineTests {
    /// The v20 mechanism, isolated. A node blocked for seconds inside
    /// `process` (the model stream, or a draw) accumulates a backlog in its
    /// own queue. It pushes its turn-ending frames FIRST and then drains
    /// that backlog into the next node — so the two control frames sit at
    /// the OLDEST end of the next node's 64-slot `.bufferingNewest` queue,
    /// which is exactly the end that queue discards.
    @Test("a turn-ending frame is not evicted by the audio backlog behind it")
    func controlFramesSurviveTheBacklog() async {
        actor SlowTwoPusher: FrameProcessor {
            func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
                guard frame is ProbeFrame else { return .pass }
                try? await Task.sleep(nanoseconds: 300_000_000)
                await push(ToolCallFrame(name: "draw", input: [:]))
                await push(LLMResponseEndFrame(stopReason: "tool_use"))
                return .consumed
            }
        }
        let tap = SlowTap()
        let sp = await ScriptedPipeline.make(
            [SlowTwoPusher(), tap, PassThroughProcessor()],
            names: ["slow", "tap", "tail"]
        )
        await sp.pipeline.push(ProbeFrame(1))
        // The backlog that piles up behind the blocked node, exactly as the
        // microphone's frames do while the model streams.
        for _ in 0..<200 {
            await sp.pipeline.push(AudioFrame(audio: CapturedAudio(
                samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000
            )))
        }
        #expect(await waitUntil(5) { await tap.seen.contains("ToolCallFrame") })
        #expect(await waitUntil(5) { await tap.seen.contains("LLMResponseEndFrame") })
    }
}
