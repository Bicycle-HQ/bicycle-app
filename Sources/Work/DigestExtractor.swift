import Base
import Runtime
import KnowledgeBase
import Foundation

/// Shells out to a local `claude -p` billed to the user's account (about $0.05 per card).
public enum DigestExtractor {

    /// Per-call, so parallel test suites do not share a seam.
    public struct Options: Sendable {
        public var model: String
        public var timeout: TimeInterval
        public var readerGrace: TimeInterval
        /// Test seam: replaces both binary and arguments.
        public var commandOverride: (binary: String, args: [String])?
        public var candidateBinaries: [String]
        public var counter: SpawnCounter

        public init(
            model: String = ModelCatalog.Role.digestExtractor,
            timeout: TimeInterval = 300,
            readerGrace: TimeInterval = 15,
            commandOverride: (binary: String, args: [String])? = nil,
            candidateBinaries: [String] = SessionDiscovery.candidateBinaries,
            counter: SpawnCounter = .shared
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

    public final class SpawnCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        public init() {}

        public static let shared = SpawnCounter()

        public var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        /// Once per call that resolves a binary; `.binaryNotFound` does not count.
        public func increment() {
            lock.lock()
            defer { lock.unlock() }
            value += 1
        }

        public func reset() {
            lock.lock()
            defer { lock.unlock() }
            value = 0
        }
    }

    /// Blocking: run on a dedicated queue, not the cooperative pool; a run can take `options.timeout`.
    /// The trajectory goes on stdin: it can exceed `ARG_MAX` and stays out of `ps`.
    public static func extract(window: TurnWindow, options: Options = .default) -> Result<Digest, ExtractionFailure> {
        let trajectory: String
        do {
            trajectory = try TrajectoryReader.read(window: window)
        } catch let error as TrajectoryError {
            switch error {
            case let .unreadable(path, detail):
                return .failure(.transcriptUnreadable(path: path, detail: detail))
            case let .empty(path):
                return .failure(.transcriptEmpty(path: path))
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

        options.counter.increment()

        let promptText = prompt(for: trajectory)

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("canvas-digest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary,
                args: args,
                idleTimeout: options.timeout,
                readerGrace: options.readerGrace,
                label: ProcessRunner.digestLabel,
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
                // The model saw a truncated prompt; fail rather than build a card on half a transcript.
                return .failure(.launchFailed("the prompt was not fully delivered to `claude -p` before it exited"))
            }
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }

        guard output.status == 0 else {
            // Same ladder as the fact-store initializer: budget caps exit 1 with empty stderr.
            let failure = ClaudeCLIFailure.describe(
                stdout: output.stdout, stderr: output.stderr, status: output.status)
            Trace.line(
                "digest extractor exited \(output.status): "
                    + ClaudeCLIFailure.traceSnippet(output.stdout))
            return .failure(.commandFailed(status: output.status, stderr: failure.reason))
        }

        guard let envelope = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any] else {
            return .failure(.envelopeUnparseable(stdoutSnippet(output.stdout)))
        }

        // Runs once per turn; trace the cost.
        if let cost = envelope["total_cost_usd"] as? Double {
            Trace.line(String(format: "digest extractor cost $%.4f", cost))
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

        switch parseDigest(from: payload) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(digest):
            return .success(verifyEvidence(digest, against: trajectory))
        }
    }

    private static func stdoutSnippet(_ data: Data) -> String {
        String(decoding: data.prefix(200), as: UTF8.self)
    }

    /// Collects every bad field, so `.payloadIncomplete` names them all.
    // Internal for tests: these op bounds are what keep `OutcomeCard.cappedToLimit()` bounded.
    static func parseDigest(from payload: [String: Any]) -> Result<Digest, ExtractionFailure> {
        var missing: [String] = []

        func requireString(_ key: String) -> String? {
            guard let raw = payload[key] as? String,
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                missing.append(key)
                return nil
            }
            return raw
        }

        func requireStringArray(_ key: String) -> [String]? {
            guard let raw = payload[key] as? [Any], !raw.isEmpty else {
                missing.append(key)
                return nil
            }
            var strings: [String] = []
            for element in raw {
                guard let string = element as? String,
                      !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    missing.append(key)
                    return nil
                }
                strings.append(string)
            }
            return strings
        }

        let summary = requireString("summary")
        let changes = requireStringArray("changes")
        let verification = requireString("verification")
        let nextSteps = requireStringArray("next_steps")
        let blockers = requireStringArray("blockers")
        let evidence = requireStringArray("evidence")

        var completionStatus: CompletionStatus?
        if let raw = requireString("completion_status") {
            completionStatus = CompletionStatus(rawValue: raw)
            if completionStatus == nil { missing.append("completion_status") }
        }

        var verificationStatus: VerificationStatus?
        if let raw = requireString("verification_status") {
            verificationStatus = VerificationStatus(rawValue: raw)
            if verificationStatus == nil { missing.append("verification_status") }
        }

        guard missing.isEmpty,
              let summary, let changes, let verification, let nextSteps, let blockers,
              let evidence, let completionStatus, let verificationStatus else {
            return .failure(.payloadIncomplete(missing: missing))
        }

        let (metadataOps, metadataOpIssues) = parseMetadataOps(from: payload)

        return .success(Digest(
            summary: summary,
            changes: changes,
            verification: verification,
            nextSteps: nextSteps,
            blockers: blockers,
            completionStatus: completionStatus,
            verificationStatus: verificationStatus,
            evidence: evidence,
            evidenceUnverified: [],
            metadataOps: metadataOps,
            metadataOpIssues: metadataOpIssues
        ))
    }

    /// Lenient: a bad element is dropped with a diagnostic (max 10, 200 chars each), never failing the digest.
    private static func parseMetadataOps(from payload: [String: Any]) -> (ops: [MetadataOp], issues: [String]) {
        guard let rawOps = payload["metadata_ops"] as? [Any] else {
            return ([], [])
        }

        var ops: [MetadataOp] = []
        var issues: [String] = []

        func recordIssue(_ index: Int, _ detail: String) {
            guard issues.count < 10 else { return }
            let message = "metadata_ops[\(index)]: \(detail)"
            issues.append(String(message.prefix(200)))
        }

        for (index, rawOp) in rawOps.enumerated() {
            // `OutcomeCard.cappedToLimit` never shrinks ops, so their size is bounded here.
            guard ops.count < OutcomeCard.Limits.metadataOps else {
                recordIssue(index, "dropped: more than \(OutcomeCard.Limits.metadataOps) metadata ops in one turn")
                break
            }
            guard let opDict = rawOp as? [String: Any] else {
                recordIssue(index, "not an object")
                continue
            }
            guard let kindRaw = opDict["kind"] as? String, let kind = MetadataOp.Kind(rawValue: kindRaw) else {
                recordIssue(index, "missing or unrecognised kind")
                continue
            }
            guard let field = opDict["field"] as? String,
                  !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                recordIssue(index, "missing or empty field")
                continue
            }
            // Refused here: an unknown field would be persisted forever yet never applied.
            guard MetadataOpApplier.Field(rawValue: field) != nil else {
                recordIssue(index, "unknown field \(String(field.prefix(40)))")
                continue
            }
            guard let source = opDict["source"] as? String,
                  !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                recordIssue(index, "missing or empty source")
                continue
            }
            // Real ids are short; a longer one cannot match an entry.
            let rawID = (opDict["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let rawID, rawID.count > OutcomeCard.Limits.metadataOpID {
                recordIssue(index, "id longer than \(OutcomeCard.Limits.metadataOpID) characters")
                continue
            }
            let id = rawID
            let rawText = (opDict["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // A ceiling, cut before dispatch, so first dispatch and replay see the same op.
            let text = rawText.map { FactStoreDocument.capped($0, to: FactStoreDocument.Caps.productIntent).0 }
            // Bound once here: a path cut later would fail `resolveSource` and downgrade provenance on replay.
            let (cappedSource, _) = FactStoreDocument.capped(source, to: OutcomeCard.Limits.metadataOpSource)
            ops.append(MetadataOp(kind: kind, field: field, id: id, text: text, source: cappedSource))
        }

        return (ops, issues)
    }

    /// Downgrades `.verifiedByEvidence` unless every citation (12+ normalized chars) appears verbatim.
    /// Short citations match anything. Under-claiming beats over-claiming when evidence fell past the 60k tail cap.
    static func verifyEvidence(_ digest: Digest, against trajectory: String) -> Digest {
        let normalizedTrajectory = normalizeForMatching(trajectory)

        var unverified: [String] = []
        for citation in digest.evidence {
            let normalizedCitation = normalizeForMatching(citation)
            guard normalizedCitation.count >= 12, normalizedTrajectory.contains(normalizedCitation) else {
                unverified.append(citation)
                continue
            }
        }

        var result = digest
        result.evidenceUnverified = unverified

        if result.verificationStatus == .verifiedByEvidence, digest.evidence.isEmpty || !unverified.isEmpty {
            result.verificationStatus = .claimedWithoutEvidence
        }

        return result
    }

    private static func normalizeForMatching(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
    }

    private static func prompt(for trajectory: String) -> String {
        """
        You are producing a short, honest after-action digest of ONE agent turn, for a human who was not watching it happen.

        Below, inside <transcript>...</transcript>, is that turn's conversation: the user's brief and everything the agent said and did in response, including tool calls and their results. Some content may have been trimmed for length; trimming is marked in the text itself where it happened.

        Read the transcript and produce a JSON object matching the required schema:

        - summary: one or two sentences on what actually happened in this turn.
        - changes: concrete, specific changes made (files edited, commands run, decisions taken). If nothing was changed — the turn only read or investigated — say that plainly as the one entry, rather than leaving the list empty.
        - verification: what was actually checked to confirm the work is correct, in plain language. If nothing was verified, say so explicitly — do not imply verification happened if it did not.
        - next_steps: what should happen next, if anything. If there is genuinely nothing pending, say so as the one entry.
        - blockers: anything that stopped or limited the work. If there were none, say so as the one entry.
        - completion_status: one of completed, partial, failed, interrupted, unknown — your honest read of whether the turn's own goal was reached.
        - verification_status: one of verified_by_evidence, claimed_without_evidence, not_verified. Use verified_by_evidence ONLY when the transcript itself shows a check actually running and passing (e.g. a test command and its output). Use claimed_without_evidence when the turn asserts success but the transcript does not show a check. Use not_verified when no verification was attempted at all.
        - evidence: a list of exact, verbatim substrings COPIED FROM THE TRANSCRIPT ABOVE that support your verification and completion_status claims — not summaries or paraphrases of them. Every element must be text a reader could Cmd-F and find in the transcript. If verification_status is not verified_by_evidence, evidence should still cite whatever specifically led you to that status (e.g. the absence of a test run, an error message).
        - metadata_ops: OPTIONAL, and usually empty. A list of proposed edits to this repo's durable project memory — a small, separate store of facts that outlives any single turn. Each entry has: kind (one of add, amend, retire), field (which part of the project memory this touches — e.g. architecture, keyDecisions, invariants, openQuestions), id (the existing entry's id — required for amend and retire, omit for add), text (the new or updated fact — omit for retire, where the reason for retiring belongs instead), and source (a file path, optionally with :line, or a commit sha in this repo that backs the fact).

        Propose a metadata_ops entry ONLY when this turn established something that will genuinely still matter next month and is not something you would expect to already be obvious or already recorded — a real architectural decision, a load-bearing constraint, an invariant, an open question worth tracking later. Fixing a bug, a typo, or any change scoped to just this turn's own work changes nothing about the project's durable memory and does not belong here. An empty metadata_ops array is the expected, common answer — do not manufacture an entry just to fill the field.

        Every array must have at least one entry, and every string must be non-empty — this rule applies to summary/changes/verification/next_steps/blockers/evidence, not to metadata_ops, which may legitimately be empty or absent. Do not pad with filler — every claim you make should be something the transcript actually supports.

        <transcript>
        \(trajectory)
        </transcript>
        """
    }

    /// `parseDigest(from:)` re-checks these rules; the schema is advisory to the model.
    private static let schemaJSON: String = {
        let schema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "summary", "changes", "verification", "next_steps", "blockers",
                "completion_status", "verification_status", "evidence",
            ],
            "properties": [
                "summary": ["type": "string", "minLength": 1],
                "changes": [
                    "type": "array", "minItems": 1,
                    "items": ["type": "string", "minLength": 1],
                ],
                "verification": ["type": "string", "minLength": 1],
                "next_steps": [
                    "type": "array", "minItems": 1,
                    "items": ["type": "string", "minLength": 1],
                ],
                "blockers": [
                    "type": "array", "minItems": 1,
                    "items": ["type": "string", "minLength": 1],
                ],
                "completion_status": [
                    "type": "string",
                    "enum": ["completed", "partial", "failed", "interrupted", "unknown"],
                ],
                "verification_status": [
                    "type": "string",
                    "enum": ["verified_by_evidence", "claimed_without_evidence", "not_verified"],
                ],
                "evidence": [
                    "type": "array", "minItems": 1,
                    "items": ["type": "string", "minLength": 1],
                ],
                // Optional; `metadata_op_issues` is produced on Canvas's side, never asked of the model.
                "metadata_ops": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "kind": ["type": "string", "enum": ["add", "amend", "retire"]],
                            "field": ["type": "string", "minLength": 1],
                            "id": ["type": ["string", "null"]],
                            "text": ["type": ["string", "null"]],
                            "source": ["type": "string", "minLength": 1],
                        ],
                        "required": ["kind", "field", "source"],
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
