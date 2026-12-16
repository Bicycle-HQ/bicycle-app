import Base
import Compose
import Foundation
import KnowledgeBase
import Runtime

// The portable half is `ConversationSummarizer` in Compose.

extension ConversationSummarizer {

    public struct Options: Sendable {
        public var model: String
        public var timeout: TimeInterval
        public var readerGrace: TimeInterval
        public var candidateBinaries: [String]
        /// Test seam: runs this instead of `claude`.
        public var commandOverride: (binary: String, args: [String])?
        public init(model: String = ModelCatalog.Role.conversationSummarizer, timeout: TimeInterval = 120, readerGrace: TimeInterval = 5,
                    candidateBinaries: [String] = SessionDiscovery.candidateBinaries,
                    commandOverride: (binary: String, args: [String])? = nil) {
            self.model = model
            self.timeout = timeout
            self.readerGrace = readerGrace
            self.candidateBinaries = candidateBinaries
            self.commandOverride = commandOverride
        }
    }

    /// Blocking. Call from a background task, never the main actor.
    public static func regenerate(_ scope: ConversationScope,
                                  ledger: any ConversationLedger & TurnIDReading,
                                  options: Options = Options()) -> Outcome {
        regenerate(scope, ledger: ledger) { prompt in runClaude(prompt: prompt, options: options) }
    }

    static func runClaude(prompt: String, options: Options) -> Result<String, Failure> {
        let binary: String
        let args: [String]
        if let override = options.commandOverride {
            binary = override.binary
            args = override.args
        } else {
            guard let found = options.candidateBinaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return .failure(Failure("claude binary not found"))
            }
            binary = found
            args = ["-p", "--model", options.model, "--json-schema", schemaJSON,
                    "--output-format", "json", "--safe-mode"]
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-summary-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(binary: binary, args: args, idleTimeout: options.timeout,
                                           readerGrace: options.readerGrace, label: "summary",
                                           input: .data(Data(prompt.utf8)),
                                           currentDirectory: workDir)
        } catch {
            return .failure(Failure("summariser did not run: \(error.localizedDescription)"))
        }
        guard output.status == 0 else {
            return .failure(Failure("summariser exited \(output.status): \(String(decoding: output.stderr.prefix(300), as: UTF8.self))"))
        }
        guard let text = parse(output.stdout) else {
            return .failure(Failure("summariser returned no summary"))
        }
        return .success(text)
    }
}

extension ConversationSummaryScheduler {
    public convenience init(scope: ConversationScope,
                            ledger: any ConversationLedger & TurnIDReading,
                            budgetTokens: Int = ConversationSummaryScheduler.defaultBudgetTokens,
                            onOutcome: (@Sendable (ConversationSummarizer.Outcome) -> Void)? = nil) {
        self.init(scope: scope, ledger: ledger, budgetTokens: budgetTokens,
                  run: { ConversationSummarizer.regenerate($0, ledger: $1) }, onOutcome: onOutcome)
    }
}
