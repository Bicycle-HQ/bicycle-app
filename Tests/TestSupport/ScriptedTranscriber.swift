import Foundation
import Base
import PerceiveCore

/// A transcriber whose partial and confirmed text a test sets, with no model behind it.
/// With `awaitsFinals`, a confirm waits for the next `hear(final:)`, as a streaming recogniser's does.
public actor ScriptedTranscriber: StreamingTranscribing {
    private var partial: String
    private var confirmed: String
    private let awaitsFinals: Bool
    private var finals: [String] = []
    private var waiter: CheckedContinuation<String, Never>?
    private var endedByProvider = false

    public init(partial: String = "", confirmed: String = "", awaitsFinals: Bool = false) {
        self.partial = partial
        self.confirmed = confirmed
        self.awaitsFinals = awaitsFinals
    }

    public func hear(partial text: String) { partial = text }

    /// The turn's words are sealed, so the next partial starts empty.
    public func hear(final text: String) {
        partial = ""
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: text)
        } else {
            finals.append(text)
        }
    }

    /// The recogniser's own end of turn, read once.
    public func endTurn() { endedByProvider = true }

    public func append(_ audio: CapturedAudio) async throws {}
    public func volatileTranscript() async -> String { partial }

    public func confirmTranscript() async throws -> String {
        guard awaitsFinals else { return confirmed }
        if !finals.isEmpty { return finals.removeFirst() }
        return await withCheckedContinuation { waiter = $0 }
    }

    public func finalizeTurn(operationID: UUID, silence: TimeInterval?) async -> Bool { awaitsFinals }

    public func providerEndedTurn() async -> Bool {
        defer { endedByProvider = false }
        return endedByProvider
    }

    public func reset() async {
        waiter?.resume(returning: "")
        waiter = nil
    }
}
