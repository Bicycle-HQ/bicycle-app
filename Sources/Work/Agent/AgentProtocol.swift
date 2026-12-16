import Base
import Runtime
import KnowledgeBase
import Foundation

// The stdin protocol for a headless `claude` run, as observed on CLI 2.1.247 (`--permission-prompt-tool` is undocumented).
// Permission questions go to the person in real time, never blanket-accepted.
public enum AgentProtocol {

    public enum Event: Sendable, Equatable {
        /// The agent wants to use a tool and is BLOCKED until it is answered.
        case permissionRequest(PermissionRequest)
        case activity(String)
        case result(Data)
        case other
    }

    // MARK: - What Canvas sends

    /// `hooks` must be present; Canvas installs no hooks over this channel.
    public static func initializeRequest(id: String = "init-1") -> String {
        line([
            "type": "control_request",
            "request_id": id,
            "request": ["subtype": "initialize", "hooks": [String: String]()],
        ])
    }

    public static func userMessage(_ text: String) -> String {
        line([
            "type": "user",
            "message": ["role": "user", "content": text],
        ])
    }

    /// Takes the whole request so `updatedInput` can never come from a different request than the id.
    public static func permissionResponse(
        to request: PermissionRequest, decision: PermissionDecision
    ) -> String {
        var inner: [String: Any]
        switch decision {
        case .allow:
            inner = ["behavior": "allow", "updatedInput": request.input.jsonValue]
        case let .allowWithSuggestion(suggestion):
            // Handing back the CLI's own suggestion is the standing grant ("allow all edits this session").
            inner = [
                "behavior": "allow",
                "updatedInput": request.input.jsonValue,
                "updatedPermissions": [suggestion.payload.jsonValue],
            ]
        case let .answered(answers):
            // CLI 2.1.333 admits `answers` (question text → answer) beside the shown fields, which must not change.
            var input = request.input.storage
            input["answers"] = answers
            inner = ["behavior": "allow", "updatedInput": input]
        case let .deny(reason):
            inner = ["behavior": "deny", "message": reason]
        }
        return line([
            "type": "control_response",
            // `success` describes delivery, not the decision: a deny is a successful answer.
            "response": ["subtype": "success", "request_id": request.requestID, "response": inner],
        ])
    }

    // MARK: - What the CLI sends

    public static func decode(line: String) -> Event {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .other }

        switch object["type"] as? String {
        case "control_request":
            guard let request = object["request"] as? [String: Any],
                  request["subtype"] as? String == "can_use_tool",
                  let requestID = object["request_id"] as? String,
                  let parsed = PermissionRequest(requestID: requestID, request: request)
            else { return .other }
            return .permissionRequest(parsed)
        case "result":
            return .result(data)
        default:
            // Shared with the non-interactive path so both lanes describe a run the same way.
            guard let sentence = LookupActivity.describe(claudeLine: trimmed) else { return .other }
            return .activity(sentence)
        }
    }

    // MARK: - Encoding

    /// No `.prettyPrinted`: a newline would end the message early. `sortedKeys` only for tests.
    private static func line(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            // Unreachable; an empty line is ignored by the CLI.
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - The request

/// `input` stays parsed because `PermissionPolicy` reads `file_path` and `command` from it.
public struct PermissionRequest: Sendable, Equatable {
    public let requestID: String
    public let toolName: String
    public let displayName: String
    /// Sent back as `updatedInput`; the CLI runs exactly this.
    public let input: JSONObject
    public let description: String
    public let suggestions: [PermissionSuggestion]
    public let toolUseID: String

    public init(requestID: String, toolName: String, displayName: String, input: JSONObject,
                description: String, suggestions: [PermissionSuggestion], toolUseID: String) {
        self.requestID = requestID
        self.toolName = toolName
        self.displayName = displayName
        self.input = input
        self.description = description
        self.suggestions = suggestions
        self.toolUseID = toolUseID
    }

    init?(requestID: String, request: [String: Any]) {
        guard let toolName = request["tool_name"] as? String else { return nil }
        self.requestID = requestID
        self.toolName = toolName
        displayName = (request["display_name"] as? String) ?? toolName
        input = JSONObject(request["input"] as? [String: Any] ?? [:])
        description = (request["description"] as? String) ?? ""
        suggestions = (request["permission_suggestions"] as? [[String: Any]] ?? [])
            .map(PermissionSuggestion.init)
        toolUseID = (request["tool_use_id"] as? String) ?? ""
    }

    public func string(_ key: String) -> String? { input.string(key) }
}

/// A standing grant the CLI offered; kept whole so Canvas never invents a grant.
public struct PermissionSuggestion: Sendable, Equatable {
    public let type: String
    public let mode: String?
    public let destination: String?
    let payload: JSONObject

    init(_ object: [String: Any]) {
        type = (object["type"] as? String) ?? ""
        mode = object["mode"] as? String
        destination = object["destination"] as? String
        payload = JSONObject(object)
    }

    /// Whether accepting this stops the CLI asking about edits for the rest of the run.
    /// `PermissionBroker` remembers it per run so Canvas's policy agrees with the CLI.
    public var grantsEdits: Bool { type == "setMode" && mode == "acceptEdits" }

    public var label: String {
        grantsEdits ? "Allow all edits" : "Allow"
    }
}

public enum PermissionDecision: Sendable, Equatable {
    case allow
    case allowWithSuggestion(PermissionSuggestion)
    /// The person answered an `AskUserQuestion`: question text → answer.
    case answered([String: String])
    /// Refuse, with a reason the run's transcript will carry in
    /// `permission_denials`.
    case deny(reason: String)
}

// MARK: - A sendable JSON object

/// Arbitrary tool-input JSON that must round-trip unchanged. Sendable is safe: `storage` is immutable `JSONSerialization` output.
public struct JSONObject: @unchecked Sendable, Equatable {
    let storage: [String: Any]

    public init(_ storage: [String: Any]) { self.storage = storage }

    public func string(_ key: String) -> String? { storage[key] as? String }

    /// Compared through `NSDictionary`, which knows how to walk nested JSON
    /// values; `[String: Any]` has no `==` of its own.
    public static func == (lhs: JSONObject, rhs: JSONObject) -> Bool {
        NSDictionary(dictionary: lhs.storage).isEqual(to: rhs.storage)
    }
}

extension JSONObject {
    var jsonValue: Any { storage }
}
