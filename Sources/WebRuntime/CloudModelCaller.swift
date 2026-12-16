import Base
import Foundation
import RuntimeCore

/// Holds no key: the host adds the person's bearer to requests for the Cloud origin.
public struct CloudModelCaller: ModelCalling {
    let http: any HTTPClient
    let traceComponent: String

    public init(http: any HTTPClient, traceComponent: String = "web") {
        self.http = http
        self.traceComponent = traceComponent
    }

    /// Carries no Authorization header; `stream: true` is added.
    public static func cloudRequest(base: String, body: [String: Any]) throws -> ModelCall {
        let credential = VoiceCredential(kind: .bicycleFastMode, token: "", baseURL: base)
        var request = try VoiceRequest.chatCompletionsSkeleton(credential)
        var body = body
        body["stream"] = true
        request.body = try VoiceRequest.encode(body)
        request.setValue("text/event-stream", forHTTPHeaderField: "accept")
        return ModelCall(request: request, wireFormat: .openAIChatCompletions, authorize: nil)
    }

    public func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
        let traceID = ModelTrace.request(component: traceComponent, request: call.request)
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        var request = call.request
        if let authorize = call.authorize {
            do {
                try await authorize(&request)
            } catch {
                traceError = error.localizedDescription
                return .failure(.transport(error.localizedDescription))
            }
        }
        let provider = request.url.host ?? "the provider"
        do {
            let response = try await http.openLines(request)
            ModelTrace.event(traceID, stage: "response.headers", data: ["status": response.status])
            guard response.status == 200 else {
                var body = ""
                for try await line in response.body { body += line + "\n" }
                ModelTrace.response(traceID, status: response.status, body: Data(body.utf8))
                traceError = "HTTP \(response.status)"
                return .failure(.http(status: response.status,
                                      body: body.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            let lines = AsyncThrowingStream<String, Error> { continuation in
                let task = Task {
                    do {
                        for try await line in response.body {
                            ModelTrace.line(traceID, line)
                            continuation.yield(line)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            let result = await MemoryManagerCall.read(lines: lines, wireFormat: call.wireFormat,
                                                      provider: provider, characterCap: call.characterCap)
            switch result {
            case let .success(reply):
                ModelTrace.event(traceID, stage: "output", data: ["text": reply.text, "stop_reason": reply.stopReason ?? ""])
            case let .failure(failure):
                traceError = String(describing: failure)
            }
            return result
        } catch {
            traceError = error.localizedDescription
            if Task.isCancelled || error is CancellationError { return .failure(.cancelled) }
            return .failure(.transport(error.localizedDescription))
        }
    }
}
