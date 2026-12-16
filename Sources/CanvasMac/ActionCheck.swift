#if DEBUG
import Base
import Decide
import Foundation
import RuntimeCore

/// `CanvasMac action-check <cases.json> [answers.json]` (debug builds only). Exit 0 when every case's top action is the expected one.
enum ActionCheck {
    struct Case: Decodable {
        let id: String
        let q: String
        let expect: String
        let island: String?
        let history: [String]?
        let context: String?
        /// `high` or `low` against its cut; not checked when nil.
        let fidelity: String?
        let agentRun: String?

        enum CodingKeys: String, CodingKey {
            case id, q, expect, island, history, context, fidelity
            case agentRun = "agent_run"
        }
    }

    struct Cases: Decodable { let cases: [Case] }

    static func run(arguments: [String]) async -> Int32 {
        let paths = arguments.filter { !$0.hasPrefix("--") }
        guard let first = paths.first, let data = FileManager.default.contents(atPath: first),
              let cases = try? JSONDecoder().decode(Cases.self, from: data) else {
            print("usage: CanvasMac action-check <cases.json> [answers.json]")
            return 2
        }
        await MainActor.run { BicycleAccount.shared.start() }
        guard await BicycleAccount.shared.accessToken() != nil else {
            print("action-check: not signed in to Bicycle; sign in in the app, then run again")
            return 2
        }
        var saved: [String: Any] = [:]
        var right = 0
        for item in cases.cases {
            var board = Decide.BoardState()
            if let island = item.island {
                board.places = [Decide.BoardState.Place(key: island, address: Address(surface: island),
                                                        label: "Answer island in view", kind: .island,
                                                        takesAnswer: true)]
                board.islandInView = island
            }
            if let request = item.agentRun {
                board.agentRun = AgentRunSession(board: UUID(), request: request)
            }
            let messages = (item.history ?? []).map { ConversationMessage(role: .user, text: $0) }
                + [ConversationMessage(role: .user, text: item.q)]
            var input = VoiceTurnRoutingInput(utterance: item.q, messages: messages,
                                              availableContext: item.context ?? "")
            input.board = board
            let context = VoiceTurnAnswers.questionContext(for: input)
            let body: [String: Any] = ["model": SystemOneRoute.bicycleModel,
                                       "state": VoiceTurnAnswers.stamped(VoiceTurnAnswers.turnState(input), moment: .final),
                                       "questions": JevAnswers.questions(for: context)]
            guard let (answers, served) = await ask(body) else {
                print("\(item.id)  NO ANSWER  “\(item.q)”")
                continue
            }
            saved[item.id] = answers
            let jev = JevAnswers(answers: answers)
            let probabilities = jev.probabilities[JevAnswers.Key.whichAction.rawValue] ?? [:]
            let sorted = probabilities.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            let top = sorted.first?.key ?? "unanswered"
            let fidelityScore = jev.fidelity
            let fidelity = (fidelityScore ?? 0) >= Decide.Thresholds.shipped.mockupFidelityCut ? "high" : "low"
            let ok = top == item.expect && (item.fidelity == nil || item.fidelity == fidelity)
            if ok { right += 1 }
            print("\(item.id)  \(ok ? "ok  " : "MISS")  want \(item.expect)"
                  + (item.fidelity.map { " fidelity=\($0)" } ?? "")
                  + ", got \(top) fidelity=\(fidelity)  served=\(served)  “\(item.q)”")
            print("      fidelity: " + (fidelityScore.map { String(format: "%.2f", $0) } ?? "unanswered")
                  + " cut=\(Decide.Thresholds.shipped.mockupFidelityCut)")
            print("      which_action: " + sorted.filter { $0.value >= 0.005 }
                .map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: " "))
            let turn = Decide.Turn(id: UUID(), text: item.q, source: .speech)
            let plan = Decide.plan(.turn(turn, jev, moment: .final, previous: nil), board, .shipped, channels: .shipped)
            for note in plan.planNotes where note.hasPrefix("[canvas rank]") || note.contains("render_mockup") {
                print("      " + note)
            }
            print("      " + plan.traceLine)
        }
        if paths.count > 1, let data = try? JSONSerialization.data(withJSONObject: saved,
                                                                   options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: paths[1]))
        }
        print("action-check: \(right)/\(cases.cases.count) cases as expected (top action, and fidelity where named)")
        return right == cases.cases.count ? 0 : 1
    }

    private static func ask(_ body: [String: Any]) async -> ([String: Any], String)? {
        guard let url = URL(string: FastMode.systemOneURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        BicycleAuthorization.authorize(&request)
        for _ in 0..<2 {
            guard let (reply, _) = try? await URLSession.shared.data(for: request),
                  let root = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
                  let answers = root["answers"] as? [String: Any], !answers.isEmpty
            else { continue }
            let served = (root["model"] as? String) ?? (root["version"] as? String) ?? "not named"
            return (answers, served)
        }
        return nil
    }
}
#endif
