import Base
import Runtime
import Foundation

/// One parallel call per new question. A failed call gives no probabilities and the question stays (fail open).
enum JevBrainstormDecided {
    static let timeout: TimeInterval = 3.5

    static func read(_ candidates: [BrainstormDecided.Candidate],
                     session: BrainstormSession) async -> [BrainstormDecided.Reading] {
        guard !candidates.isEmpty else { return [] }
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else {
            return candidates.map { .init(candidate: $0, probabilities: nil, version: "none",
                                          failure: "system-one-not-configured") }
        }
        return await withTaskGroup(of: BrainstormDecided.Reading.self) { group in
            for candidate in candidates {
                let state = BrainstormDecided.state(candidate, session: session)
                let questions = BrainstormDecided.questions(candidate, session: session)
                let request = try? SystemOneRoute.request(endpoint: endpoint, state: state, questions: questions,
                                                          timeout: timeout)
                group.addTask {
                    guard let request else {
                        return .init(candidate: candidate, probabilities: nil, version: endpoint.model,
                                     failure: "request-not-built")
                    }
                    return await evaluate(request, candidate: candidate, model: endpoint.model)
                }
            }
            var readings: [BrainstormDecided.Reading] = []
            for await reading in group { readings.append(reading) }
            return readings.sorted { $0.candidate.index < $1.candidate.index }
        }
    }

    private static func evaluate(_ request: URLRequest, candidate: BrainstormDecided.Candidate,
                                 model: String) async -> BrainstormDecided.Reading {
        let traceID = ModelTrace.request(component: "jev.brainstorm-decided", request: request)
        do {
            let (data, response) = try await BicycleAuthorization.data(for: request)
            ModelTrace.response(traceID, status: (response as? HTTPURLResponse)?.statusCode, body: data)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                ModelTrace.finish(traceID, error: "HTTP \(status)")
                return .init(candidate: candidate, probabilities: nil, version: model, failure: "http-\(status)")
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = root["answers"] as? [String: Any] else {
                ModelTrace.finish(traceID, error: "missing answers")
                return .init(candidate: candidate, probabilities: nil, version: model, failure: "missing-answers")
            }
            ModelTrace.event(traceID, stage: "decision", data: answers)
            ModelTrace.finish(traceID)
            let served = (root["model"] as? String) ?? (root["version"] as? String) ?? model
            let probabilities = BrainstormDecided.probabilities(answers)
            let requestAnswered = BrainstormDecided.requestAnswered(answers)
            return .init(candidate: candidate, probabilities: probabilities, requestAnswered: requestAnswered,
                         version: served,
                         failure: probabilities == nil && requestAnswered == nil ? "no-probabilities" : nil)
        } catch {
            ModelTrace.finish(traceID, error: error.localizedDescription)
            return .init(candidate: candidate, probabilities: nil, version: model,
                         failure: "call(\(error.localizedDescription.prefix(80)))")
        }
    }
}
