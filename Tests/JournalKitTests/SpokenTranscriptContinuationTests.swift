import Foundation
import Testing
import Base
import CanvasAssembly
@testable import JournalKit

@Suite("Spoken transcript continuation")
struct SpokenTranscriptContinuationTests {
    @Test("continued speech rewrites one visible message and survives resuming")
    func oneRow() async throws {
        let journal = try Journal.inMemory()
        let scope = ConversationScope.board(id: UUID(), sessionID: "voice")
        let store = ConversationResume(summary: nil, turns: []).history(ledger: journal, scope: scope)
        await store.appendSpokenUser("When I paste")
        let originalID = try journal.transcript(scope).first?.id
        await store.finishSpokenReply(playedSeconds: 1.9, interrupted: true)
        await store.appendAssistant("When you… [interrupted]")
        await store.appendSpokenUser("an image")
        await store.finishSpokenReply(playedSeconds: 0, interrupted: true)
        await store.appendSpokenUser("from the clipboard")
        let users = try journal.transcript(scope).filter {
            if case .turn(.user, _) = $0.kind { return true }
            return false
        }
        #expect(users.count == 1)
        #expect(users.first?.id == originalID)
        #expect(users.first?.kind == .turn(speaker: .user, text: "When I paste an image from the clipboard"))
        #expect(try journal.recentTurns(scope, count: 1).last?.text == "When you… [interrupted]")
        #expect(ConversationResume.read(ledger: journal, scope: scope).turns.filter { $0.role == .user }.map(\.text)
                == ["When I paste an image from the clipboard"])
    }
}
