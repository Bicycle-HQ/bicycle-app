import Foundation
import Base
import RuntimeCore

/// The one place the Decision making setting becomes a System One route. Own endpoint: `nil` until
/// the URL and model id are usable.
extension SystemOneRoute {
    /// Bicycle maps this public label to the model it runs.
    public static let bicycleModel = "jev-latest"

    public static func resolve(route: DecisionRoute, customEndpoint: String, customModel: String,
                               customKey: String?) -> JevEndpoint? {
        switch route {
        case .bicycleCloud:
            return URL(string: FastMode.systemOneURL).map { JevEndpoint(url: $0, model: bicycleModel, token: nil) }
        case .ownEndpoint:
            let model = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = customKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard endpointProblem(customEndpoint) == nil, !model.isEmpty,
                  let url = URL(string: customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return nil }
            return JevEndpoint(url: url, model: model, token: key.isEmpty ? nil : key)
        }
    }

    /// Plain http only for this Mac.
    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    /// The URL is posted as typed; no path is added.
    public static func endpointProblem(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter the endpoint URL." }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return "The endpoint URL is not a valid URL." }
        switch scheme {
        case "https": return nil
        case "http":
            return loopbackHosts.contains(host)
                ? nil
                : "Plain http is allowed only for localhost, 127.0.0.1 and ::1. Use https for \(host)."
        default:
            return "The endpoint URL must start with https:// (or http:// for localhost)."
        }
    }
}

/// Separate from the view so onboarding can run the same check.
public enum SystemOneConnectionCheck {
    public enum Outcome: Sendable, Equatable {
        case success(milliseconds: Int)
        case failure(String)

        public var message: String {
            switch self {
            case let .success(milliseconds): return "Connected. The endpoint answered in \(milliseconds) ms."
            case let .failure(message): return message
            }
        }
    }

    /// The turn router's timeout.
    public static let timeout: TimeInterval = 15
    public static let requiredAnswers = VoiceTurnAnswers.requiredTurnKeys.map(\.rawValue)

    static let sampleInput = VoiceTurnRoutingInput(
        utterance: "What does this project do?",
        messages: [ConversationMessage(role: .user, text: "What does this project do?")],
        availableContext: "")

    // URLRequest and `SystemOneClient` need FoundationNetworking, which WASI lacks.
    #if !os(WASI)
    public static func run(endpoint: JevEndpoint,
                           transport: SystemOneTransport = SystemOneClient.urlSession) async -> Outcome {
        let request: URLRequest
        do {
            request = try SystemOneRoute.request(
                endpoint: endpoint, state: VoiceTurnAnswers.turnState(sampleInput),
                questions: VoiceTurnAnswers.questions(.final, for: sampleInput), timeout: timeout)
        } catch {
            return .failure("Bicycle could not build the request: \(error.localizedDescription)")
        }
        let startedAt = Date()
        do {
            let (data, response) = try await transport(request)
            let milliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
            return judge(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data,
                         milliseconds: milliseconds)
        } catch let error as URLError where error.code == .timedOut {
            return .failure("No answer within \(Int(timeout)) seconds.")
        } catch {
            return .failure("The request failed: \(error.localizedDescription)")
        }
    }
    #endif

    public static func judge(status: Int, data: Data, milliseconds: Int) -> Outcome {
        guard (200..<300).contains(status) else {
            let body = String(decoding: data.prefix(200), as: UTF8.self)
            return .failure("The endpoint returned HTTP \(status)." + (body.isEmpty ? "" : " \(body)"))
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure("The response is not JSON.")
        }
        guard let answers = root["answers"] as? [String: Any] else {
            return .failure("The response has no \"answers\" object.")
        }
        for key in requiredAnswers where answers[key] == nil {
            return .failure("The answers are missing \(key).")
        }
        for key in answers.keys.sorted() {
            guard let answer = answers[key] as? [String: Any] else {
                return .failure("The answer for \(key) is not an object.")
            }
            for field in ["noul", "confidence"] {
                guard let raw = answer[field] else { continue }
                guard let value = (raw as? NSNumber)?.doubleValue else {
                    return .failure("\(key).\(field) is not a number.")
                }
                guard (0...1).contains(value) else {
                    return .failure("\(key).\(field) is \(value), outside 0 to 1.")
                }
            }
        }
        // Read as the router reads it, so an answer Test connection accepts is one every turn can use.
        let turnKind = JevAnswers.Key.turnKind.rawValue
        guard let kind = (VoiceTurnAnswers.normalised(answers)[turnKind] as? [String: Any])?["choice"] as? String
        else { return .failure("\(turnKind) has no choice.") }
        guard JevAnswers.TurnKind(rawValue: kind) != nil else {
            let sent = (answers[turnKind] as? [String: Any])?["choice"] as? String ?? kind
            return .failure("\(turnKind) is \"\(sent)\", which is not one of the turn kinds.")
        }
        let needsWork = JevAnswers.Key.needsWork.rawValue
        if (answers[needsWork] as? [String: Any])?["noul"] == nil {
            return .failure("\(needsWork) has no noul score.")
        }
        return .success(milliseconds: milliseconds)
    }
}
