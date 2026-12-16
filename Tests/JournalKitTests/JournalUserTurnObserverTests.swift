import Foundation
import Synchronization
import Testing
import Base
@testable import JournalKit

struct JournalUserTurnObserverTests {
    @Test("every person's turn on a board reaches the observer, however it was written; other turns do not")
    func userTurnsAreObserved() throws {
        let journal = try Journal.inMemory()
        let seen = Mutex<[UUID]>([])
        journal.observeUserTurns { id in seen.withLock { $0.append(id) } }
        let board = UUID()
        let scope = ConversationScope.board(id: board, sessionID: "s")

        try journal.recordTurn(scope, speaker: .user, text: "typed or pasted")
        try journal.recordSpokenUserTurn(scope, id: UUID(), text: "spoken")
        try journal.recordTurn(scope, speaker: .canvas, text: "a reply")
        try journal.recordTurn(scope, speaker: .agent, text: "an imported agent line")
        try journal.recordTurn(.session(id: "bare"), speaker: .user, text: "no board")

        #expect(seen.withLock { $0 } == [board, board])
    }
}
