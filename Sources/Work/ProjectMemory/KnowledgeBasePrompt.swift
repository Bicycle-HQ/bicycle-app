import Base
import KnowledgeBase
import CryptoKit
import Foundation

/// Mirrors `run.py` `CAPS`.
public struct KnowledgeBaseCaps: Sendable, Equatable {
    /// Claude `--max-turns`, the Pi extension's turn cap.
    public let turns: Int
    /// OpenCode agent `steps`.
    public let steps: Int
    /// Minutes of wall clock.
    public let minutes: Int
    public let budget: Int
    /// The turn by which the prompt asks the agent to stop exploring.
    public let stopBy: Int

    public var wallClock: TimeInterval { TimeInterval(minutes * 60) }

    public static func forMode(_ mode: KnowledgeBaseRunMode) -> KnowledgeBaseCaps {
        switch mode {
        case .full, .documents: KnowledgeBaseCaps(turns: 120, steps: 110, minutes: 45, budget: 80, stopBy: 60)
        case .patch: KnowledgeBaseCaps(turns: 60, steps: 55, minutes: 20, budget: 40, stopBy: 30)
        }
    }

    public static let repair = KnowledgeBaseCaps(turns: 3, steps: 3, minutes: 5, budget: 1, stopBy: 1)
}

/// Ported from `internal/evals/kb-oneshot/prompt-*.md` and `schema.json`; the text is in `KnowledgeBasePromptText.swift`.
public enum KnowledgeBasePrompt {
    static var schemaObject: [String: Any] {
        // The text is a constant, so this cannot fail.
        (try? JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any]) ?? [:]
    }

    /// First 12 hex of the SHA-256 of every template and the schema.
    public static let version: String = {
        let text = [fullTemplate, patchTemplate, documentsTemplate, schema, graphHowBash, graphHowCodex, graphHowPi, readHowCode, readHowDocuments]
            .joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }()

    /// Codex's privacy sentence is not added here; the runner appends it to stdin.
    public static func render(mode: KnowledgeBaseRunMode, harness: HarnessID, repo: String,
                              fields: [String: String] = [:]) -> String {
        var values = fields
        values["repo"] = repo
        values["budget"] = budgetText(harness: harness, mode: mode)
        values["stop_line"] = "By about turn \(KnowledgeBaseCaps.forMode(mode).stopBy), stop exploring and return the answer with what you have."
        values["answer_rule"] = answerRule(harness: harness)
        values["graph_how"] = harness == .pi ? graphHowPi : harness == .codex ? graphHowCodex : graphHowBash
        values["graph_quoting"] = harness == .pi ? quotingPi : quotingBash
        if mode == .patch {
            // The read step holds placeholders of its own, so it is filled before the template.
            values["read_how"] = fill(values["read_how"] ?? readHowCode, values)
        }
        let template = switch mode {
        case .full: fullTemplate
        case .patch: patchTemplate
        case .documents: documentsTemplate
        }
        return fill(template, values)
    }

    /// Lets a recent-sessions list tell a knowledge base run from the person's own session.
    public static let openings = [fullTemplate, patchTemplate, documentsTemplate, repairTemplate]

    public static func repair(errors: [String], broken: String) -> String {
        fill(repairTemplate, ["errors": errors.prefix(40).map { "- \($0)" }.joined(separator: "\n"),
                              "schema": schema, "broken": broken])
    }

    static func budgetText(harness: HarnessID, mode: KnowledgeBaseRunMode) -> String {
        let caps = KnowledgeBaseCaps.forMode(mode)
        let hard: String = switch harness {
        case .claude, .pi:
            "the run stops hard at \(caps.turns) turns, and a run stopped that way loses its answer"
        case .opencode:
            "the run is cut at \(caps.steps) steps"
        default:
            "the run is stopped after \(caps.minutes) minutes, and a run stopped that way loses its answer"
        }
        return "You have a budget of about \(caps.budget) turns (rounds of tool calls); \(hard). Every turn "
            + "re-reads the whole conversation, so fewer, richer calls are what make the run fast. When two calls "
            + "do not depend on each other, make them in the same turn."
    }

    static func answerRule(harness: HarnessID) -> String {
        if harness == .claude || harness == .codex {
            return "- Return the JSON object as your final structured answer."
        }
        return "- Your final message is the JSON object only: no text before or after it and no code fence. "
            + "It must match this JSON schema:\n\n```json\n" + schema + "\n```"
    }

    /// One pass, so a value that holds `{…}` is never filled; an unknown key stays as written.
    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = ""
        var rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            let after = rest[rest.index(after: open)...]
            if let close = after.firstIndex(of: "}"),
               let value = values[String(after[..<close])] {
                out += value
                rest = after[after.index(after: close)...]
            } else {
                out += "{"
                rest = after
            }
        }
        out += rest
        return out
    }
}
