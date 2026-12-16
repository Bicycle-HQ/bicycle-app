import Base
import Runtime
import KnowledgeBase
import Foundation

/// Names a board from how its conversation opened: one haiku call per board per launch, no budget cap (the prompt
/// is capped at 600 characters). Every failure returns `nil` and nothing is said; the caller keeps its name.
public enum BoardNamer {

    // The rules live in `BoardNaming` (Base) so the web core shares them.
    public static let maxNameLength = BoardNaming.maxNameLength
    public static let greetingStoplist = BoardNaming.greetingStoplist
    public static let minimumWordsToName = BoardNaming.minimumWordsToName
    public static func isSubstantiveTurn(_ text: String) -> Bool { BoardNaming.isSubstantiveTurn(text) }
    public static let genericNames = BoardNaming.genericNames
    public static func isGenericName(_ name: String) -> Bool { BoardNaming.isGenericName(name) }
    public static let maxUserTurns = BoardNaming.maxUserTurns
    public static let maxExcerptCharacters = BoardNaming.maxExcerptCharacters

    public struct Options: Sendable {
        public var model: String
        public var timeout: TimeInterval
        public var readerGrace: TimeInterval
        public var candidateBinaries: [String]
        /// Test seam: run this instead of `claude`.
        public var commandOverride: (binary: String, args: [String])?

        public init(model: String = ModelCatalog.Role.boardNamer, timeout: TimeInterval = 60,
                    readerGrace: TimeInterval = 5,
                    candidateBinaries: [String] = SessionDiscovery.candidateBinaries,
                    commandOverride: (binary: String, args: [String])? = nil) {
            self.model = model
            self.timeout = timeout
            self.readerGrace = readerGrace
            self.candidateBinaries = candidateBinaries
            self.commandOverride = commandOverride
        }
    }

    /// Blocking. Call from a background queue, never the main actor.
    public static func name(from turns: [ConversationMessage], options: Options = Options()) -> String? {
        // No user turn, no model call: a board only looked at must cost nothing.
        guard turns.contains(where: { $0.role == .user }) else { return nil }
        return run(prompt(for: turns), options: options).flatMap(normalise)
    }

    /// Blocking; every failure returns `nil` and the provisional label stays.
    public static func taskLabel(instruction: String, options: Options = Options()) -> String? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // A task label is never clipped, so not `normalise`.
        guard let name = run(taskLabelPrompt(text), options: options), !isGenericName(name) else { return nil }
        return name
    }

    /// A direct Messages API call, not `claude -p`. `nil` keeps the provisional label.
    public static func taskLabelDirect(instruction: String) async -> String? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let started = Date()
        do {
            let data = try await HaikuJSONCall.call(
                system: "You name pieces of work. Reply with one JSON object only.",
                user: taskLabelPrompt(text), maxTokens: 100, timeout: 20)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let name = (object?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            Trace.line("task label model=haiku ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            guard let name, !name.isEmpty, !isGenericName(name) else { return nil }
            return name
        } catch {
            Trace.line("task label skipped reason=\(error)")
            return nil
        }
    }

    static func taskLabelPrompt(_ text: String) -> String {
        """
        Below is something a person said to an assistant. It starts a piece of work, such as building a landing page or shutting down servers.

        Name the goal it works toward as a noun phrase of two to five words, such as "Bicycle landing page" or "Server shutdown". Never a generic label like "New task". No quotes, no trailing punctuation.

        Return a JSON object with one key, "name".

        <instruction>
        \(text.prefix(maxExcerptCharacters))
        </instruction>
        """
    }

    private static func run(_ prompt: String, options: Options) -> String? {
        let binary: String
        let args: [String]
        if let override = options.commandOverride {
            binary = override.binary
            args = override.args
        } else {
            guard let found = options.candidateBinaries.first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            }) else { return nil }
            binary = found
            args = arguments(options: options)
        }

        // A throwaway cwd so naming does not pick up the board's CLAUDE.md.
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-name-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        guard let output = try? ProcessRunner.run(
            binary: binary, args: args, idleTimeout: options.timeout,
            readerGrace: options.readerGrace, label: "board-name",
            input: .data(Data(prompt.utf8)), currentDirectory: workDir
        ), output.status == 0, let raw = parse(output.stdout) else { return nil }

        return raw
    }

    public static func arguments(options: Options) -> [String] {
        ["-p", "--model", options.model, "--json-schema", schemaJSON,
         "--output-format", "json", "--safe-mode"]
    }

    static func prompt(for turns: [ConversationMessage]) -> String { BoardNaming.prompt(for: turns) }

    static func normalise(_ raw: String) -> String? { BoardNaming.normalise(raw) }

    private static let schemaJSON: String = {
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["name"],
            "properties": ["name": ["type": "string", "minLength": 1]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: schema)
        return String(decoding: data, as: UTF8.self)
    }()

    static func parse(_ stdout: Data) -> String? {
        guard let top = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] else { return nil }
        let candidates: [Any?] = [top["structured_output"], top["result"], top]
        for c in candidates {
            if let dict = c as? [String: Any], let s = dict["name"] as? String, !s.isEmpty { return s }
            if let str = c as? String, let data = str.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let s = dict["name"] as? String, !s.isEmpty { return s }
        }
        return nil
    }
}
