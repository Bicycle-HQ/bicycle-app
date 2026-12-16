import Base
import RuntimeCore
import KnowledgeBase
import Foundation

/// Stateless, so the seam holds it strongly.
@MainActor
public protocol RecognitionKeywordSource {
    var generalKeywords: [String] { get }
    func boardServerNames(harness: HarnessID, cwd: String) -> [String]
    func refreshBoard(harness: HarnessID, cwd: String)
}

/// The board's keywords, then the general ones; with no board, the general ones alone.
@MainActor
public enum RecognitionKeywords {
    public static func resolve(board: Board?, harness: HarnessID?,
                                source: some RecognitionKeywordSource) -> [String] {
        guard let board, let harness else { return source.generalKeywords }
        let names = source.boardServerNames(harness: harness, cwd: board.cwd)
        source.refreshBoard(harness: harness, cwd: board.cwd)
        let found = VoiceTranscriptionVocabulary.userKeywords(
            board: board, general: source.generalKeywords, connectedServers: names)
        let included = VoiceTranscriptionVocabulary.fluxKeyterms(found).count
        if included < found.count {
            Trace.line("recognition keywords: Flux budget includes \(included)/\(found.count) prioritized terms")
        }
        return found
    }
}
