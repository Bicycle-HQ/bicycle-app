import Base
import Runtime
import Foundation
import VoiceTurn

/// Only the HTTP call. Every failure returns `nil`, and `FollowUpDriver` keeps the local judgment.
enum JevMediaRouter {
    private enum RouterError: LocalizedError {
        case badStatus(Int)
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case let .badStatus(status): return "System One returned HTTP \(status)"
            case let .malformed(detail): return "Malformed JEV media response: \(detail)"
            }
        }
    }

    static func ask(_ media: JevMediaRequest) async -> JevMediaAnswers? {
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else {
            AppModel.trace("jev media skipped reason=system-one-not-configured")
            return nil
        }
        do {
            return try await evaluate(endpoint: endpoint, media: media)
        } catch {
            AppModel.trace("jev media failed detail=\(error.localizedDescription)")
            return nil
        }
    }

    private static func evaluate(
        endpoint: JevEndpoint, media: JevMediaRequest
    ) async throws -> JevMediaAnswers {
        let request = try SystemOneRoute.request(endpoint: endpoint, state: media.state,
                                                 questions: media.questions, timeout: 3.5)

        let traceID = ModelTrace.request(component: "jev.media", request: request)
        do {
            let (data, response) = try await BicycleAuthorization.data(for: request)
            ModelTrace.response(traceID, status: (response as? HTTPURLResponse)?.statusCode, body: data)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw RouterError.badStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = root["answers"] as? [String: Any]
            else { throw RouterError.malformed("missing answers") }
            ModelTrace.event(traceID, stage: "decision", data: answers)
            ModelTrace.finish(traceID)
            return JevMediaAnswers(json: answers)
        } catch {
            ModelTrace.finish(traceID, error: error.localizedDescription)
            throw error
        }
    }
}
