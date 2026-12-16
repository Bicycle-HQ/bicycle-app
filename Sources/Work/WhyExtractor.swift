import Foundation
import Base
import Runtime
import KnowledgeBase

/// Same shape as `DigestExtractor`, except an empty window succeeds with `WhyBlock.empty`:
/// no turn means no reasoning to lose, and the model is never asked.
public enum WhyExtractor {

    /// Defaults match `DigestExtractor.Options`; `WhyExtractorTests.budgetMatchesDigestExtractor` pins them.
    public struct Options: Sendable {
        public var model: String
        public var timeout: TimeInterval
        public var readerGrace: TimeInterval
        /// Test seam: replaces both binary and arguments.
        public var commandOverride: (binary: String, args: [String])?
        public var candidateBinaries: [String]
        /// Own counter, so why and digest spawn counts never mix in tests.
        public var counter: DigestExtractor.SpawnCounter

        public init(
            model: String = ModelCatalog.Role.whyExtractor,
            timeout: TimeInterval = 300,
            readerGrace: TimeInterval = 15,
            commandOverride: (binary: String, args: [String])? = nil,
            candidateBinaries: [String] = SessionDiscovery.candidateBinaries,
            counter: DigestExtractor.SpawnCounter = WhyExtractor.spawnCounter
        ) {
            self.model = model
            self.timeout = timeout
            self.readerGrace = readerGrace
            self.commandOverride = commandOverride
            self.candidateBinaries = candidateBinaries
            self.counter = counter
        }

        public static let `default` = Options()
    }

    public static let spawnCounter = DigestExtractor.SpawnCounter()

    static let processLabel = "why"

    /// Blocking: call off the main actor; a run can take the whole `options.timeout`.
    public static func extract(window: TurnWindow, options: Options = .default) -> Result<WhyBlock, ExtractionFailure> {
        let trajectory: String
        do {
            trajectory = try TrajectoryReader.read(window: window)
        } catch let error as TrajectoryError {
            switch error {
            case let .unreadable(path, detail):
                return .failure(.transcriptUnreadable(path: path, detail: detail))
            case .empty:
                // Asking for the reasoning behind nothing invites fabrication.
                return .success(.empty)
            case let .sourceWindowLost(path, detail):
                return .failure(.sourceWindowLost(path: path, detail: detail))
            }
        } catch {
            return .failure(.transcriptUnreadable(path: window.transcriptPath, detail: error.localizedDescription))
        }

        let binary: String
        let args: [String]
        if let override = options.commandOverride {
            binary = override.binary
            args = override.args
        } else {
            guard let found = options.candidateBinaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return .failure(.binaryNotFound)
            }
            binary = found
            args = [
                "-p",
                "--model", options.model,
                "--json-schema", schemaJSON,
                "--output-format", "json",
                "--safe-mode",
            ]
        }

        // Never counted for an empty window or an unresolved binary.
        options.counter.increment()

        let promptText = prompt(for: trajectory)

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-why-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary,
                args: args,
                idleTimeout: options.timeout,
                readerGrace: options.readerGrace,
                label: processLabel,
                input: .data(Data(promptText.utf8)),
                currentDirectory: workDir
            )
        } catch let error as ProcessRunner.RunError {
            switch error {
            case .binaryNotFound:
                return .failure(.binaryNotFound)
            case let .launchFailed(detail):
                return .failure(.launchFailed(detail))
            case let .idle(seconds):
                return .failure(.timedOut(seconds: seconds))
            case let .toolStalled(_, seconds):
                // No tool-call book on this lane, so this cannot fire.
                return .failure(.timedOut(seconds: seconds))
            case .incompleteOutput:
                return .failure(.incompleteOutput)
            case .cancelled:
                return .failure(.launchFailed("the extraction was cancelled"))
            case .incompleteInput:
                // The model saw a truncated prompt.
                return .failure(.launchFailed("the prompt was not fully delivered to `claude -p` before it exited"))
            }
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }

        guard output.status == 0 else {
            let stderrText = String(decoding: output.stderr.prefix(1024), as: UTF8.self)
            return .failure(.commandFailed(status: output.status, stderr: stderrText))
        }

        guard let envelope = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any] else {
            return .failure(.envelopeUnparseable(stdoutSnippet(output.stdout)))
        }

        let payload: [String: Any]
        if let structured = envelope["structured_output"] as? [String: Any] {
            payload = structured
        } else if let resultString = envelope["result"] as? String,
                  let resultData = resultString.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any] {
            payload = decoded
        } else {
            return .failure(.envelopeUnparseable(stdoutSnippet(output.stdout)))
        }

        return .success(parseWhyBlock(from: payload))
    }

    private static func stdoutSnippet(_ data: Data) -> String {
        String(decoding: data.prefix(200), as: UTF8.self)
    }

    // MARK: - Payload → WhyBlock

    /// Never fails: malformed fields degrade to absence, never a half-invented alternative.
    static func parseWhyBlock(from payload: [String: Any]) -> WhyBlock {
        var decision: String?
        if let raw = payload["decision"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            decision = trimmed.isEmpty ? nil : raw
        }

        var alternatives: [WhyBlock.Alternative] = []
        if let rawAlternatives = payload["alternatives"] as? [Any] {
            for element in rawAlternatives {
                guard let dict = element as? [String: Any],
                      let option = dict["option"] as? String,
                      !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let ruledOutBy = dict["ruled_out_by"] as? String,
                      !ruledOutBy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                alternatives.append(WhyBlock.Alternative(option: option, ruledOutBy: ruledOutBy))
            }
        }

        return WhyBlock(decision: decision, alternatives: alternatives)
    }

    // MARK: - Prompt

    /// The honesty instruction is load-bearing; `mechanicalTurnYieldsRepresentedAbsence` pins it.
    static func prompt(for trajectory: String) -> String {
        """
        You are extracting the REASONING of ONE agent turn — the decision it made and the alternatives it explicitly weighed — for a human who was not watching. This reasoning is otherwise thrown away when the turn ends.

        Below, inside <transcript>...</transcript>, is that turn's conversation: the user's brief and everything the agent said and did in response, including tool calls and their results. Some content may have been trimmed for length; trimming is marked in the text itself where it happened.

        Read the transcript and produce a JSON object matching the required schema:

        - decision: the one decision this turn actually made, stated the way the transcript states it — or null when the turn made no real decision. A mechanical turn (a rename, a formatting pass, running a command someone asked for) makes no decision; null is the correct and expected answer for it.
        - alternatives: the options the transcript explicitly shows being weighed and rejected, each with `option` (what was considered) and `ruled_out_by` (the constraint the transcript gives for rejecting it).

        Report ONLY alternatives that are explicitly present in the transcript — text where an option was actually named and rejected. Never reconstruct, infer, or imagine what the reasoning "must have been": a plausible-sounding rationale that is not in the transcript is a fabrication, and an empty answer is worth more than an invented one. If the turn weighed no alternatives, return null for decision (unless the transcript states a real decision) and an empty alternatives list — do not manufacture entries to fill the fields.

        <transcript>
        \(trajectory)
        </transcript>
        """
    }

    /// No `minLength`/`minItems` at the top level: an empty answer is the honest common case.
    static let schemaJSON: String = {
        let schema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["decision", "alternatives"],
            "properties": [
                "decision": ["type": ["string", "null"]],
                "alternatives": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["option", "ruled_out_by"],
                        "properties": [
                            "option": ["type": "string", "minLength": 1],
                            "ruled_out_by": ["type": "string", "minLength": 1],
                        ],
                    ],
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }()
}
