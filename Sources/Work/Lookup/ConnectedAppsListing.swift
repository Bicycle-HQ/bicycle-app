import Base
import Runtime
import KnowledgeBase
import Foundation

/// MCP servers per harness for the Connected apps page. Config-file names show at once; the slow CLI list
/// (it connects to every server) replaces them when it succeeds. Parses only; the app runs the commands.
public enum ConnectedAppsListing {

    public enum Status: String, Sendable, Equatable, Codable {
        case connected
        case needsAuthentication
        case failed
        /// Listed by a CLI that does not check health (Codex).
        case configured
        /// Claude's `pending`, Cursor's `loading`.
        case starting
        case needsApproval

        public var displayWord: String {
            switch self {
            case .connected: "connected"
            case .needsAuthentication: "needs sign-in"
            case .failed: "failed"
            case .configured: "configured"
            case .starting: "starting"
            case .needsApproval: "needs approval"
            }
        }
    }

    public struct Entry: Sendable, Equatable, Hashable, Codable {
        public let name: String
        /// `nil` for a config-file name: nothing is known yet.
        public let status: Status?
        public let tools: [String]?

        public init(name: String, status: Status? = nil, tools: [String]? = nil) {
            self.name = name
            self.status = status
            self.tools = tools
        }
    }

    public struct Listing: Sendable, Equatable {
        public enum Check: Sendable, Equatable {
            case running
            case done
            case failed(String)
        }

        public var entries: [Entry]
        public var check: Check?

        public init(entries: [Entry], check: Check?) {
            self.entries = entries
            self.check = check
        }
    }

    public static func checkArguments(for id: HarnessID) -> [String]? {
        switch id {
        case .claude: ["mcp", "list"]
        case .codex: ["mcp", "list", "--json"]
        case .opencode: ["mcp", "list"]
        default: nil
        }
    }

    public static func fileEntries(for id: HarnessID, cwd: String,
                                   home: String = NSHomeDirectory()) -> [Entry] {
        let names: [String]
        switch id {
        case .claude: names = ConnectedMCPServers.claudeNames(cwd: cwd, home: home)
        case .codex: names = ConnectedMCPServers.codexNames(home: home)
        case .opencode: names = ConnectedMCPServers.opencodeNames(cwd: cwd, home: home)
        case .cursor: names = ConnectedMCPServers.cursorNames(cwd: cwd, home: home)
        case .pi: names = ConnectedMCPServers.piNames(cwd: cwd, home: home)
        default: names = []
        }
        return names.map { Entry(name: $0) }
    }

    public static func interpret(_ id: HarnessID,
                                 run: HarnessModelListing.Run) -> Result<[Entry], CheckFailure> {
        switch run {
        case .notInstalled:
            return .failure(CheckFailure("The check could not start."))
        case .timedOut:
            return .failure(CheckFailure("The check did not finish in time."))
        case let .exited(status, output):
            guard status == 0 else {
                return .failure(CheckFailure("The check exited with status \(status)."))
            }
            let entries: [Entry]?
            switch id {
            case .claude: entries = parseClaudeMCPList(output)
            case .codex: entries = parseCodexMCPListJSON(Data(output.utf8))
            case .opencode: entries = parseOpenCodeMCPList(output)
            default: entries = nil
            }
            guard let entries else {
                return .failure(CheckFailure("The check printed nothing Bicycle could read."))
            }
            // An empty list is believed only when the CLI says there are no servers; otherwise the
            // format may have changed.
            if entries.isEmpty, id != .codex, !output.lowercased().contains("no mcp servers") {
                return .failure(CheckFailure("The check printed nothing Bicycle could read."))
            }
            return .success(entries)
        }
    }

    public struct CheckFailure: Error, Sendable, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    // MARK: - Parsers

    /// Status is the last ` - ✔ `, ` - ! ` or ` - ✘ ` marker, since a command or error can contain " - ".
    /// `!` can also mean a tools fetch timeout, read as failed.
    public static func parseClaudeMCPList(_ output: String) -> [Entry] {
        let markers: [(String, Status)] = [
            (" - ✔ ", .connected), (" - ! ", .needsAuthentication), (" - ✘ ", .failed),
        ]
        var entries: [Entry] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let colon = line.range(of: ": ") else { continue }
            var found: (index: String.Index, status: Status)?
            for (marker, status) in markers {
                if let range = line.range(of: marker, options: .backwards),
                   found.map({ range.lowerBound > $0.index }) ?? true {
                    found = (range.lowerBound, status)
                }
            }
            guard var found, found.index > colon.lowerBound else { continue }
            if found.status == .needsAuthentication,
               !line[found.index...].lowercased().contains("auth") {
                found.status = .failed
            }
            let name = claudeDisplayName(String(line[..<colon.lowerBound]))
            let entry = Entry(name: name, status: found.status)
            if !name.isEmpty, !entries.contains(entry) { entries.append(entry) }
        }
        return entries
    }

    /// `claude.ai Gmail` reads as `Gmail`; `plugin:linear:linear` as `linear`.
    static func claudeDisplayName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("claude.ai ") { name = String(name.dropFirst("claude.ai ".count)) }
        if name.hasPrefix("plugin:"), let last = name.split(separator: ":").last {
            name = String(last)
        }
        return name
    }

    /// A server with `enabled` false is left out; `nil` when the output is not an array.
    public static func parseCodexMCPListJSON(_ data: Data) -> [Entry]? {
        guard let servers = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        var entries: [Entry] = []
        for server in servers {
            guard let name = server["name"] as? String, !name.isEmpty,
                  server["enabled"] as? Bool != false else { continue }
            let entry = Entry(name: name, status: .configured)
            if !entries.contains(entry) { entries.append(entry) }
        }
        return entries
    }

    /// After colour codes are stripped, servers are `●  ✓|✗ <name> <status>` lines; indented `│` lines
    /// are skipped.
    public static func parseOpenCodeMCPList(_ output: String) -> [Entry] {
        var entries: [Entry] = []
        for rawLine in HarnessModelListing.strippingEscapes(output).split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("●") else { continue }
            let words = line.dropFirst().split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2 else { continue }
            let status: Status
            switch words[0] {
            case "✓": status = .connected
            case "✗":
                let rest = words.dropFirst(2).joined(separator: " ").lowercased()
                status = rest.contains("auth") ? .needsAuthentication : .failed
            default: continue
            }
            let entry = Entry(name: words[1], status: status)
            if !entries.contains(entry) { entries.append(entry) }
        }
        return entries
    }
}
