import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Decide
@testable import Work
@testable import CanvasAssembly
@testable import Compose
@testable import TestSupport

// Runs the recorded SSE fixtures (`Tests/Fixtures/sse/anthropic-*.txt`) through the real `VoiceStream`
// parser, over a `VoiceStreaming` test double, and checks the frames the processor actually pushes.
struct LLMProcessorTests {

    // MARK: - Fixture plumbing (same technique as `VoiceStreamTests`)

    enum FixtureError: Error { case notFound(String) }

    static func fixtureText(_ name: String) throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let packageMarker = dir.appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: packageMarker.path) {
                let candidate = dir.appendingPathComponent("Tests/Fixtures/sse/\(name).txt")
                guard let data = FileManager.default.contents(atPath: candidate.path),
                      let text = String(data: data, encoding: .utf8)
                else { throw FixtureError.notFound(name) }
                return text
            }
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        throw FixtureError.notFound(name)
    }

    static func lineStream(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                continuation.yield(String(line))
            }
            continuation.finish()
        }
    }

    // MARK: - Senders

    /// Replays one fixture's raw lines, verbatim, once per `stream(_:)` call.
    final class FixtureSender: VoiceStreaming, @unchecked Sendable {
        private let text: String
        init(fixture: String) throws { self.text = try LLMProcessorTests.fixtureText(fixture) }

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            LLMProcessorTests.lineStream(text)
        }
    }

    /// Yields lines under the test's control and can finish EVERY open stream with an error on demand —
    /// cancellation or a genuine provider failure, whichever the test needs.
    final class HeldSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [AsyncThrowingStream<String, Error>.Continuation] = []
        private(set) var openedCount = 0

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { continuation in
                self.lock.lock()
                self.continuations.append(continuation)
                self.openedCount += 1
                self.lock.unlock()
            }
        }

        func yield(_ line: String) {
            lock.lock(); let live = continuations; lock.unlock()
            for c in live { c.yield(line) }
        }

        /// A complete SSE frame: the data line, then the blank-line terminator `VoiceStream`'s frame parser
        /// waits for before it treats anything as a whole frame — a bare `data:` line with no following blank
        /// line sits buffered forever.
        func yieldTextDelta(_ text: String) {
            yield(HeldSenderLines.textLine(text))
            yield("")
        }

        /// What a real `URLSession.bytes(for:)` throws once its Task is cancelled: `URLError(.cancelled)` —
        /// code −999 — NOT `CancellationError`.
        func failAllWithCancellation() {
            lock.lock(); let live = continuations; lock.unlock()
            for c in live { c.finish(throwing: URLError(.cancelled)) }
        }

        /// Ends every open stream normally, as a provider closing the body.
        func finishAll() {
            lock.lock(); let live = continuations; lock.unlock()
            for c in live { c.finish() }
        }

        /// A genuine mid-stream failure — not cancellation.
        func failAllWithError(_ message: String) {
            lock.lock(); let live = continuations; lock.unlock()
            for c in live { c.finish(throwing: NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])) }
        }
    }

    // MARK: - Rig

    static func credential() -> VoiceCredential {
        VoiceCredential(kind: .anthropicAPIKey, token: "test-token")
    }

    static func context() -> VoiceContext.Assembled {
        VoiceContext.Assembled(prompt: "You are a test.", cacheablePrefixLength: 0, hasFacts: false)
    }

    static func requestFrame(text: String = "What does this project do?") -> LLMRequestFrame {
        LLMRequestFrame(messages: [ConversationMessage(role: .user, text: text)])
    }

    /// One `LLMProcessor` wired into a real `Pipeline` via `ScriptedPipeline` (a pass-through second node so
    /// `push` really exercises the node/epoch machinery instead of a bare actor call).
    static func makeRig(sender: any VoiceStreaming) async -> ScriptedPipeline {
        let llm = VoiceTurnNode(sender: sender, credential: credential(), context: { context() })
        return await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
    }

    // MARK: - Text fixture: start, N deltas, end

    @Test("text fixture: start, N deltas in order, end")
    func textFixtureProducesStartDeltasEnd() async throws {
        let sender = try FixtureSender(fixture: "anthropic-text")
        let rig = await Self.makeRig(sender: sender)

        // Not `rig.push` — its `settle` polls total frame counts and can observe two equal counts in the LULL
        // between `LLMRequestFrame` being enqueued and the processor's first push, because `FixtureSender`'s
        // stream is itself backed by a separate `Task` with its own scheduling hops.
        await rig.pipeline.push(Self.requestFrame())
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        // The LLM node itself only ever RECEIVES `StartFrame` (from `Pipeline.start`) and `LLMRequestFrame` —
        // everything the processor pushes travels downstream and is recorded at the tail tap instead (index
        // 1), not here.
        let received = await rig.types(at: 0)
        #expect(received.contains("LLMRequestFrame"))

        let types = await rig.types(at: 1)
        #expect(types.contains("LLMResponseStartFrame"))
        #expect(types.last == "LLMResponseEndFrame")

        let allFrames = await rig.frames(at: 1)
        let deltas: [LLMTextFrame] = allFrames.compactMap { $0 as? LLMTextFrame }
        // The fixture carries 3 `content_block_delta` text events, with a `ping` keepalive interleaved.
        #expect(!deltas.isEmpty)
        let joinedText = deltas.map { $0.delta }.joined()
        #expect(joinedText.contains("OutcomeCoordinator"))

        // No tool call in this fixture.
        #expect(!types.contains("ToolCallFrame"))

        // The end frame is the ordinary path, not the error path.
        let end = allFrames.compactMap { $0 as? LLMResponseEndFrame }.last
        #expect(end?.stopReason != "error")
    }

    // The tool fixture and tool-only draw tests went with the model's own tools: the voice model is offered
    // `recall` only, and what is shown or sent comes from the plan.

    // MARK: - Max_tokens truncation: the end frame says why

    @Test("a stream truncated by max_tokens still ends the turn, carrying stopReason so a caller can tell")
    func maxTokensTruncationReachesTheEndFrame() async throws {
        let sender = try FixtureSender(fixture: "anthropic-max-tokens")
        let rig = await Self.makeRig(sender: sender)

        await rig.pipeline.push(Self.requestFrame())
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let allFrames = await rig.frames(at: 1)

        #expect(!allFrames.contains { $0 is ToolCallFrame })

        let end = try #require(allFrames.compactMap { $0 as? LLMResponseEndFrame }.last)
        #expect(end.stopReason == "max_tokens")

        // This must keep passing or the turn silently stops being reported as answered.
        #expect(end.stopReason != "error")
    }

    // MARK: - Cancellation: nothing pushed afterwards

    @Test("a stream cancelled mid-delta pushes nothing afterwards")
    func cancelledStreamPushesNothingAfter() async throws {
        let sender = HeldSender()
        let rig = await Self.makeRig(sender: sender)

        // Push the request without waiting for settle — the stream stays open, so `settle` would otherwise
        // spin for its own timeout.
        await rig.pipeline.push(Self.requestFrame())

        // Wait until the sender has actually opened its stream and the processor is mid-delivery.
        #expect(await waitUntil(2) { sender.openedCount >= 1 })

        sender.yieldTextDelta("Here is the start of a reply. ")
        #expect(await waitUntil(2) {
            await rig.frames(at: 1).contains { ($0 as? LLMTextFrame) != nil }
        })

        let framesBeforeInterrupt = await rig.frames(at: 1).count

        // Barge-in: cancels the node's consumer Task, which is where `LLMProcessor.process` is actually running.
        await rig.pipeline.interrupt(reason: .bargeIn)

        // What a cancelled real transport delivers: URLError(.cancelled).
        sender.failAllWithCancellation()

        #expect(await waitUntil(2) { await rig.head.interruptions == 1 })
        // A bounded allowance for that still-running delivery to actually observe the cancellation and return
        // — there is no positive signal for "finished pushing nothing", so this is the deliberate, pragmatic
        // wait `ScriptedPipeline.settle` cannot substitute for when what is being proven is an ABSENCE.
        try await Task.sleep(nanoseconds: 300_000_000)
        await rig.settle()

        let framesAfter = await rig.frames(at: 1)
        // Nothing new arrived downstream after the interrupt landed — in particular no `LLMResponseEndFrame`
        // and no `OutcomeFrame`: that report is `TraceProcessor`'s job (Q11), from `interrupted(push:)`, not
        // this processor's.
        #expect(framesAfter.count == framesBeforeInterrupt)
        #expect(await rig.head.interruptions == 1)
        #expect(!framesAfter.contains { $0 is LLMResponseEndFrame })
        #expect(!framesAfter.contains { $0 is OutcomeFrame })
    }

    // MARK: - Error mid-reply: end frame still emitted

    @Test("a stream that errors mid-reply still emits LLMResponseEndFrame(stopReason: \"error\") then OutcomeFrame(.failed)")
    func errorMidReplyStillEmitsEndFrame() async throws {
        let sender = HeldSender()
        let rig = await Self.makeRig(sender: sender)

        await rig.pipeline.push(Self.requestFrame())
        #expect(await waitUntil(2) { sender.openedCount >= 1 })

        sender.yieldTextDelta("partial reply before the network dies. ")
        #expect(await waitUntil(2) {
            await rig.frames(at: 1).contains { ($0 as? LLMTextFrame) != nil }
        })

        sender.failAllWithError("connection reset")
        // Not a bare `settle` — its total-frame-count poll can observe a stable count in the LULL between the
        // error being thrown and this processor pushing the two frames that follow it, the same race
        // `textFixtureProducesStartDeltasEnd` hit at start-up.
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let types = await rig.types(at: 1)
        #expect(types.contains("LLMResponseEndFrame"))
        #expect(types.contains("OutcomeFrame"))

        let allFrames = await rig.frames(at: 1)
        let end = allFrames.compactMap { $0 as? LLMResponseEndFrame }.first
        #expect(end?.stopReason == "error")

        // The end frame must come BEFORE the outcome — the chunker's flush is what makes the buffered text
        // speakable, and it has to happen before the turn is reported failed.
        let endIndex = types.firstIndex(of: "LLMResponseEndFrame")
        let outcomeIndex = types.firstIndex(of: "OutcomeFrame")
        #expect(endIndex != nil && outcomeIndex != nil && endIndex! < outcomeIndex!)

        guard case let .failed(reason)? = allFrames.compactMap({ $0 as? OutcomeFrame }).first?.outcome else {
            Issue.record("expected OutcomeFrame(.failed)")
            return
        }
        #expect(reason.contains("connection reset"))
    }

    // MARK: - Ping frames: handled, not mistaken for anything

    @Test("event: ping frames are skipped, not mistaken for a delta or the end")
    func pingFramesAreSkipped() async throws {
        // The text fixture already carries a `ping` keepalive between `content_block_start` and the first
        // `content_block_delta` — this test asserts on it directly rather than only incidentally, via a
        // fixture built to carry nothing else unusual.
        let text = try Self.fixtureText("anthropic-text")
        #expect(text.contains("event: ping"))

        let sender = try FixtureSender(fixture: "anthropic-text")
        let rig = await Self.makeRig(sender: sender)
        await rig.pipeline.push(Self.requestFrame())
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let types = await rig.types(at: 1)
        // Only the frames this processor is defined to emit — a ping must not surface as an extra
        // `LLMTextFrame`, a spurious `LLMResponseEndFrame`, or anything else recognisable.
        let allowed: Set<String> = [
            "StartFrame", "LLMResponseStartFrame", "LLMTextFrame", "LLMTextBlockEndFrame", "LLMResponseEndFrame",
            // The plan, the turn's first token and the cue table the reply was offered.
            "TurnPlanFrame", "ReplyFirstTokenFrame", "CueTableFrame",
        ]
        #expect(Set(types).isSubset(of: allowed))
        #expect(types.filter { $0 == "LLMResponseEndFrame" }.count == 1)
    }

    // MARK: - Scripted replies

    /// Replays one fixture per `stream(_:)` call, in order, and keeps every request it was handed.
    final class ScriptedSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var fixtures: [String]
        private var sent: [URLRequest] = []

        init(fixtures names: [String]) throws {
            self.fixtures = try names.map { try LLMProcessorTests.fixtureText($0) }
        }

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock()
            sent.append(request.urlRequest)
            let next = fixtures.isEmpty ? nil : fixtures.removeFirst()
            lock.unlock()
            guard let next else { return AsyncThrowingStream { $0.finish() } }
            return LLMProcessorTests.lineStream(next)
        }

        var requests: [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return sent
        }
    }

    static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Turn routing doubles

    /// Answers every final call with the same answers.
    struct ImmediateTurnRouter: VoiceTurnRouting {
        let answers: JevAnswers?

        init(_ answers: JevAnswers?) { self.answers = answers }

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            moment == .final ? answers : nil
        }
    }

    static func makeRoutedRig(sender: any VoiceStreaming, router: any VoiceTurnRouting) async -> ScriptedPipeline {
        let llm = VoiceTurnNode(
            sender: sender, credential: credential(), context: { context() }, router: router
        )
        return await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
    }

    @Test("explicit spoken background route stays attached to this dispatch")
    func spokenBackgroundRouteIsParsedWithoutChangingTheBrief() {
        let fields = DecideProcessor.backgroundRouteFields(
            in: "Use Codex with gpt-5.6-terra at high reasoning to inspect the landing page")

        #expect(fields[VoiceTool.backgroundHarnessKey] == "codex")
        #expect(fields[VoiceTool.backgroundModelKey] == "gpt-5.6-terra")
        #expect(fields[VoiceTool.backgroundEffortKey] == "high")
    }

    @Test("phonetic model and reasoning controls resolve to canonical route values")
    func phoneticSpokenBackgroundRouteIsCanonicalized() {
        let fields = DecideProcessor.backgroundRouteFields(
            in: "Instead of GPT five point six Terra, use cloud sonet with medium reasoning")

        #expect(fields[VoiceTool.backgroundHarnessKey] == "claude")
        #expect(fields[VoiceTool.backgroundModelKey] == ModelCatalog.ID.claudeSonnet55)
        #expect(fields[VoiceTool.backgroundEffortKey] == "medium")
    }

    @Test("spoken model and thinking controls use only the catalog vocabulary")
    func spokenModelAndThinkingControlsAreCanonicalized() {
        let fields = DecideProcessor.backgroundRouteFields(
            in: "Dispatch to Claude Opus with high thinking")

        #expect(fields[VoiceTool.backgroundHarnessKey] == "claude")
        #expect(fields[VoiceTool.backgroundModelKey] == ModelCatalog.ID.claudeOpus55)
        #expect(fields[VoiceTool.backgroundEffortKey] == "high")
    }

    /// The bare tier name is the whole point of this one.
    @Test("a bare tier name resolves to the catalog model for this dispatch")
    func bareTierNameResolvesToTheCatalogModel() {
        let fields = DecideProcessor.backgroundRouteFields(
            in: "Dispatch to Codex Astra")
        let route = VoiceTool.backgroundRoute(in: fields)

        #expect(route?.harness == .codex)
        #expect(route?.model == ModelCatalog.ID.gpt56Astra)
        #expect(route?.hasUnsupportedModel == false)
    }

    @Test("a model outside the catalog is preserved for clarification, not rewritten")
    func anUnknownSpokenModelStillAsksForClarification() {
        let route = VoiceTool.backgroundRoute(in: [
            VoiceTool.backgroundHarnessKey: "codex",
            VoiceTool.backgroundModelKey: "gpt-4-vega",
        ])

        #expect(route?.model == "gpt-4-vega")
        #expect(route?.hasUnsupportedModel == true)
    }

    // MARK: - Route words people actually say

    @Test("a bare tier name names the model without the provider prefix")
    func bareTierNamesResolve() {
        #expect(DecideProcessor.backgroundRouteFields(in: "use terra")[VoiceTool.backgroundModelKey]
            == ModelCatalog.ID.gpt56Terra)
        #expect(DecideProcessor.backgroundRouteFields(in: "use sol")[VoiceTool.backgroundModelKey]
            == ModelCatalog.ID.gpt6Sol)
        #expect(DecideProcessor.backgroundRouteFields(in: "dispatch to luna")[VoiceTool.backgroundModelKey]
            == ModelCatalog.ID.gpt6Luna)
        #expect(DecideProcessor.backgroundRouteFields(in: "use fable")[VoiceTool.backgroundModelKey]
            == ModelCatalog.ID.claudeFable51)
    }

    @Test("ASR homophones from the logs reach the same route")
    func spokenHomophonesReachTheSameRoute() {
        #expect(DecideProcessor.backgroundRouteFields(in: "dispatch to clod")[VoiceTool.backgroundHarnessKey]
            == "claude")
        #expect(DecideProcessor.backgroundRouteFields(in: "use codecs")[VoiceTool.backgroundHarnessKey]
            == "codex")
        #expect(DecideProcessor.backgroundRouteFields(in: "switch to office")[VoiceTool.backgroundModelKey]
            == ModelCatalog.ID.claudeOpus55)
        #expect(DecideProcessor.backgroundRouteFields(in: "use tera")[VoiceTool.backgroundModelKey]
            == ModelCatalog.ID.gpt56Terra)
    }

    /// The reason the homophones are gated rather than simply listed.
    @Test("an ordinary sentence containing a homophone selects no route")
    func ordinaryHomophoneUseSelectsNoRoute() {
        let fields = DecideProcessor.backgroundRouteFields(
            in: "use cloud storage for the assets and run the deploy")
        #expect(fields[VoiceTool.backgroundHarnessKey] == nil)
        #expect(fields[VoiceTool.backgroundModelKey] == nil)
    }

    /// Substring matching would read "sol" out of "console" and "resolve".
    @Test("route words match on word boundaries, not substrings")
    func routeWordsMatchOnWordBoundaries() {
        let fields = DecideProcessor.backgroundRouteFields(
            in: "use the console to resolve the failing terraform plan")
        #expect(fields[VoiceTool.backgroundModelKey] == nil)
    }

    @Test("a bare effort word next to a route word is the reasoning level")
    func bareEffortNextToARouteWordIsTheLevel() {
        #expect(DecideProcessor.backgroundRouteFields(in: "use claude opus high")[VoiceTool.backgroundEffortKey]
            == "high")
        #expect(DecideProcessor.backgroundRouteFields(in: "dispatch to terra low")[VoiceTool.backgroundEffortKey]
            == "low")
    }

    @Test("a bare effort word on its own is not a reasoning level")
    func bareEffortWordAloneIsNotALevel() {
        #expect(DecideProcessor.backgroundRouteFields(in: "use claude, this is high priority")[VoiceTool.backgroundEffortKey]
            == nil)
    }

    /// "use Claude with terra" must reach AppModel's contradiction guard rather than silently dropping the
    /// model, which is what happened while bare tier names were unparsed.
    @Test("a harness and a model from different harnesses both survive parsing")
    func contradictoryHarnessAndModelBothSurvive() {
        let fields = DecideProcessor.backgroundRouteFields(in: "use Claude with terra")
        #expect(fields[VoiceTool.backgroundHarnessKey] == "claude")
        #expect(fields[VoiceTool.backgroundModelKey] == ModelCatalog.ID.gpt56Terra)
    }
}

/// Shared line-building helpers for `HeldSender`, matching the wire shape `VoiceStream`'s Anthropic parser expects.
enum HeldSenderLines {
    static func textLine(_ text: String) -> String {
        "data: " + String(
            decoding: try! JSONSerialization.data(withJSONObject: [
                "type": "content_block_delta", "index": 0,
                "delta": ["type": "text_delta", "text": text],
            ]), as: UTF8.self)
    }
}
