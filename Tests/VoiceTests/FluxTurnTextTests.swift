import Foundation
import Testing
@testable import Base
@testable import PerceiveCore

/// The turn rules the Mac and the web share.
@Suite("Flux turns: one tracker for Mac and web")
struct FluxTurnTextTests {

    @Test("a new socket forgets the old socket's sealed turns")
    func newSocketForgetsSeals() {
        var turns = FluxTurnText()
        turns.apply(turn: 0, event: .endOfTurn, text: "what is this repo")
        #expect(turns.commitConfirmed() == [0])
        turns.apply(turn: 1, event: .startOfTurn, text: "and the cache")
        turns.reset()
        #expect(turns.apply(turn: 0, event: nil, text: "late revision") == .sealed)

        turns.adoptNewConnection()
        #expect(turns.apply(turn: 0, event: .startOfTurn, text: "explain the architecture") == .open)
        #expect(turns.apply(turn: 0, event: .endOfTurn, text: "explain the architecture")
                == .ended(piece: "explain the architecture"))
        #expect(turns.apply(turn: 1, event: nil, text: "please") == .open)
        #expect(turns.currentText == "explain the architecture please")
    }

    @Test("words still open on the old socket are kept as heard")
    func openWordsSurviveTheSwitch() {
        var turns = FluxTurnText()
        turns.apply(turn: 3, event: nil, text: "show me the")
        #expect(turns.adoptNewConnection() == "show me the")
        turns.apply(turn: 0, event: .endOfTurn, text: "handshake")
        #expect(turns.currentText == "show me the handshake")
    }

    @Test("the web transcriber drops nothing after the page reconnects")
    func hostTranscriberAfterReconnect() async throws {
        let host = HostTranscriber()
        await host.apply(turn: 0, event: .endOfTurn, text: "first question")
        #expect(try await host.confirmTranscript() == "first question")
        await host.apply(turn: 1, event: .endOfTurn, text: "second question")
        #expect(try await host.confirmTranscript() == "second question")

        await host.connectionOpened()
        await host.apply(turn: 0, event: .endOfTurn, text: "can you explain the architecture")
        #expect(try await host.confirmTranscript() == "can you explain the architecture")
    }

    @Test("the web transcriber calls an eager end of turn speculative, and a real one not")
    func hostTranscriberSpeculativeEnd() async throws {
        let host = HostTranscriber()
        await host.apply(turn: 0, event: .startOfTurn, text: "what is a heap")
        await host.apply(turn: 0, event: .eagerEndOfTurn, text: "what is a heap")
        #expect(await host.providerEndedTurn())
        #expect(await host.turnEndIsSpeculative())
        #expect(try await host.confirmTranscript() == "what is a heap")
        await host.apply(turn: 1, event: .endOfTurn, text: "and how does it work")
        #expect(await host.providerEndedTurn())
        #expect(await !host.turnEndIsSpeculative())
    }
}
