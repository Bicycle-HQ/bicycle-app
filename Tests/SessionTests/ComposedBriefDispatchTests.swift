import Foundation
import Testing
@testable import Work
@testable import TestSupport

// A dispatch that carries a composed brief: the agent gets the composer's
// text, the Activity row and the run's title keep the person's words.

private final class BriefRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _briefs: [String] = []
    var briefs: [String] { lock.lock(); defer { lock.unlock() }; return _briefs }
    var closure: LookupCoordinator.Runner {
        { [self] request, _, _, _, _, _ in
            lock.lock(); _briefs.append(request.brief); lock.unlock()
            return .failure(.launchFailed("recorded"))
        }
    }
}

@MainActor
@Suite("SessionManager — composed dispatch brief")
struct ComposedBriefDispatchTests {

    private func session(id: String, cwd: String = "/tmp") -> AgentSession {
        let json = """
        [{"pid":123,"cwd":"\(cwd)","kind":"interactive","sessionId":"\(id)","name":"scooter","status":"idle"}]
        """
        return try! JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }

    @Test("the agent gets the composed brief; the row and the run show the person's words")
    func composedBriefBehindThePersonsWords() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-composed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let recorder = BriefRecorder()
        let manager = SessionManager(boardStore: BoardStore(directory: dir),
                                     lookups: LookupCoordinator(runner: recorder.closure))
        let composed = "Task: find why the photos upload test fails on CI.\n\nPerson's words: \u{201C}look into that\u{201D}"
        let run = manager.lookUp("look into that", verb: .claude, from: session(id: "main-1", cwd: "/repo"), agentBrief: composed)
        #expect(run.brief == "look into that")
        #expect(manager.log.first?.title.hasSuffix("look into that") == true, "\(manager.log.first?.title ?? "")")
        let deadline = Date().addingTimeInterval(5)
        while recorder.briefs.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        // Owner's ruling, 2026-11-25: the deck line is in the agent's
        // standing instructions, not in a brief that is not about a deck, so
        // the agent gets the composed brief as it is and "Person's words" is
        // its last line.
        #expect(recorder.briefs.count == 1)
        #expect(recorder.briefs.first == composed)
        #expect(recorder.briefs.first?.contains("slide decks") == false)
        #expect(recorder.briefs.first?.split(separator: "\n").last?.hasPrefix("Person's words:") == true)
    }
}
