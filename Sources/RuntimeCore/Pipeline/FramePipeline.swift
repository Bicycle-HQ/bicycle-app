import Base
import Foundation

// `ProcessorNode` is the only type that knows queues, epochs and cancellation. FACT-1…5 each have a test in `ProcessorNodeTests`.

// MARK: - The engine

public actor ProcessorNode {
    private let processor: any FrameProcessor
    private let traceNodeID = UUID().uuidString

    private func traceFrame(_ frame: any Frame, stage: String, epoch: Int, direction: Direction? = nil) {
        guard ModelTrace.enabled, !(frame is AudioFrame), !(frame is VoiceActivityFrame) else { return }
        if let interim = frame as? InterimTranscriptionFrame, interim.text.isEmpty { return }
        var data: [String: Any] = ["nodeID": traceNodeID,
            "processor": String(describing: type(of: processor)), "epoch": epoch,
            "frameType": String(describing: type(of: frame)),
            "payload": ModelTrace.semanticPayload(frame)]
        if let direction { data["direction"] = String(describing: direction) }
        ModelTrace.event(traceNodeID, stage: stage, data: data)
    }

    private var stream: AsyncStream<Envelope>
    private var continuation: AsyncStream<Envelope>.Continuation
    private var consumer: Task<Void, Never>?

    /// Advanced only by `receiveSystem`.
    public private(set) var epoch: Int = 0

    /// After teardown begins nothing else is admitted.
    public private(set) var isStopped = false

    /// Frames dropped under overload this turn; reset on interruption. Known gap: no processor can read it.
    public private(set) var droppedFrameCount = 0

    /// Observable so a restarted consumer fails a test instead of hanging it.
    public private(set) var isConsuming = false
    private var consumerGeneration = 0

    /// Required: a node cannot reach its predecessors, so it hands raises to the owner, which
    /// reinjects at the head. Held strongly: capture the owner `[weak pipeline]` or it leaks.
    private let raiseHandler: @Sendable (any SystemFrame) async -> Void

    /// Dispatching them inside `handleSystem` would re-enter a held baton.
    private var pendingRaises: [any SystemFrame] = []

    private var pastAudioPath: Task<Void, Never>?
    private var isDrainingRaises = false
    private var raiseDrain: Task<Void, Never>?

    /// The latch is handed over, not released, so a frame arriving in between cannot run beside the waiter.
    private var isHandlingSystem = false
    private var systemWaiters: [CheckedContinuation<Void, Never>] = []
    private var openSystemHandlers = 0
    public private(set) var maxOpenSystemHandlers = 0

    public var next: ProcessorNode?

    public nonisolated let endsAudioPath: Bool
    public nonisolated let readsAudioFrames: Bool
    public nonisolated let readsVoiceActivity: Bool

    /// From the end of the audio path on: where audio, activity and the live caption go instead of `next`. `nil` before it.
    private var audioPathRoutes: (audio: ProcessorNode?, activity: ProcessorNode?, caption: ProcessorNode?)?

    /// Weak: `Pipeline` owns every node.
    weak var previous: ProcessorNode?

    /// Backpressure cap applied in `deliver`: only `DroppableUnderLoad` frames are evicted, never a turn's own frames.
    public static let bufferCapacity = 64

    /// The buffer's depth is not observable, so it is counted here.
    private var queueDepth = 0

    public init(
        processor: any FrameProcessor,
        raise: @escaping @Sendable (any SystemFrame) async -> Void
    ) {
        self.processor = processor
        self.raiseHandler = raise
        endsAudioPath = processor is any AudioPathEnd
        let reader = processor as? any AudioPathReader
        readsAudioFrames = reader?.readsAudioFrames ?? false
        readsVoiceActivity = reader?.readsVoiceActivity ?? false
        (stream, continuation) = AsyncStream.makeStream(
            of: Envelope.self,
            bufferingPolicy: .unbounded
        )
    }

    public func setNext(_ node: ProcessorNode?) { next = node }
    public func setPrevious(_ node: ProcessorNode?) { previous = node }
    public func setAudioPathRoutes(audio: ProcessorNode?, activity: ProcessorNode?, caption: ProcessorNode?) {
        audioPathRoutes = (audio, activity, caption)
    }

    /// Not in `init`: an actor's `init` cannot hand `self` to an escaping closure.
    public func start() {
        guard consumer == nil, !isStopped else { return }
        startConsumer()
    }

    // MARK: Data and control — queued, in order, one at a time

    /// First epoch check. `==`, not `>=`: a future-epoch frame would be admitted and then flushed.
    public func receive(_ envelope: Envelope) {
        guard !isStopped else { return }
        guard envelope.epoch == epoch else {             // stale (or future) → deleted
            traceStaleTurnDrop(envelope, at: "receive")
            return
        }
        if case .dropped = continuation.yield(envelope) {
            droppedFrameCount += 1
        } else {
            queueDepth += 1
        }
    }

    /// Head only: anywhere else it would stamp a stale frame fresh.
    public func receiveAtHead(_ frame: any Frame, _ direction: Direction = .downstream) {
        receive(Envelope(frame: frame, epoch: epoch, direction: direction))
    }

    /// Traces each turn-carrying frame an epoch check deletes, so a lost turn does not look like a hang.
    private func traceStaleTurnDrop(_ envelope: Envelope, at check: String) {
        let op: UUID?
        switch envelope.frame {
        case let request as LLMRequestFrame: op = request.operationID
        case let transcript as TranscriptionFrame: op = transcript.operationID
        case let turn as UserTurnFrame: op = turn.operationID
        default: return
        }
        Trace.line("pipeline dropped stale frame=\(type(of: envelope.frame)) op=\(op.map { String($0.uuidString.prefix(8)) } ?? "-")"
                   + " processor=\(type(of: processor)) check=\(check) frame_epoch=\(envelope.epoch) node_epoch=\(epoch)")
    }

    private func startConsumer() {
        let stream = self.stream
        consumerGeneration += 1
        isConsuming = true
        let generation = consumerGeneration
        consumer = Task { [weak self] in
            for await envelope in stream {
                // FACT-1: `cancel()` does not stop `for await` over a non-empty `AsyncStream`; check cancellation by hand.
                if Task.isCancelled { break }
                guard let self else { break }
                await self.deliver(envelope)
            }
            await self?.consumerFinished(generation)
        }
    }

    private func consumerFinished(_ generation: Int) {
        guard generation == consumerGeneration else { return }   // a later loop owns the flag
        isConsuming = false
    }

    /// Internal so tests can drive a delivery suspended on the hop when the epoch moves.
    public func deliver(_ envelope: Envelope) async {
        queueDepth = max(0, queueDepth - 1)
        // Overload cap: a droppable frame with a bufferful still queued behind it is stale.
        if queueDepth >= Self.bufferCapacity, envelope.frame is any DroppableUnderLoad {
            droppedFrameCount += 1
            return
        }
        // FACT-2: second epoch check at dequeue; a frame can go stale while it waits.
        guard envelope.epoch == epoch else {
            traceStaleTurnDrop(envelope, at: "dequeue")
            return
        }

        let push = pushStamped(with: envelope.epoch)
        traceFrame(envelope.frame, stage: "pipeline.receive", epoch: envelope.epoch, direction: envelope.direction)
        let disposition: FrameDisposition
        if ModelTrace.enabled {
            let deliveryID = UUID().uuidString
            disposition = await ModelTrace.$flowID.withValue(envelope.traceFlowID ?? deliveryID) {
                ModelTrace.event(traceNodeID, stage: "pipeline.delivery", data: ["deliveryID": deliveryID, "epoch": envelope.epoch])
                return await processor.process(envelope.frame, push: push)
            }
        } else {
            disposition = await processor.process(envelope.frame, push: push)
        }
        if ModelTrace.enabled, !(envelope.frame is AudioFrame), !(envelope.frame is VoiceActivityFrame) {
            ModelTrace.event(traceNodeID, stage: "pipeline.disposition", data: ["epoch": envelope.epoch,
                "frameType": String(describing: type(of: envelope.frame)), "disposition": String(describing: disposition)])
        }
        if case .pass = disposition {
            await send(envelope.frame, envelope.direction, epoch: envelope.epoch, traceFlowID: envelope.traceFlowID)
        }
    }

    // MARK: System — not queued, and serialised

    /// Nodes adopt the raiser's epoch by bare assignment: per-node increments split the chain, and
    /// `max` stops head reinjection healing it. Serialised, or racing interruptions reverse frame
    /// order.
    public func receiveSystem(_ frame: any SystemFrame, epoch incoming: Int,
                               adopted: (@Sendable () -> Void)? = nil) async {
        guard !isStopped else { return }

        if isHandlingSystem {
            // The baton is handed over, so a frame arriving in the gap cannot jump the queue.
            await withCheckedContinuation { systemWaiters.append($0) }
        } else {
            isHandlingSystem = true
        }

        openSystemHandlers += 1
        maxOpenSystemHandlers = max(maxOpenSystemHandlers, openSystemHandlers)
        await handleSystem(frame, epoch: incoming, adopted: adopted)
        openSystemHandlers -= 1

        if systemWaiters.isEmpty {
            isHandlingSystem = false
            drainPendingRaises()
        } else {
            systemWaiters.removeFirst().resume()
        }
    }

    /// One unstructured, unawaited drain task: dispatching synchronously deadlocks with a node mid-`forwardSystem`.
    private func drainPendingRaises() {
        guard !isDrainingRaises, !pendingRaises.isEmpty else { return }
        isDrainingRaises = true
        raiseDrain = Task { [weak self] in
            while let frame = await self?.nextPendingRaise() {
                await self?.dispatchRaise(frame)
            }
        }
    }

    private func nextPendingRaise() -> (any SystemFrame)? {
        guard !pendingRaises.isEmpty else {
            isDrainingRaises = false
            return nil
        }
        return pendingRaises.removeFirst()
    }

    /// The stop check belongs here; `Pipeline.raiseSystem` must also refuse after its own `stop()`.
    private func dispatchRaise(_ frame: any SystemFrame) async {
        guard !isStopped else { return }
        await raiseHandler(frame)
    }

    private func handleSystem(_ frame: any SystemFrame, epoch incoming: Int,
                              adopted: (@Sendable () -> Void)?) async {
        guard !isStopped else { return }

        traceFrame(frame, stage: "pipeline.system", epoch: incoming)
        epoch = incoming
        // Captured once: re-reading `self.epoch` after an `await` is the defect this file removes.
        let current = epoch

        switch frame {
        case is StartInterruptionFrame:
            // Keep the handle: `waitForConsumer` must still await the old loop after a `StopFrame`.
            consumer?.cancel()
            continuation.finish()
            droppedFrameCount = 0
            queueDepth = 0
            // `pendingRaises` is not cleared: a deferred raise asks for a new turn boundary and must arrive.
            (stream, continuation) = AsyncStream.makeStream(
                of: Envelope.self,
                bufferingPolicy: .unbounded
            )
            adopted?()
            // Forward, then reset: the next node must hold the new epoch or it refuses this node's `.abandoned`.
            if endsAudioPath {
                await forwardPastAudioPath(frame, epoch: current)
            } else {
                await forwardSystem(frame, epoch: current)
            }
            if let interruption = frame as? StartInterruptionFrame {
                await processor.interrupted(reason: interruption.reason, push: pushStamped(with: current))
            } else {
                await processor.interrupted(push: pushStamped(with: current))
            }
            // Restart the consumer only after the async reset, or new-turn frames interleave with it.
            startConsumer()

        case is StopFrame:
            // Terminal: do not restart. `StopFrame` does not move the epoch, so only the cancel stops the drain.
            adopted?()
            consumer?.cancel()
            continuation.finish()
            isStopped = true
            // Lets an owner handler awaiting something cancellable unwind instead of holding `stop()` open.
            raiseDrain?.cancel()
            // Told before forwarding: the next node stops accepting, and a stop mid-reply must silence the agent (I5).
            _ = await processor.process(frame, push: pushStamped(with: current))
            await forwardSystem(frame, epoch: current)

        default:
            // `StartFrame` and `ErrorFrame` do not flush: a non-fatal error must keep the turn's queued audio.
            adopted?()
            _ = await processor.process(frame, push: pushStamped(with: current))
            await forwardSystem(frame, epoch: current)
        }
    }

    // MARK: Emission

    private func pushStamped(with epoch: Int) -> Push {
        Push { [weak self] frame, direction in
            await self?.send(frame, direction, epoch: epoch)
        }
    }

    private func send(_ frame: any Frame, _ direction: Direction, epoch: Int, traceFlowID: String? = nil) async {
        traceFrame(frame, stage: "pipeline.send", epoch: epoch, direction: direction)
        if let system = frame as? any SystemFrame {
            await raise(system)
            return
        }
        let envelope = Envelope(frame: frame, epoch: epoch, direction: direction, traceFlowID: traceFlowID)
        if direction == .downstream, let routes = audioPathRoutes {
            if frame is AudioFrame {
                await routes.audio?.receive(envelope)
                return
            }
            if frame is VoiceActivityFrame {
                await routes.activity?.receive(envelope)
                return
            }
            if let state = frame as? StateFrame, case .hearing = state.state, let caption = routes.caption {
                await caption.receive(envelope)
                return
            }
        }
        switch direction {
        case .downstream: await next?.receive(envelope)
        case .upstream: await previous?.receive(envelope)
        }
    }

    /// Goes to the owner, never propagated here. Deferred while handling a system frame, or the
    /// reinjection deadlocks. Conformers must suspend at `await`, never park on a lock.
    private func raise(_ frame: any SystemFrame) async {
        guard !isHandlingSystem else {
            pendingRaises.append(frame)
            return
        }
        // In a fresh task: inline, the traversal cancels the raiser's own consumer and every `interrupted` runs cancelled (ASR then loses the utterance).
        let handler = raiseHandler
        let traversal = Task { await handler(frame) }
        await traversal.value
    }

    /// Head to tail only; an upstream branch would be a second order and a deadlock.
    private func forwardSystem(_ frame: any SystemFrame, epoch: Int) async {
        await next?.receiveSystem(frame, epoch: epoch)
    }

    /// Waits only for the next node to adopt the epoch; the rest resets in `pastAudioPath` so audio
    /// reaches the ASR sooner.
    private func forwardPastAudioPath(_ frame: any SystemFrame, epoch: Int) async {
        guard let next else { return }
        let (adoption, signal) = AsyncStream.makeStream(of: Void.self)
        pastAudioPath = Task {
            await next.receiveSystem(frame, epoch: epoch, adopted: { signal.yield() })
            signal.finish()
        }
        for await _ in adoption { break }
    }

    public func waitForConsumer() async {
        await consumer?.value
    }

    /// `Pipeline.stop()` awaits this on every node after the `StopFrame`. Call from outside a system traversal.
    public func quiesce() async {
        await raiseDrain?.value
        await pastAudioPath?.value
    }
}

// MARK: - Q3 — the chain

/// `states` must come from `StateFrame`s at the tail, so the pipeline appends this sink.
private actor StateSink: FrameProcessor {
    private let continuation: AsyncStream<ConversationState>.Continuation
    init(continuation: AsyncStream<ConversationState>.Continuation) {
        self.continuation = continuation
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let state = frame as? StateFrame else { return .pass }
        continuation.yield(state.state)
        return .consumed
    }
}

/// The single place a raised system frame goes: it reinjects at the head so the chain never splits.
public actor Pipeline {
    private var nodes: [ProcessorNode] = []

    /// Minted only inside this actor: call-site arithmetic let two interruptions mint the same epoch.
    private var epoch = 0
    private var isStopped = false

    private(set) var raisesRefusedAfterStop = 0

    public nonisolated let states: AsyncStream<ConversationState>
    private let stateContinuation: AsyncStream<ConversationState>.Continuation

    public nonisolated let processorTypeNames: [String]

    public init(processors: [any FrameProcessor]) async {
        let (stream, continuation) = AsyncStream.makeStream(
            of: ConversationState.self,
            bufferingPolicy: .bufferingNewest(64)
        )
        states = stream
        stateContinuation = continuation
        processorTypeNames = processors.map { String(describing: type(of: $0)) }

        let all = processors + [StateSink(continuation: continuation)]
        let built = all.map { processor in
            ProcessorNode(processor: processor, raise: { [weak self] frame in
                await self?.raiseSystem(frame)
            })
        }
        for (index, node) in built.enumerated() {
            if index + 1 < built.count { await node.setNext(built[index + 1]) }
            if index > 0 { await node.setPrevious(built[index - 1]) }
        }
        if let end = built.firstIndex(where: { $0.endsAudioPath }) {
            for index in end..<built.count {
                let after = built[(index + 1)...]
                await built[index].setAudioPathRoutes(audio: after.first { $0.readsAudioFrames },
                                                      activity: after.first { $0.readsVoiceActivity },
                                                      caption: after.last)
            }
        }
        nodes = built
    }

    // MARK: Lifecycle

    /// Tail first, so no node yields into an undrained stream. A stopped pipeline starts nothing more.
    public func start() async {
        guard !isStopped else { return }
        for node in nodes.reversed() {
            guard !isStopped else { return }
            await node.start()
        }
        guard !isStopped else { return }
        await nodes.first?.receiveSystem(StartFrame(), epoch: epoch)
    }

    /// Bounded: a processor parked in `process` would otherwise hold teardown open forever.
    public func stop(teardownTimeout: TimeInterval = 2) async {
        guard !isStopped else { return }
        // Interrupt first so `SpeakerSink` commits what was spoken; before `isStopped` and the
        // `StopFrame`, or it is refused.
        await raiseSystem(StartInterruptionFrame(reason: .stopped))
        isStopped = true
        await nodes.first?.receiveSystem(StopFrame(), epoch: epoch)

        let deadline = Date().addingTimeInterval(teardownTimeout)
        for node in nodes {
            while await node.isConsuming, Date() < deadline {
                try? await Task.sleep(nanoseconds: 500_000)
            }
        }
        // Joins each node's unstructured raise drain; safe because `stop()` holds no baton here.
        for node in nodes { await node.quiesce() }
        stateContinuation.finish()
    }

    // MARK: Frames in

    /// A system frame is routed to `raiseSystem`, never queued behind a model load.
    public func push(_ frame: any Frame) async {
        guard !isStopped else { return }
        if let system = frame as? any SystemFrame {
            await raiseSystem(system)
            return
        }
        await nodes.first?.receiveAtHead(frame)
    }

    public func interrupt(reason: InterruptionReason) async {
        await raiseSystem(StartInterruptionFrame(reason: reason))
    }

    /// The only place an epoch is minted.
    public func raiseSystem(_ frame: any SystemFrame) async {
        // Also the backstop for a raise drain that loses the race with teardown.
        guard !isStopped else {
            raisesRefusedAfterStop += 1
            return
        }

        // A fatal error becomes a `StopFrame` here; a non-fatal one must not flush the turn's audio.
        if let error = frame as? ErrorFrame, error.fatal {
            await stop()
            return
        }
        if frame is StopFrame {
            await stop()
            return
        }
        if frame is StartInterruptionFrame { epoch += 1 }
        let minted = epoch
        await nodes.first?.receiveSystem(frame, epoch: minted)
    }

    // MARK: For tests

    /// After `stop()` returns with nothing parked, every entry must be `false`.
    public func nodesConsuming() async -> [Bool] {
        var values: [Bool] = []
        for node in nodes { values.append(await node.isConsuming) }
        return values
    }

    /// Nothing is minted after `stop()`.
    public var mintedEpoch: Int { epoch }

    public func nodeEpochs() async -> [Int] {
        var values: [Int] = []
        for node in nodes { values.append(await node.epoch) }
        return values
    }
}

/// Processors never see the epoch.
public struct Envelope: Sendable {
    public let frame: any Frame
    public let epoch: Int
    public let direction: Direction
    /// TaskLocal values do not cross the queue's consumer task, so the flow id is captured here.
    public let traceFlowID: String?

    public init(frame: any Frame, epoch: Int, direction: Direction, traceFlowID: String? = nil) {
        self.frame = frame
        self.epoch = epoch
        self.direction = direction
        if ModelTrace.enabled {
            self.traceFlowID = traceFlowID ?? ModelTrace.flowID
                ?? ((frame is UserStoppedSpeakingFrame || frame is UserTurnFrame) ? UUID().uuidString : nil)
        } else {
            self.traceFlowID = nil
        }
    }
}
