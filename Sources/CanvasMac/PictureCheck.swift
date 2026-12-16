import Base
import Decide
import Foundation
import RuntimeCore

/// `CanvasMac picture-check <labels.json> <answers.json> [--ask] [--show]`: scores `Decide.selectExplainWay`; passes at 90 % and every hard pair.
enum PictureCheck {
    struct Case: Decodable {
        let id: String
        let q: String
        let way: String
        let pair: String?
        /// The chart cases need their measured numbers here.
        let context: String?
    }

    struct Labels: Decodable { let cases: [Case] }

    static func run(arguments: [String]) async -> Int32 {
        let paths = arguments.filter { !$0.hasPrefix("--") }
        guard paths.count == 2 else {
            print("usage: CanvasMac picture-check <labels.json> <answers.json> [--ask] [--show]")
            return 2
        }
        let ask = arguments.contains("--ask")
        let show = arguments.contains("--show")
        guard let labelData = FileManager.default.contents(atPath: paths[0]),
              let labels = try? JSONDecoder().decode(Labels.self, from: labelData)
        else {
            print("picture-check: cannot read \(paths[0])")
            return 2
        }
        let answersURL = URL(fileURLWithPath: paths[1])
        var saved = (try? Data(contentsOf: answersURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

        if ask {
            // Saral Cloud's Jev refuses a request without the signed-in session.
            await MainActor.run { BicycleAccount.shared.start() }
            guard await BicycleAccount.shared.accessToken() != nil else {
                print("picture-check: not signed in to Bicycle; sign in in the app, then run again")
                return 2
            }
            let missing = labels.cases.filter { saved[$0.id] == nil }
            await withTaskGroup(of: (String, Data?).self) { group in
                for item in missing {
                    group.addTask { (item.id, await askJev(item.q, context: item.context ?? "")) }
                }
                for await (id, answers) in group {
                    if let answers, let object = try? JSONSerialization.jsonObject(with: answers) { saved[id] = object } else { print("picture-check: no answer for \(id)") }
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: saved, options: [.sortedKeys, .prettyPrinted]) {
                try? data.write(to: answersURL)
            }
        }

        var right = 0, scored = 0
        var pairs: [String: Bool] = [:]
        for item in labels.cases {
            guard let raw = saved[item.id] as? [String: Any] else {
                print("\(item.id)  UNANSWERED  “\(item.q)”")
                continue
            }
            scored += 1
            let choice = Decide.explainWayChoice(JevAnswers(answers: raw))
            let ok = choice.main == item.way
            if ok { right += 1 }
            if let pair = item.pair { pairs[pair] = (pairs[pair] ?? true) && ok }
            guard show || !ok else { continue }
            let top = choice.mains.prefix(3).map { "\($0.way) \(String(format: "%.2f", $0.u))" }.joined(separator: ", ")
            print("\(item.id)  \(ok ? "ok  " : "MISS")  want \(item.way), got \(choice.main ?? "none")"
                  + (choice.forced ? " (forced walk)" : "") + "  [\(top)]  “\(item.q)”")
            if !ok { print("      answers: \(nouls(raw))") }
        }
        let pairMisses = pairs.filter { !$0.value }.keys.sorted()
        let rate = scored > 0 ? Double(right) / Double(scored) : 0
        print("picture-check: \(right)/\(scored) right (\(Int((rate * 100).rounded())) %), "
              + "\(pairs.count - pairMisses.count)/\(pairs.count) hard pairs right"
              + (pairMisses.isEmpty ? "" : " (missed: \(pairMisses.joined(separator: ", ")))")
              + (scored < labels.cases.count ? ", \(labels.cases.count - scored) unanswered" : ""))
        return rate >= 0.9 && pairMisses.isEmpty && scored == labels.cases.count ? 0 : 1
    }

    private static func nouls(_ raw: [String: Any]) -> String {
        JevAnswers.explainWayKeys.compactMap { key in
            guard let value = (raw[key.rawValue] as? [String: Any])?["noul"] as? Double else { return nil }
            return "\(key.rawValue)=\(String(format: "%.2f", value))"
        }.joined(separator: " ")
    }

    private static func askJev(_ question: String, context: String) async -> Data? {
        let input = VoiceTurnRoutingInput(utterance: question,
                                          messages: [ConversationMessage(role: .user, text: question)],
                                          availableContext: context)
        let body: [String: Any] = ["model": SystemOneRoute.bicycleModel,
                                   "state": VoiceTurnAnswers.turnState(input),
                                   "questions": JevAnswers.explainQuestions]
        guard let url = URL(string: FastMode.systemOneURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        BicycleAuthorization.authorize(&request)
        for _ in 0..<2 {
            guard let (reply, _) = try? await URLSession.shared.data(for: request),
                  let root = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
                  let answers = root["answers"] as? [String: Any], !answers.isEmpty
            else { continue }
            return try? JSONSerialization.data(withJSONObject: answers)
        }
        return nil
    }
}
