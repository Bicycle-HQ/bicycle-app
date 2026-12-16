import Base
import Runtime
import KnowledgeBase
import Work
import Foundation

/// Always yields a concrete CLI choice. The saved choice is the only fallback; no failure may invent a model or fail the dispatch.
enum JevBackgroundModelRouter {
    private static let minimumConfidence = 0.60

    struct Resolution: Sendable {
        let choice: DispatchChoice
        let source: String
    }

    private struct Candidate {
        let key: String
        let choice: DispatchChoice
        let description: String
    }

    private enum RouterError: LocalizedError {
        case badStatus(Int)
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case let .badStatus(status): return "System One returned HTTP \(status)"
            case let .malformed(detail): return "Malformed JEV routing response: \(detail)"
            }
        }
    }

    static func resolve(
        brief: String,
        verb: LookupVerb,
        fallback: DispatchChoice,
        request: BackgroundRouteRequest = .init(),
        cwd: String
    ) async -> Resolution {
        // Deliberately not read: board context must never select a provider or expose a board-local credential.
        _ = cwd
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else {
            AppModel.trace("background model router source=manual-fallback reason=system-one-not-configured")
            return Resolution(choice: fallback, source: "saved defaults")
        }

        let candidates = candidates(for: verb, fallback: fallback, request: request)
        // Fully determined by the person's spoken locks; do not call Jev.
        if candidates.count == 1, let only = candidates.first {
            return Resolution(choice: only.choice, source: "voice route")
        }
        guard !candidates.isEmpty else {
            AppModel.trace("background model router source=manual-fallback reason=no-compatible-candidates")
            return Resolution(choice: fallback, source: "saved defaults")
        }
        do {
            let answer = try await evaluate(
                endpoint: endpoint, brief: brief,
                verb: verb, candidates: candidates)
            guard let selection = answer["background_route"] as? [String: Any],
                  let key = selection["choice"] as? String,
                  let candidate = candidates.first(where: { $0.key == key })
            else { throw RouterError.malformed("missing background_route choice") }
            let confidence = selection["confidence"] as? Double ?? 0
            AgentRunDiagnosticsStore.noteRouteConfidence(brief: brief, confidence: confidence)
            guard confidence >= minimumConfidence else {
                AppModel.trace("background model router source=manual-fallback reason=low-confidence confidence=\(confidence)")
                return Resolution(choice: fallback, source: "saved defaults")
            }
            AppModel.trace("background model router source=automatic verb=\(verb.rawValue) model=\(candidate.choice.model) effort=\(candidate.choice.effort.rawValue) confidence=\(confidence)")
            return Resolution(choice: candidate.choice, source: "automatic selection")
        } catch {
            AppModel.trace("background model router source=manual-fallback reason=system-one-failed detail=\(error.localizedDescription)")
            return Resolution(choice: fallback, source: "saved defaults")
        }
    }

    private static func candidates(
        for verb: LookupVerb,
        fallback: DispatchChoice,
        request: BackgroundRouteRequest
    ) -> [Candidate] {
        let harness = verb
        guard request.resolvedHarness == nil || request.resolvedHarness == harness,
              request.model?.isDispatchSupported != false,
              request.model.map({ $0.harness == harness }) != false
        else { return [] }

        // `automaticModels`: tiers a guess may land on. An explicit lock below still reaches the rest.
        var models = BackgroundModelCatalog.automaticModels(for: harness).map {
            ($0.id, "\($0.tier.displayName): \($0.displayName)")
        }
        // The fallback joins the candidates only when it is not a tier the floor excludes; otherwise the floor does nothing.
        let fallbackTier = BackgroundModelCatalog.model(id: fallback.model)?.tier
        let fallbackClearsFloor = fallbackTier?.isOfferedAutomatically ?? true
        // Only routes that can launch are candidates.
        models = models.filter { RouteLaunchCheck.offers(harness, model: $0.0) }
        if fallbackClearsFloor, RouteLaunchCheck.offers(harness, model: fallback.model),
           !models.contains(where: { $0.0 == fallback.model }) {
            models.insert((fallback.model, "the model saved as this machine's manual fallback"), at: 0)
        }
        // A named model comes from the full catalog, not the automatic floor.
        if let lockedModel = request.model {
            models = [(lockedModel.id, "\(lockedModel.tier.displayName): \(lockedModel.displayName)")]
        }

        var candidates: [Candidate] = []
        for (model, purpose) in models {
            for effort in HarnessRegistry.current.adapter(for: verb)?.reasoningEfforts(model: model)
                ?? [.modelDefault] {
                if let lockedEffort = request.effort, effort != lockedEffort { continue }
                let key = "route_\(candidates.count)"
                let choice = DispatchChoice(
                    model: model,
                    effort: effort,
                    permissionMode: fallback.permissionMode,
                    codexSandbox: fallback.codexSandbox
                )
                candidates.append(Candidate(
                    key: key,
                    choice: choice,
                    description: "\(model), \(effort.displayName) reasoning — \(purpose)."
                ))
            }
        }
        return candidates
    }

    private static func evaluate(
        endpoint: JevEndpoint,
        brief: String,
        verb: LookupVerb,
        candidates: [Candidate]
    ) async throws -> [String: Any] {
        let request = try SystemOneRoute.request(
            endpoint: endpoint,
            state: [
                "task": brief,
                "background_agent": verb.rawValue,
                "instructions": "Choose the smallest reliable route. Prefer lower cost for direct, bounded inspection; reserve stronger models and deeper reasoning for multi-file, ambiguous, architectural, or failure-prone work. Do not decide permissions or a sandbox.",
            ],
            questions: [
                "background_route": [
                    "type": "choice",
                    "instructions": "Which compatible model and reasoning-effort route best fits this background task?",
                    "criteria": Dictionary(uniqueKeysWithValues: candidates.map { ($0.key, $0.description) }),
                ],
            ],
            timeout: 3.5)

        let traceID = ModelTrace.request(component: "jev.background-model", request: request)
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
            return answers
        } catch {
            ModelTrace.finish(traceID, error: error.localizedDescription)
            throw error
        }
    }
}
