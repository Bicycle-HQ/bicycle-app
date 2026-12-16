import Base
import Foundation

public struct ExampleWriterModel: Sendable {
    public var model: any CollaborationModel
    public var name: @Sendable () async -> String
    public var effort: @Sendable () async -> String

    public init(model: any CollaborationModel,
                name: @escaping @Sendable () async -> String,
                effort: @escaping @Sendable () async -> String = { "default" }) {
        self.model = model
        self.name = name
        self.effort = effort
    }

    /// One traced writer call:
    /// `example writer ms= model= effort= prompt_chars= output_chars= role=`.
    public static func traced(_ model: any CollaborationModel, role: String, name: String, effort: String,
                              system: String, messages: [ConversationMessage],
                              trace: @Sendable (String) -> Void) async throws -> String {
        let started = Date()
        let promptChars = system.count + messages.reduce(0) { $0 + $1.text.count }
        do {
            let answer = try await model.answer(system: system, messages: messages)
            trace("example writer ms=\(Int(Date().timeIntervalSince(started) * 1000)) model=\(name) effort=\(effort) "
                  + "prompt_chars=\(promptChars) output_chars=\(answer.count) role=\(role)")
            return answer
        } catch {
            trace("example writer ms=\(Int(Date().timeIntervalSince(started) * 1000)) model=\(name) effort=\(effort) "
                  + "prompt_chars=\(promptChars) failed=\(error.localizedDescription.prefix(160)) role=\(role)")
            throw error
        }
    }

}
