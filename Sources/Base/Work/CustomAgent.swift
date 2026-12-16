import Foundation

/// An agent the person added in Settings, one JSON file per agent. Read-only until `editsAllowed`.
public struct CustomAgent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Agent Client Protocol: JSON-RPC over the agent's stdin and stdout.
        case acp
        /// A plain command line run once per brief.
        case cli
    }

    public enum Output: String, Codable, Sendable {
        /// The whole of stdout is the answer.
        case text
        /// One JSON object per line; `textPath` picks the answer from the last line that has it.
        case jsonLines = "json-lines"
    }

    /// From the file name, not the JSON; `custom.<slug>` is the harness id.
    public var slug: String = ""
    public var kind: Kind
    public var name: String
    public var command: String
    /// `{prompt}`, `{model}`, `{cwd}` and `{resume}` are filled per run; an empty value drops its argument and flag.
    public var args: [String]
    public var output: Output?
    /// Dot path such as `result` or `message.content.0.text`.
    public var textPath: String?
    /// Dot path to the session id the CLI prints, for resume.
    public var sessionPath: String?
    /// Added when a run resumes, e.g. `["--resume", "{resume}"]`.
    public var resumeArgs: [String]?
    public var models: [String]?
    /// Added unless `editsAllowed`.
    public var readOnlyArgs: [String]?
    public var editsAllowed: Bool
    /// What the ACP agent advertised the last time it started.
    public var loadSession: Bool?

    public init(slug: String, kind: Kind, name: String, command: String, args: [String] = [],
                output: Output? = nil, textPath: String? = nil, sessionPath: String? = nil,
                resumeArgs: [String]? = nil, models: [String]? = nil, readOnlyArgs: [String]? = nil,
                editsAllowed: Bool = false, loadSession: Bool? = nil) {
        self.slug = slug
        self.kind = kind
        self.name = name
        self.command = command
        self.args = args
        self.output = output
        self.textPath = textPath
        self.sessionPath = sessionPath
        self.resumeArgs = resumeArgs
        self.models = models
        self.readOnlyArgs = readOnlyArgs
        self.editsAllowed = editsAllowed
        self.loadSession = loadSession
    }

    enum CodingKeys: String, CodingKey {
        case kind, name, command, args, output, textPath, sessionPath, resumeArgs, models, readOnlyArgs,
             editsAllowed, loadSession
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        command = try c.decode(String.self, forKey: .command)
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        output = try c.decodeIfPresent(Output.self, forKey: .output)
        textPath = try c.decodeIfPresent(String.self, forKey: .textPath)
        sessionPath = try c.decodeIfPresent(String.self, forKey: .sessionPath)
        resumeArgs = try c.decodeIfPresent([String].self, forKey: .resumeArgs)
        models = try c.decodeIfPresent([String].self, forKey: .models)
        readOnlyArgs = try c.decodeIfPresent([String].self, forKey: .readOnlyArgs)
        editsAllowed = try c.decodeIfPresent(Bool.self, forKey: .editsAllowed) ?? false
        loadSession = try c.decodeIfPresent(Bool.self, forKey: .loadSession)
    }

    public static let idPrefix = "custom."

    public var id: HarnessID { HarnessID(rawValue: Self.idPrefix + slug) }

    /// Lowercase letters, digits and dashes: "Gemini CLI" is `gemini-cli`.
    public static func slug(for name: String) -> String {
        let parts = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return parts.joined(separator: "-")
    }
}

/// The agents the person added, as last loaded from disk. The registry, the roster and the spoken route read it.
public enum CustomAgents {
    public static let current = LiveValue<[CustomAgent]>([])

    public static func agent(for id: HarnessID) -> CustomAgent? {
        current.value.first { $0.id == id }
    }
}
