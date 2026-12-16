import Foundation

/// Which background agent runs a brief. A value, not a closed enum: a harness is added by registering an adapter.
/// Persisted as one bare string and must read every older file:
/// - legacy `"code"`, `"web"`, `"mcp"` decode as `.claude`; encoding never produces them;
/// - any other non-empty string decodes as itself (an unregistered one fails with `harnessUnavailable`);
/// - an empty string is a decoding failure.
public struct HarnessID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral,
                         CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    /// Forked from or resuming the board's session, with the user's own permissions and tools.
    public static let claude: HarnessID = "claude"
    /// Sandboxed by the board's `CodexSandboxMode`; resumes the board's Codex thread when it has one.
    public static let codex: HarnessID = "codex"
    public static let opencode: HarnessID = "opencode"
    public static let pi: HarnessID = "pi"
    /// `agent -p` / `cursor-agent -p`.
    public static let cursor: HarnessID = "cursor"

    /// Relative to home; nil when none is known.
    public var userSkillsFolder: String? {
        switch self {
        case .claude: ".claude/skills"
        case .codex, .pi, .opencode: ".agents/skills"
        default: nil
        }
    }

    static let legacyRawValues: [String: HarnessID] = ["code": .claude, "web": .claude, "mcp": .claude]

    /// Legacy verbs mapped. `nil` only for an empty string.
    public init?(persisted raw: String) {
        guard !raw.isEmpty else { return nil }
        self = Self.legacyRawValues[raw] ?? HarnessID(rawValue: raw)
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let id = HarnessID(persisted: raw) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "empty harness id"
            ))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public init(_ other: HarnessID) { self = other }

    public var lookupVerb: HarnessID { self }
}
