import Base
import Runtime
import KnowledgeBase
import Foundation

/// Each agent CLI reports its own MCP servers and tools; Canvas never becomes an MCP client.
extension ConnectedAppsListing {

    public struct Report: Sendable, Equatable, Codable {
        public var entries: [Entry]
        public var checkedAt: Date
        public var reportsTools: Bool

        public init(entries: [Entry], checkedAt: Date, reportsTools: Bool) {
            self.entries = entries
            self.checkedAt = checkedAt
            self.reportsTools = reportsTools
        }
    }

    public enum Probe: Sendable, Equatable {
        case claudeInit
        case codexAppServer
        case cursorListTools
        case listCommand([String])
        case none
    }

    public static func probe(for id: HarnessID) -> Probe {
        switch id {
        case .claude: .claudeInit
        case .codex: .codexAppServer
        case .cursor: .cursorListTools
        default: checkArguments(for: id).map(Probe.listCommand) ?? .none
        }
    }

    // MARK: - Claude

    /// The app stops it at the init event, before the model runs.
    public static let claudeProbeArguments = [
        "-p", "ok", "--output-format", "stream-json", "--verbose", "--model", "haiku",
        "--no-session-persistence", "--settings", #"{"disableAllHooks":true}"#,
    ]

    public static func parseClaudeInit(_ line: String) -> [Entry]? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              object["type"] as? String == "system", object["subtype"] as? String == "init" else {
            return nil
        }
        let servers = (object["mcp_servers"] as? [[String: Any]]) ?? []
        let tools = ((object["tools"] as? [String]) ?? []).filter { $0.hasPrefix("mcp__") }
        // Tool names replace characters outside [A-Za-z0-9_-] in the server name with "_"; longest
        // prefix wins.
        let prefixes: [(raw: String, prefix: String)] = servers.compactMap { server in
            guard let name = server["name"] as? String else { return nil }
            return (name, "mcp__" + claudeToolPrefix(name) + "__")
        }
        var toolsByServer: [String: [String]] = [:]
        for tool in tools {
            let match = prefixes.filter { tool.hasPrefix($0.prefix) }.max { $0.prefix.count < $1.prefix.count }
            guard let match else { continue }
            toolsByServer[match.raw, default: []].append(String(tool.dropFirst(match.prefix.count)))
        }
        var entries: [Entry] = []
        for server in servers {
            guard let raw = server["name"] as? String else { continue }
            let status: Status?
            switch server["status"] as? String {
            case "connected": status = .connected
            case "needs-auth": status = .needsAuthentication
            case "failed": status = .failed
            case "pending": status = .starting
            case "disabled": continue
            default: status = nil
            }
            let found = toolsByServer[raw]?.sorted()
            let name = claudeDisplayName(raw)
            guard !name.isEmpty, !entries.contains(where: { $0.name == name }) else { continue }
            entries.append(Entry(name: name, status: status,
                                 tools: found ?? (status == .connected ? [] : nil)))
        }
        return entries
    }

    static func claudeToolPrefix(_ name: String) -> String {
        String(name.unicodeScalars.map { scalar -> Character in
            let allowed = CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII
                || scalar == "_" || scalar == "-"
            return allowed ? Character(scalar) : "_"
        })
    }

    // MARK: - Codex

    /// Field names from `codex app-server generate-json-schema` (codex-cli 0.163.0).
    public struct CodexStatusConversation: Sendable {
        public static let arguments = ["app-server"]

        public enum Step: Sendable, Equatable {
            case wait
            case send([String])
            case finished([Entry])
            case failed(String)
        }

        private var entries: [Entry] = []
        private var listID = 1
        private var pages = 0

        public init() {}

        public func opening() -> [String] {
            [Self.line(["id": 1, "method": "initialize",
                        "params": ["clientInfo": ["name": "canvas", "version": "1"]]])]
        }

        public mutating func receive(_ line: String) -> Step {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["method"] == nil, let id = object["id"] as? Int else { return .wait }
            if let error = object["error"] as? [String: Any] {
                let message = (error["message"] as? String) ?? "an error"
                return .failed("Codex answered with \(message).")
            }
            if id == 1 {
                return .send([Self.line(["method": "initialized"]), nextRequest(cursor: nil)])
            }
            guard id == listID, let result = object["result"] as? [String: Any] else { return .wait }
            for server in (result["data"] as? [[String: Any]]) ?? [] {
                if let entry = Self.entry(server), !entries.contains(where: { $0.name == entry.name }) {
                    entries.append(entry)
                }
            }
            if let cursor = result["nextCursor"] as? String, !cursor.isEmpty, pages < 20 {
                return .send([nextRequest(cursor: cursor)])
            }
            return .finished(entries)
        }

        private mutating func nextRequest(cursor: String?) -> String {
            listID += 1
            pages += 1
            var params: [String: Any] = ["detail": "toolsAndAuthOnly"]
            if let cursor { params["cursor"] = cursor }
            return Self.line(["id": listID, "method": "mcpServerStatus/list", "params": params])
        }

        static func entry(_ server: [String: Any]) -> Entry? {
            guard let name = server["name"] as? String, !name.isEmpty else { return nil }
            let runtime = server["runtimeStatus"] as? String
            if runtime == "disabled" { return nil }
            if let error = server["toolsError"] as? String, !error.isEmpty {
                let auth = server["authStatus"] as? String == "notLoggedIn"
                    || error.lowercased().contains("authoriz")
                return Entry(name: name, status: auth ? .needsAuthentication : .failed)
            }
            let tools = ((server["tools"] as? [String: Any]) ?? [:]).keys.sorted()
            let status: Status
            switch runtime {
            case "authenticationRequired": status = .needsAuthentication
            case "failed", "cancelled": status = .failed
            case "starting", "notStarted": status = .starting
            default: status = .connected
            }
            return Entry(name: name, status: status, tools: tools)
        }

        static func line(_ object: [String: Any]) -> String {
            var message = object
            message["jsonrpc"] = "2.0"
            let data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - Cursor

    public static let cursorListArguments = ["mcp", "list"]

    public static func cursorListToolsArguments(_ server: String) -> [String] {
        ["mcp", "list-tools", server]
    }

    /// Parses `<name>: <status>` lines; `nil` when nothing reads as a server and the output does not
    /// say there are none.
    public static func parseCursorMCPList(_ output: String) -> [Entry]? {
        let text = HarnessModelListing.strippingEscapes(output)
        var entries: [Entry] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.range(of: ": ") else { continue }
            let name = String(line[..<colon.lowerBound])
            let rest = line[colon.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            let status: Status
            if rest == "ready" { status = .connected }
            else if rest == "requires_authentication" { status = .needsAuthentication }
            else if rest == "loading" { status = .starting }
            else if rest == "disabled" { continue }
            else if rest.hasPrefix("not loaded") { status = .needsApproval }
            else if rest.hasPrefix("error") { status = .failed }
            else { continue }
            if !name.isEmpty, !entries.contains(where: { $0.name == name }) {
                entries.append(Entry(name: name, status: status))
            }
        }
        if entries.isEmpty, !text.lowercased().contains("no mcp servers") { return nil }
        return entries
    }

    /// Parses a `Tools for <name> (<n>):` header, then `- <tool> (<arguments>)` lines; `nil` without
    /// the header.
    public static func parseCursorListTools(_ output: String) -> [String]? {
        let text = HarnessModelListing.strippingEscapes(output)
        guard text.contains("Tools for ") else { return nil }
        var tools: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- ") else { continue }
            var name = String(line.dropFirst(2))
            if let paren = name.range(of: " (") { name = String(name[..<paren.lowerBound]) }
            name = name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { tools.append(name) }
        }
        return tools.sorted()
    }
}
