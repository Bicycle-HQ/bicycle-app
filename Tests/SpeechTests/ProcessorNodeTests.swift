import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import TestSupport

/// Every correctness property the queue architecture claims lives in `ProcessorNode`, and ten later
/// processors inherit whatever is built here, so these tests are the load-bearing ones. The doubles are
/// **actors**, deliberately: `FrameProcessor` is an `Actor` protocol because every real processor holds
/// per-turn state, and Q4–Q11 should inherit this shape rather than each rediscovering it.
struct ProcessorNodeTests {

    // MARK: - Doubles

    struct TestFrame: Frame, Equatable { let id: Int }

    /// The same frame, but marked as backpressure fodder — what a microphone chunk is.
    struct DroppableTestFrame: Frame, Equatable, DroppableUnderLoad { let id: Int }

    /// A one-shot latch. `Gate` exists because "wait until the processor has actually parked" is otherwise a
    /// sleep, and a sleep is a flake.
    actor Gate {
        private(set) var isOpen = false
        func signal() { isOpen = true }
    }

    /// A counted permit.
    actor Permits {
        private var count = 0
        func grant(_ n: Int = 1) { count += n }
        func take() async {
            let deadline = Date().addingTimeInterval(3)
            while count == 0 && Date() < deadline {
                try? await Task.sleep(nanoseconds: 200_000)
            }
            if count > 0 { count -= 1 }
        }
    }

    actor EventLog {
        private(set) var events: [String] = []
        func record(_ event: String) { events.append(event) }
    }

    /// Records what it was handed, and how many deliveries were in flight at once.
    actor RecordingProcessor: FrameProcessor {
        private(set) var seen: [Int] = []
        private(set) var seenTypes: [String] = []
        private(set) var interruptions = 0
        private(set) var maxConcurrent = 0
        private var inFlight = 0
        /// Opens when `interrupted(push:)` starts, so a test can push the new turn's frames DURING the reset
        /// rather than hoping to hit the window.
        let interruptedBegan = Gate()

        private let consumes: Bool
        private let name: String
        private let log: EventLog?
        /// Suspension points inside `interrupted(push:)`.
        private let interruptedYields: Int
        private var emitOnInterrupted: TestFrame?
        /// When set, `interrupted(push:)` does not return until the test opens it — the only way to hold a
        /// node's baton open for a known interval and then deliver a system frame into a precise window.
        private let holdInterrupted: Gate?
        private let permits: Permits?
        private(set) var interruptedBegins = 0

        init(
            consumes: Bool = true,
            name: String = "R",
            log: EventLog? = nil,
            interruptedYields: Int = 0,
            emitOnInterrupted: TestFrame? = nil,
            holdInterrupted: Gate? = nil,
            permits: Permits? = nil
        ) {
            self.holdInterrupted = holdInterrupted
            self.permits = permits
            self.consumes = consumes
            self.name = name
            self.log = log
            self.interruptedYields = interruptedYields
            self.emitOnInterrupted = emitOnInterrupted
        }

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            inFlight += 1
            maxConcurrent = max(maxConcurrent, inFlight)
            if let frame = frame as? TestFrame {
                seen.append(frame.id)
                await log?.record("\(name).process(\(frame.id))")
            }
            seenTypes.append(String(describing: type(of: frame)))
            // A real suspension point: if the node were dequeuing while `process` is suspended, a second
            // delivery would interleave here and `inFlight` would reach 2.
            await Task.yield()
            inFlight -= 1
            return consumes ? .consumed : .pass
        }

        func interrupted(push: Push) async {
            interruptions += 1
            await log?.record("\(name).interrupted")
            interruptedBegins += 1
            await permits?.take()
            if let holdInterrupted {
                await interruptedBegan.signal()
                while await !holdInterrupted.isOpen {
                    try? await Task.sleep(nanoseconds: 200_000)
                }
            }
            if interruptedYields > 0 {
                await log?.record("\(name).interrupted-begin")
                await interruptedBegan.signal()
                for _ in 0..<interruptedYields { await Task.yield() }
                await log?.record("\(name).interrupted-end")
            }
            if let frame = emitOnInterrupted { await push(frame) }
        }
    }

    /// Parks on a continuation inside `process`, which is the only way to hold a node mid-delivery and then
    /// do something to it.
    actor BlockingProcessor: FrameProcessor {
        private(set) var seen: [Int] = []
        private(set) var completed: [Int] = []
        private(set) var interruptions = 0
        private(set) var cancelledWhileParked: Bool?

        let parked = Gate()
        private var parkedContinuation: CheckedContinuation<Void, Never>?

        private let parkOn: Int
        private let name: String
        private let log: EventLog?

        init(parkOn: Int, name: String = "B", log: EventLog? = nil) {
            self.parkOn = parkOn
            self.name = name
            self.log = log
        }

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            let identifier: Int
            if let plain = frame as? TestFrame { identifier = plain.id }
            else if let droppable = frame as? DroppableTestFrame { identifier = droppable.id }
            else { return .pass }
            seen.append(identifier)
            await log?.record("\(name).process(\(identifier))")
            if identifier == parkOn {
                await withCheckedContinuation { continuation in
                    parkedContinuation = continuation
                    let gate = parked
                    Task { await gate.signal() }
                }
                cancelledWhileParked = Task.isCancelled
            }
            completed.append(identifier)
            return .pass
        }

        func release() {
            parkedContinuation?.resume()
            parkedContinuation = nil
        }

        func interrupted(push: Push) async {
            interruptions += 1
            await log?.record("\(name).interrupted")
        }
    }

    /// Emits from `process` and consumes the input — the only way a processor gets anything out is `push`.
    actor EmittingProcessor: FrameProcessor {
        private let direction: Direction
        init(direction: Direction) { self.direction = direction }

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            guard let frame = frame as? TestFrame else { return .pass }
            await push(TestFrame(id: frame.id + 1_000), direction)
            return .consumed
        }
    }

    /// Raises a system frame from inside `process`, the way `InterruptionController` (Q8) will.
    actor RaisingProcessor: FrameProcessor {
        private let raised: (any SystemFrame)?
        private let emitted: TestFrame?
        private var hasRaised = false

        init(raise: (any SystemFrame)? = StartInterruptionFrame(reason: .bargeIn), emit: TestFrame? = nil) {
            self.raised = raise
            self.emitted = emit
        }

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            guard frame is TestFrame else { return .pass }
            if let emitted { await push(emitted) }
            // Once.
            if let raised, !hasRaised {
                hasRaised = true
                await push(raised)
                return .consumed
            }
            return emitted == nil ? .pass : .consumed
        }
    }

    /// The test target's stand-in for Q3's `Pipeline`: it owns the chain, it is where a processor's raised
    /// system frame goes, and it **mints the epoch atomically**. The previous helper computed `node.epoch +
    /// 1` at the call site, so two concurrent interruptions read the same value and both minted 1 — a real
    /// 1-in-40 flake on the very test that asserts serialisation.
    actor TestPipeline {
        private var nodes: [ProcessorNode] = []
        private var minted = 0
        private(set) var raised: [String] = []

        func adopt(_ nodes: [ProcessorNode]) { self.nodes = nodes }

        /// Head reinjection (plan F12): one traversal, one order, every node.
        func raise(_ frame: any SystemFrame) async {
            if let error = frame as? ErrorFrame {
                raised.append("ErrorFrame(\(error.message))")
            } else {
                raised.append(String(describing: type(of: frame)))
            }
            if frame is StartInterruptionFrame { minted += 1 }
            let epoch = minted
            await nodes.first?.receiveSystem(frame, epoch: epoch)
        }

        func interrupt(reason: InterruptionReason = .bargeIn) async {
            await raise(StartInterruptionFrame(reason: reason))
        }

        func send(_ frame: any SystemFrame) async { await raise(frame) }
    }

    /// A node whose processor never raises a system frame.
    static func makeNode(_ processor: any FrameProcessor) -> ProcessorNode {
        ProcessorNode(processor: processor, raise: { frame in
            Issue.record("this node's processor raised \(type(of: frame)) and the test has nowhere to put it")
        })
    }

    /// Build a linked chain owned by a `TestPipeline`, started tail-first.
    static func chain(
        _ processors: [any FrameProcessor],
        holdingRaises hold: Permits? = nil
    ) async -> (TestPipeline, [ProcessorNode]) {
        let pipeline = TestPipeline()
        let nodes = processors.map { processor in
            ProcessorNode(processor: processor, raise: { [weak pipeline] frame in
                // Only frames raised BY A NODE wait here; the test's own interrupts go straight to `pipeline.raise`.
                await hold?.take()
                await pipeline?.raise(frame)
            })
        }
        for (index, node) in nodes.enumerated() {
            if index + 1 < nodes.count { await node.setNext(nodes[index + 1]) }
            if index > 0 { await node.setPrevious(nodes[index - 1]) }
        }
        await pipeline.adopt(nodes)
        for node in nodes.reversed() { await node.start() }
        return (pipeline, nodes)
    }

    static func quiesce(_ nodes: [ProcessorNode]) async {
        for node in nodes { await node.quiesce() }
    }

    static func epochs(_ nodes: [ProcessorNode]) async -> [Int] {
        var values: [Int] = []
        for node in nodes { values.append(await node.epoch) }
        return values
    }

    /// Run `operation` and report whether it finished. The budget for "did this finish at all", used by the
    /// F3 deadlock tests.
    static let deadlockBudget: TimeInterval = 30

    static func finishes(within seconds: TimeInterval, _ operation: @escaping @Sendable () async -> Void) async -> Bool {
        let done = Gate()
        Task {
            await operation()
            await done.signal()
        }
        await waitUntil(seconds) { await done.isOpen }
        return await done.isOpen
    }

    /// Raises a system frame from `interrupted(push:)` — the shape that deadlocked.
    actor RaiseOnInterruptProcessor: FrameProcessor {
        private var hasRaised = false
        private(set) var interruptions = 0

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }

        func interrupted(push: Push) async {
            interruptions += 1
            guard !hasRaised else { return }
            hasRaised = true
            await push(StartInterruptionFrame(reason: .superseded))
        }
    }

    /// Raises a system frame while handling `StopFrame` — a `SpeakerSink` or a `MicrophoneSource` reporting a
    /// failure as it closes down.
    actor RaiseTwiceOnInterruptProcessor: FrameProcessor {
        private var hasRaised = false

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }

        func interrupted(push: Push) async {
            guard !hasRaised else { return }
            hasRaised = true
            await push(ErrorFrame(message: "first", fatal: false))
            await push(ErrorFrame(message: "second", fatal: false))
        }
    }

    actor RaiseOnStopProcessor: FrameProcessor {
        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            if frame is StopFrame {
                await push(ErrorFrame(message: "the mic died as we closed it", fatal: true))
            }
            return .pass
        }
    }

    /// Parks inside `process` and pushes AFTER resuming — an ASR or an LLM that was mid-call when the user barged in.
    actor LatePushingProcessor: FrameProcessor {
        let parked = Gate()
        private(set) var pushed = false
        private var continuation: CheckedContinuation<Void, Never>?

        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            guard frame is TestFrame else { return .pass }
            await withCheckedContinuation { c in
                continuation = c
                let gate = parked
                Task { await gate.signal() }
            }
            await push(TestFrame(id: 999))
            pushed = true
            return .consumed
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    // MARK: - Helpers

    /// Poll until a condition holds, or give up.
    @discardableResult
    static func waitUntil(
        _ seconds: TimeInterval = 5,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return await condition()
    }

    /// Raise an interruption at `node`.
    static func interrupt(_ node: ProcessorNode, reason: InterruptionReason = .bargeIn) async {
        await node.receiveSystem(StartInterruptionFrame(reason: reason), epoch: node.epoch + 1)
    }

    static func waitOpen(_ gate: Gate) async {
        await waitUntil { await gate.isOpen }
    }

    /// Give anything that should NOT happen a fair chance to happen.
    static func settle() async {
        try? await Task.sleep(nanoseconds: 60_000_000)
    }

    // MARK: - Ordering, one at a time

    @Test("100 frames pushed arrive in order, and never two at once")
    func framesArriveInOrderOneAtATime() async {
        let processor = RecordingProcessor()
        let node = Self.makeNode(processor)
        await node.start()

        // In two bursts, because the queue is 64 deep BY DESIGN: a 100-frame burst with no consumer progress
        // would legitimately drop the oldest 36, which is the overload test's subject, not this one's.
        for id in 1...50 { await node.receiveAtHead(TestFrame(id: id)) }
        await Self.waitUntil { await processor.seen.count == 50 }
        for id in 51...100 { await node.receiveAtHead(TestFrame(id: id)) }

        await Self.waitUntil { await processor.seen.count == 100 }
        #expect(await node.droppedFrameCount == 0)
        #expect(await processor.seen == Array(1...100))
        // Ordering comes from the serialised `yield` in `receive` and the single consumer — NOT from actor
        // isolation, which serialises but does not order (research B4's counter-case).
        #expect(await processor.maxConcurrent == 1)
    }

    @Test("nothing is dequeued while process is suspended")
    func nothingIsDequeuedWhileProcessIsSuspended() async {
        let processor = BlockingProcessor(parkOn: 1)
        let node = Self.makeNode(processor)
        await node.start()

        for id in 1...5 { await node.receiveAtHead(TestFrame(id: id)) }
        await Self.waitOpen(processor.parked)
        await Self.settle()

        #expect(await processor.seen == [1])
        #expect(await processor.completed.isEmpty)

        await processor.release()
        await Self.waitUntil { await processor.completed.count == 5 }
        #expect(await processor.seen == [1, 2, 3, 4, 5])
    }

    // MARK: - The epoch

    @Test("a frame at epoch N-1 arriving at a node at epoch N is dropped")
    func staleFrameIsDroppedAtReceive() async {
        let processor = RecordingProcessor()
        let node = Self.makeNode(processor)
        await node.start()

        await Self.interrupt(node)
        #expect(await node.epoch == 1)

        await node.receive(Envelope(frame: TestFrame(id: 99), epoch: 0, direction: .downstream))
        await node.receive(Envelope(frame: TestFrame(id: 7), epoch: 1, direction: .downstream))

        await Self.waitUntil { await processor.seen.count == 1 }
        await Self.settle()
        #expect(await processor.seen == [7])
    }

    @Test("zero frames from the old epoch are delivered after an interruption")
    func noStaleFrameSurvivesAnInterruption() async {
        let processor = BlockingProcessor(parkOn: 1)
        let node = Self.makeNode(processor)
        let tail = RecordingProcessor()
        let tailNode = Self.makeNode(tail)
        await node.setNext(tailNode)
        await tailNode.start()
        await node.start()

        for id in 1...10 { await node.receiveAtHead(TestFrame(id: id)) }
        await Self.waitOpen(processor.parked)

        await Self.interrupt(node)
        await processor.release()
        await Self.settle()

        #expect(await processor.seen == [1])
        #expect(await processor.cancelledWhileParked == true)
        // The parked delivery's own output is stamped with ITS epoch, so even the frame that was in flight
        // cannot launder itself into the new turn.
        #expect(await tail.seen.isEmpty)
    }

    /// The mirror, and the one that is easy to break while fixing the above: a frame accepted at epoch N must
    /// survive the flush that carried the node to epoch N.
    @Test("a frame accepted at the new epoch survives the flush that created it")
    func freshFrameSurvivesTheFlush() async {
        let processor = BlockingProcessor(parkOn: 1)
        let node = Self.makeNode(processor)
        await node.start()

        for id in 1...10 { await node.receiveAtHead(TestFrame(id: id)) }
        await Self.waitOpen(processor.parked)

        await Self.interrupt(node)
        #expect(await node.epoch == 1)

        for id in [101, 102, 103] { await node.receiveAtHead(TestFrame(id: id)) }
        await processor.release()

        await Self.waitUntil { await processor.seen.count == 4 }
        await Self.settle()
        #expect(await processor.seen == [1, 101, 102, 103])
    }

    /// A `>=` guard admits a frame stamped with an epoch the node has not reached yet — it takes a slot in a
    /// 64-deep queue and is then destroyed by the flush that brings the node up to that epoch, so the work is
    /// accepted and silently eaten.
    @Test("a frame from an epoch the node has not reached is refused at the door")
    func futureEpochFrameIsRefusedAtTheDoor() async {
        let processor = BlockingProcessor(parkOn: 1)
        let node = Self.makeNode(processor)
        await node.start()

        await node.receiveAtHead(TestFrame(id: 1))
        await Self.waitOpen(processor.parked)

        // A whole queue's worth from a turn this node has not been told about.
        for id in 200..<300 {
            await node.receive(Envelope(frame: TestFrame(id: id), epoch: 1, direction: .downstream))
        }
        // Nothing was admitted, so nothing was evicted either: the queue is still empty and available for
        // this node's own epoch.
        #expect(await node.droppedFrameCount == 0)

        await node.receiveAtHead(TestFrame(id: 2))
        await processor.release()

        await Self.waitUntil { await processor.seen.count == 2 }
        await Self.settle()
        #expect(await processor.seen == [1, 2])
    }

    /// The epoch is checked TWICE — at `receive` and again at dequeue — because a frame can be admitted while
    /// fresh and go stale while it waits.
    @Test("a delivery already past the cancellation check is dropped if the epoch moved")
    func deliveryIsRecheckedAtDequeue() async {
        let processor = RecordingProcessor()
        let node = Self.makeNode(processor)
        let inFlight = Envelope(frame: TestFrame(id: 1), epoch: 0, direction: .downstream)
        await node.start()

        await Self.interrupt(node)
        await node.deliver(inFlight)

        #expect(await processor.seen.isEmpty)
    }

    // MARK: - Teardown

    @Test("StopFrame while parked ends the consumer, and a later receive is a no-op")
    func stopFrameIsTerminal() async {
        let processor = BlockingProcessor(parkOn: 1)
        let node = Self.makeNode(processor)
        let tail = RecordingProcessor()
        let tailNode = Self.makeNode(tail)
        await node.setNext(tailNode)
        await tailNode.start()
        await node.start()

        for id in 1...3 { await node.receiveAtHead(TestFrame(id: id)) }
        await Self.waitOpen(processor.parked)

        await node.receiveSystem(StopFrame(), epoch: 0)
        await processor.release()
        // (It does — that variant was run.)
        await Self.waitUntil { await node.isConsuming == false }

        #expect(await node.isStopped)
        #expect(await node.isConsuming == false)
        // Terminal means terminal: the consumer is not restarted, so nothing queued after teardown can ever
        // be delivered.
        await node.receiveAtHead(TestFrame(id: 4))
        await Self.settle()
        #expect(await processor.seen == [1])
        #expect(await tailNode.isStopped)
        #expect(await processor.interruptions == 0)
    }

    // MARK: - Interruption order

    @Test("interruption order is cancel, flush, forward, interrupted(push:)")
    func interruptionOrderIsCancelFlushForwardReset() async {
        let log = EventLog()
        let head = BlockingProcessor(parkOn: 1, name: "A", log: log)
        let headNode = Self.makeNode(head)
        let tail = RecordingProcessor(name: "B", log: log)
        let tailNode = Self.makeNode(tail)
        await headNode.setNext(tailNode)
        await tailNode.setPrevious(headNode)
        await tailNode.start()
        await headNode.start()

        for id in 1...6 { await headNode.receiveAtHead(TestFrame(id: id)) }
        await Self.waitOpen(head.parked)

        await Self.interrupt(headNode)
        await head.release()
        await Self.settle()

        // cancel: the parked delivery observed cancellation when it resumed.
        #expect(await head.cancelledWhileParked == true)
        // flush: nothing that was queued behind the parked frame ever ran.
        #expect(await head.seen == [1])
        // interrupted(push:) then forward: this node resets before the frame reaches the next one, so the
        // reset cannot race the new turn.
        #expect(await log.events == ["A.process(1)", "B.interrupted", "A.interrupted"])
        #expect(await tail.interruptions == 1)
    }

    // MARK: - Pass-through and direction

    @Test("a processor that handles nothing forwards everything")
    func passThroughIsTheDefault() async {
        let head = RecordingProcessor(consumes: false)
        let headNode = Self.makeNode(head)
        let tail = RecordingProcessor()
        let tailNode = Self.makeNode(tail)
        await headNode.setNext(tailNode)
        await tailNode.start()
        await headNode.start()

        for id in 1...5 { await headNode.receiveAtHead(TestFrame(id: id)) }
        await headNode.receiveAtHead(TranscriptionFrame(text: "hello"))

        await Self.waitUntil { await tail.seenTypes.count == 6 }
        #expect(await tail.seen == [1, 2, 3, 4, 5])
        #expect(await tail.seenTypes.last == "TranscriptionFrame")
    }

    @Test("an upstream push reaches previous, not next")
    func upstreamPushReachesPrevious() async {
        let previous = RecordingProcessor()
        let previousNode = Self.makeNode(previous)
        let node = Self.makeNode(EmittingProcessor(direction: .upstream))
        let next = RecordingProcessor()
        let nextNode = Self.makeNode(next)

        await node.setPrevious(previousNode)
        await node.setNext(nextNode)
        await previousNode.start()
        await nextNode.start()
        await node.start()

        await node.receiveAtHead(TestFrame(id: 5))

        await Self.waitUntil { await previous.seen.count == 1 }
        await Self.settle()
        #expect(await previous.seen == [1_005])
        #expect(await next.seen.isEmpty)
    }


    // MARK: - The chain

    /// The other half is that the chain still carries data, and it is the half every multi-node test was missing.
    @Test("a chain still carries data after an interruption")
    func chainStillCarriesDataAfterAnInterruption() async {
        let c = RecordingProcessor(name: "C")
        let (pipeline, nodes) = await Self.chain([
            RecordingProcessor(consumes: false, name: "A"),
            RecordingProcessor(consumes: false, name: "B"),
            c,
        ])

        await nodes[0].receiveAtHead(TestFrame(id: 1))
        await Self.waitUntil { await c.seen.count == 1 }

        await pipeline.interrupt()

        await nodes[0].receiveAtHead(TestFrame(id: 2))
        await Self.waitUntil { await c.seen.count == 2 }
        #expect(await c.seen == [1, 2])

        // The epoch is a value, so every node holds the same number — not one more than its predecessor.
        #expect(await Self.epochs(nodes) == [1, 1, 1])
    }

    @Test("what interrupted(push:) emits reaches the next node")
    func interruptedEmissionReachesTheNextNode() async {
        let head = RecordingProcessor(name: "A", emitOnInterrupted: TestFrame(id: 777))
        let headNode = Self.makeNode(head)
        let tail = RecordingProcessor(name: "B")
        let tailNode = Self.makeNode(tail)
        await headNode.setNext(tailNode)
        await tailNode.start()
        await headNode.start()

        await Self.interrupt(headNode)

        await Self.waitUntil { await tail.seen.count == 1 }
        #expect(await tail.seen == [777])
    }

    /// Two interruptions racing left epochs skewed by two, two `interrupted` calls open on one processor at
    /// once, and the system frames arriving downstream in reverse order.
    @Test("two interruptions racing leave one epoch and one open reset")
    func concurrentInterruptionsAreSerialised() async {
        let log = EventLog()
        let head = RecordingProcessor(consumes: false, name: "A", log: log, interruptedYields: 20)
        let tail = RecordingProcessor(name: "B", log: log)
        let (pipeline, nodes) = await Self.chain([head, tail])

        // Concurrent, because sequential `await`s cannot expose re-entrancy.
        async let first: Void = pipeline.interrupt()
        async let second: Void = pipeline.interrupt()
        _ = await (first, second)

        let events = await log.events.filter { $0.hasPrefix("A.interrupted-") }
        // No second reset opens while the first is still running.
        #expect(events == ["A.interrupted-begin", "A.interrupted-end",
                            "A.interrupted-begin", "A.interrupted-end"])
        // Deterministic, because the pipeline mints inside its own isolation. The previous helper read
        // `node.epoch + 1` at the call site and both racers minted 1 — a 1-in-40 flake on the serialisation
        // test itself.
        #expect(await Self.epochs(nodes) == [2, 2])
        #expect(await head.interruptions == 2)
        #expect(await tail.interruptions == 2)

        await nodes[0].receiveAtHead(TestFrame(id: 9))
        await Self.waitUntil { await tail.seen.count == 1 }
        #expect(await tail.seen == [9])
    }

    /// That is Q9's Critical, pre-built.
    @Test("the reset cannot race the new turn's frames")
    func resetDoesNotRaceTheNewTurn() async {
        let log = EventLog()
        let processor = RecordingProcessor(name: "A", log: log, interruptedYields: 50)
        let node = Self.makeNode(processor)
        await node.start()

        async let interruption: Void = Self.interrupt(node)
        await Self.waitOpen(processor.interruptedBegan)
        // Frames of the NEW turn, arriving while the reset is still yielding.
        for id in 1...3 { await node.receiveAtHead(TestFrame(id: id)) }
        await interruption

        await Self.waitUntil { await processor.seen.count == 3 }
        let events = await log.events
        let resetEnd = events.firstIndex(of: "A.interrupted-end")
        let firstProcess = events.firstIndex(of: "A.process(1)")
        #expect(resetEnd != nil)
        #expect(firstProcess != nil)
        if let resetEnd, let firstProcess { #expect(resetEnd < firstProcess) }
        #expect(await processor.seen == [1, 2, 3])
    }

    /// Without this, invariant I5 is unsatisfiable — `MicrophoneSource` is never told to close the mic and
    /// `SpeakerSink` is never told to stop the queue, so a stop mid-reply leaves the agent talking — and
    /// `TraceProcessor`, specified as consuming everything, sees three of the four system frames never.
    @Test("a processor observes StartFrame, ErrorFrame and StopFrame")
    func processorObservesSystemFrames() async {
        let processor = RecordingProcessor(consumes: false)
        let node = Self.makeNode(processor)
        await node.start()

        await node.receiveSystem(StartFrame(), epoch: 0)
        await node.receiveSystem(ErrorFrame(message: "asr", fatal: false), epoch: 0)
        await node.receiveSystem(StopFrame(), epoch: 0)

        #expect(await processor.seenTypes == ["StartFrame", "ErrorFrame", "StopFrame"])
        // The interruption callback is NOT the same channel: it fires only for `StartInterruptionFrame`.
        #expect(await processor.interruptions == 0)
    }

    /// Only an interruption and a stop disturb the queue; a fatal error becomes a `StopFrame` at the
    /// `Pipeline` (Q3), and that is what flushes.
    @Test("an ErrorFrame does not destroy queued work")
    func errorFrameDoesNotFlush() async {
        let processor = BlockingProcessor(parkOn: 1)
        let node = Self.makeNode(processor)
        await node.start()

        for id in 1...4 { await node.receiveAtHead(TestFrame(id: id)) }
        await Self.waitOpen(processor.parked)

        await node.receiveSystem(ErrorFrame(message: "one bad utterance", fatal: false), epoch: 0)
        await processor.release()

        await Self.waitUntil { await processor.completed.count == 4 }
        #expect(await processor.seen == [1, 2, 3, 4])
        #expect(await node.epoch == 0)
    }

    /// That is the normal case, not an edge one.
    @Test("a mid-chain raise leaves every one of five nodes on the same epoch")
    func midChainRaiseKeepsTheChainInAgreement() async {
        let tail = RecordingProcessor(name: "E")
        let processors: [any FrameProcessor] = [
            RecordingProcessor(consumes: false, name: "A"),
            RecordingProcessor(consumes: false, name: "B"),
            RaisingProcessor(),                                  // index 2, mid-chain
            RecordingProcessor(consumes: false, name: "D"),
            tail,
        ]
        let (pipeline, nodes) = await Self.chain(processors)

        await nodes[0].receiveAtHead(TestFrame(id: 1))
        await Self.waitUntil { await pipeline.raised.count == 1 }
        await Self.waitUntil { await Self.epochs(nodes) == [1, 1, 1, 1, 1] }

        #expect(await pipeline.raised == ["StartInterruptionFrame"])
        #expect(await Self.epochs(nodes) == [1, 1, 1, 1, 1])

        // This is the other half.
        await nodes[0].receiveAtHead(TestFrame(id: 2))
        await Self.waitUntil { await tail.seen.count == 1 }
        #expect(await tail.seen == [2])
    }

    /// Head reinjection heals a split chain by handing every node the raiser's number — a number necessarily
    /// LOWER than whatever a run-ahead node holds — and `max` discards precisely that frame.
    @Test("head reinjection heals a chain that has diverged")
    func headReinjectionHealsADivergedChain() async {
        let tail = RecordingProcessor(name: "E")
        let processors: [any FrameProcessor] = [
            RecordingProcessor(consumes: false, name: "A"),
            RecordingProcessor(consumes: false, name: "B"),
            RecordingProcessor(consumes: false, name: "C"),
            RecordingProcessor(consumes: false, name: "D"),
            tail,
        ]
        let (pipeline, nodes) = await Self.chain(processors)

        // Force a divergence — however a chain comes to disagree, one head reinjection must end it.
        await nodes[2].receiveSystem(StartInterruptionFrame(reason: .bargeIn), epoch: 9)
        #expect(await Self.epochs(nodes) == [0, 0, 9, 9, 9])

        await pipeline.interrupt()

        #expect(await Self.epochs(nodes) == [1, 1, 1, 1, 1])
        await nodes[0].receiveAtHead(TestFrame(id: 5))
        await Self.waitUntil { await tail.seen.count == 1 }
        #expect(await tail.seen == [5])
    }

    /// Hard hang, no timeout, process killed at the deadline. `interrupted` takes a `Push` precisely so it
    /// can emit, so "processors must not do that" is not an available answer.
    @Test("a system frame raised from interrupted(push:) does not deadlock")
    func raiseFromInterruptedDoesNotDeadlock() async {
        let head = RaiseOnInterruptProcessor()
        let tail = RecordingProcessor(name: "B")
        let (pipeline, nodes) = await Self.chain([head, tail])

        let finished = await Self.finishes(within: Self.deadlockBudget) { await pipeline.interrupt() }
        #expect(finished)

        // The raise was dispatched, not swallowed: it came back as a second interruption through the head.
        // `raised` is appended when the pipeline ACCEPTS the frame, before it has traversed anything, so
        // waiting on it and then reading epochs is a race — one that flaked in a full-suite run.
        await Self.waitUntil { await Self.epochs(nodes) == [2, 2] }
        #expect(await pipeline.raised.count == 2)
        #expect(await Self.epochs(nodes) == [2, 2])

        await nodes[0].receiveAtHead(TestFrame(id: 1))
        await Self.waitUntil { await tail.seen.count == 1 }
        #expect(await tail.seen == [1])
    }

    /// The raise now leaves the chain entirely rather than hopping to a neighbour, and system frames travel
    /// one direction only.
    @Test("a downstream raise during an upstream node's system handling does not deadlock")
    func downstreamRaiseDuringUpstreamHandlingDoesNotDeadlock() async {
        let head = RecordingProcessor(consumes: false, name: "A", interruptedYields: 30)
        let tail = RaiseOnInterruptProcessor()
        let (pipeline, nodes) = await Self.chain([head, tail])

        let finished = await Self.finishes(within: Self.deadlockBudget) { await pipeline.interrupt() }
        #expect(finished)
        await Self.waitUntil { await Self.epochs(nodes) == [2, 2] }
        #expect(await pipeline.raised.count == 2)
        #expect(await Self.epochs(nodes) == [2, 2])
    }

    @Test("no two system frames are ever handled at once")
    func systemHandlingIsOneAtATime() async {
        let head = RecordingProcessor(consumes: false, name: "A", interruptedYields: 30)
        let tail = RecordingProcessor(name: "B", interruptedYields: 30)
        let (pipeline, nodes) = await Self.chain([head, tail])

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 { group.addTask { await pipeline.interrupt() } }
        }

        for node in nodes { #expect(await node.maxOpenSystemHandlers == 1) }
        #expect(await Self.epochs(nodes) == [6, 6])
        #expect(await head.interruptions == 6)
        #expect(await tail.interruptions == 6)
    }

    /// The window is: the holder clears the latch, resumes a waiter, and the waiter does not re-check — so a
    /// system frame arriving between those two points runs alongside it.
    @Test("a system frame arriving as the baton changes hands does not overlap")
    func batonIsHandedOverNotReleased() async {
        let permits = Permits()
        let processor = RecordingProcessor(consumes: false, name: "A", permits: permits)
        let (pipeline, nodes) = await Self.chain([processor, RecordingProcessor(name: "B")])

        async let first: Void = pipeline.interrupt()
        await Self.waitUntil { await processor.interruptedBegins == 1 }
        async let second: Void = pipeline.interrupt()            // becomes a waiter
        await Self.settle()

        // Let ONLY the holder finish.
        await permits.grant()
        await Self.waitUntil { await processor.interruptedBegins == 2 }

        // Exactly the window: released-and-resumed, but not yet finished.
        async let third: Void = pipeline.interrupt()
        await Self.settle()
        #expect(await nodes[0].maxOpenSystemHandlers == 1)

        await permits.grant(4)
        _ = await (first, second, third)
        await Self.waitUntil { await processor.interruptedBegins == 3 }

        for node in nodes { #expect(await node.maxOpenSystemHandlers == 1) }
        #expect(await Self.epochs(nodes) == [3, 3])
    }

    // MARK: - Teardown

    /// A processor that raises while handling `StopFrame` had its frame deferred under the baton and then
    /// dispatched into the owner AFTER the chain was stopped.
    @Test("a raise from inside StopFrame handling never reaches the owner")
    func aRaiseDuringTeardownIsNotDispatched() async {
        let (pipeline, nodes) = await Self.chain([RaiseOnStopProcessor(), RecordingProcessor()])

        await pipeline.send(StopFrame())
        await Self.quiesce(nodes)
        await Self.settle()

        #expect(await nodes[0].isStopped)
        #expect(await pipeline.raised == ["StopFrame"])
    }

    /// The interruption's deferred `StartInterruptionFrame` was dispatched *after* the `StopFrame` — `await
    /// pipeline.interrupt` had long returned and the frame was in flight in a task nobody held.
    @Test("a raise still queued when stop() lands is dropped, not delivered")
    func aRaiseQueuedAtStopIsDropped() async {
        let hold = Permits()
        let (pipeline, nodes) = await Self.chain(
            [RecordingProcessor(consumes: false, name: "A"),
             RaiseTwiceOnInterruptProcessor(),
             RecordingProcessor(name: "C")],
            holdingRaises: hold
        )

        // Both raises are deferred under one baton hold.
        await pipeline.interrupt()
        await Self.waitUntil { await pipeline.raised.count == 1 }

        await pipeline.send(StopFrame())    // teardown overtakes the queued one
        await hold.grant(4)
        await Self.quiesce(nodes)
        await Self.settle()

        // "second" never left the node.
        #expect(await pipeline.raised == ["StartInterruptionFrame", "StopFrame", "ErrorFrame(first)"])
        #expect(await nodes[0].isStopped)
    }

    /// `quiesce` is what Q3's `Pipeline.stop` awaits on every node after the `StopFrame` has traversed.
    @Test("quiesce() joins a raise that is still in flight")
    func quiesceJoinsTheRaiseDrain() async {
        let hold = Permits()
        let (pipeline, nodes) = await Self.chain(
            [RecordingProcessor(consumes: false, name: "A"), RaiseOnInterruptProcessor()],
            holdingRaises: hold
        )

        await pipeline.interrupt()
        await hold.grant(4)
        // No polling: if `quiesce` does not actually join the drain, the raise has not been dispatched by the
        // time it returns.
        await Self.quiesce(nodes)

        #expect(await pipeline.raised == ["StartInterruptionFrame", "StartInterruptionFrame"])
        #expect(await Self.epochs(nodes) == [2, 2])
    }

    /// Reading `self.epoch` at push time is defect class #1 from §1 of the plan — state read after a
    /// suspension — and it survived every earlier mutation because no test had a processor that parked inside
    /// `process` and then pushed.
    @Test("a late push from a resumed processor is refused downstream")
    func aLatePushFromAResumedProcessorIsRefused() async {
        let head = LatePushingProcessor()
        let tail = RecordingProcessor(name: "B")
        let (pipeline, nodes) = await Self.chain([head, tail])

        await nodes[0].receiveAtHead(TestFrame(id: 1))
        await Self.waitOpen(head.parked)

        await pipeline.interrupt()
        await head.release()
        await Self.settle()

        // The push happened — the processor really did emit after resuming.
        #expect(await head.pushed)
        // And the new turn never saw it.
        #expect(await tail.seen.isEmpty)
    }

    /// The epoch check is structural only because `receive(_ envelope:)` is the sole entry point and a
    /// processor cannot reach it with a number of its own choosing.
    @Test("a processor cannot forge a fresh epoch for stale work")
    func aProcessorCannotForgeAFreshEpoch() async {
        let head = RaisingProcessor(raise: nil, emit: TestFrame(id: 42))
        let headNode = Self.makeNode(head)
        let tail = RecordingProcessor()
        let tailNode = Self.makeNode(tail)
        await headNode.setNext(tailNode)
        await tailNode.start()
        await headNode.start()

        // A delivery from epoch 0 that is still in flight when the node moves on.
        await headNode.deliver(Envelope(frame: TestFrame(id: 1), epoch: 0, direction: .downstream))
        await Self.waitUntil { await tail.seen.count == 1 }
        #expect(await tail.seen == [42])

        await Self.interrupt(headNode)
        await headNode.deliver(Envelope(frame: TestFrame(id: 1), epoch: 0, direction: .downstream))
        await Self.settle()
        #expect(await tail.seen == [42])   // nothing new: the stale delivery never ran
    }

    @Test("droppedFrameCount is per turn")
    func droppedFrameCountIsPerTurn() async {
        let processor = BlockingProcessor(parkOn: 0)
        let node = Self.makeNode(processor)
        await node.start()

        await node.receiveAtHead(DroppableTestFrame(id: 0))
        await Self.waitOpen(processor.parked)
        for id in 1...100 { await node.receiveAtHead(DroppableTestFrame(id: id)) }
        // Counted at DEQUEUE now (see `ProcessorNode.bufferCapacity`), so the node has to be let go before
        // the number exists.
        await processor.release()
        await Self.waitUntil {
            await node.droppedFrameCount == 100 - ProcessorNode.bufferCapacity
        }
        #expect(await node.droppedFrameCount == 100 - ProcessorNode.bufferCapacity)

        await Self.interrupt(node)
        #expect(await node.droppedFrameCount == 0)
    }

    // MARK: - Overload

    /// Overload discards the OLDEST audio — correct for a speech buffer, where the useful audio under
    /// overload is the recent audio.
    @Test("overload discards the oldest droppable frames")
    func overloadDropsTheOldest() async {
        let processor = BlockingProcessor(parkOn: 0)
        let node = Self.makeNode(processor)
        await node.start()

        await node.receiveAtHead(DroppableTestFrame(id: 0))
        await Self.waitOpen(processor.parked)

        for id in 1...100 { await node.receiveAtHead(DroppableTestFrame(id: id)) }

        await processor.release()
        await Self.waitUntil { await processor.seen.count == 1 + ProcessorNode.bufferCapacity }
        #expect(await processor.seen == [0] + Array(37...100))
        #expect(await node.droppedFrameCount == 100 - ProcessorNode.bufferCapacity)
    }

    /// The same overload, with a frame a turn depends on sitting at the oldest end of it: the model streamed
    /// for six seconds, the microphone filled this queue behind it, and `LLMResponseEndFrame` — pushed BEFORE
    /// that backlog drained — was the first thing the buffer threw away.
    @Test("a frame a turn depends on is never discarded under overload")
    func overloadNeverDropsATurnsOwnFrames() async {
        let processor = BlockingProcessor(parkOn: 0)
        let node = Self.makeNode(processor)
        await node.start()

        await node.receiveAtHead(DroppableTestFrame(id: 0))
        await Self.waitOpen(processor.parked)

        // The turn's own frame first, then the backlog on top of it.
        await node.receiveAtHead(TestFrame(id: 999))
        for id in 1...200 { await node.receiveAtHead(DroppableTestFrame(id: id)) }

        await processor.release()
        #expect(await Self.waitUntil { await processor.seen.contains(999) })
    }
}
