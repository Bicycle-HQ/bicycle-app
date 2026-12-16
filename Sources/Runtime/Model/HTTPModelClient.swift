import Base
import Foundation

/// An Anthropic `stop_reason: "refusal"` is also `.refused`, so it reaches the same fallback.
public struct HTTPModelClient: ModelCalling {
    let session: URLSession
    let traceComponent: String

    public init(session: URLSession = .shared, traceComponent: String) {
        self.session = session
        self.traceComponent = traceComponent
    }

    public func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
        let (portable, wireFormat, authorize) = (call.request, call.wireFormat, call.authorize)
        let traceID = ModelTrace.request(component: traceComponent, request: portable.urlRequest)
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        var authorizedPortable = portable
        if let authorize {
            do {
                try await authorize(&authorizedPortable)
            } catch {
                traceError = error.localizedDescription
                return .failure(.transport(error.localizedDescription))
            }
        }
        let authorized = authorizedPortable.urlRequest
        let provider = authorized.url?.host ?? "the provider"
        do {
            let (bytes, response) = try await BicycleAuthorization.bytes(for: authorized, session: session)
            ModelTrace.event(traceID, stage: "response.headers", data: ["status": (response as? HTTPURLResponse)?.statusCode ?? 0])
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                var body = ""
                for try await line in bytes.lines { body += line + "\n" }
                ModelTrace.response(traceID, status: http.statusCode, body: Data(body.utf8))
                traceError = "HTTP \(http.statusCode)"
                return .failure(.http(status: http.statusCode,
                                      body: body.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            let result = await MemoryManagerCall.read(lines: MemoryManagerCall.lineStream(bytes, traceID: traceID),
                                                      wireFormat: wireFormat, provider: provider,
                                                      characterCap: call.characterCap)
            switch result {
            case let .success(reply):
                ModelTrace.event(traceID, stage: "output", data: ["text": reply.text, "stop_reason": reply.stopReason ?? ""])
            case let .failure(failure): traceError = String(describing: failure)
            }
            return result
        } catch {
            traceError = error.localizedDescription
            if Task.isCancelled { return .failure(.cancelled) }
            return .failure(.transport(error.localizedDescription))
        }
    }
}
