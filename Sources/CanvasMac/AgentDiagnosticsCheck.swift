#if DEBUG
import Base
import Foundation
import Work

/// `agent-diagnostics --model <id> [--cwd <dir>] [--share-text 0|1]`: prints the product events a real Codex lookup would send.
enum AgentDiagnosticsCheck {
    private struct PrintSink: ProductEventSink {
        func capture(_ event: String, properties: [String: ProductEventValue]) {
            guard event.hasPrefix("agent_") else { return }
            var plain: [String: Any] = [:]
            for (key, value) in properties {
                switch value {
                case let .string(v): plain[key] = v
                case let .int(v): plain[key] = v
                case let .double(v): plain[key] = v
                case let .bool(v): plain[key] = v
                case let .strings(v): plain[key] = v
                case let .json(v): plain[key] = v
                }
            }
            let data = (try? JSONSerialization.data(withJSONObject: plain,
                                                    options: [.prettyPrinted, .sortedKeys])) ?? Data()
            print("=== \(event)\n" + String(decoding: data, as: UTF8.self))
        }
    }

    static func run(arguments: [String]) -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        let model = value("--model")
        let cwd = value("--cwd") ?? FileManager.default.temporaryDirectory.path
        let shareText = value("--share-text") != "0"
        TurnTracing.install(.init(analytics: { true }, shareText: { shareText }, distinctId: { nil }),
                            sink: { _ in })
        ProductEvents.install(PrintSink())

        let id = UUID()
        let request = LookupRequest(runID: id, brief: "Say hi in one word.", cwd: cwd, parentSessionID: nil,
                                    verb: .codex)
        let started = Date()
        let result = CodexRunner.run(request, options: CodexRunner.Options(model: model, effort: "low"))
        var run = WorkRun(id: id, brief: request.brief, cwd: cwd, parentSessionID: nil, verb: .codex,
                          scope: .session(id: "agent-diagnostics-check"), startedAt: started, state: .running,
                          finishedAt: Date(), model: model, reasoningEffort: .low)
        run.purpose = .person
        switch result {
        case let .success(answer):
            print("=== result: answered: \(answer.spoken)")
            ProductRunEvents.finished(run, outcome: .answered, answer: answer)
        case let .failure(failure):
            print("=== result: failed: \(failure)")
            ProductRunEvents.finished(run, outcome: .failed, failure: failure)
        }
        return 0
    }
}
#endif
