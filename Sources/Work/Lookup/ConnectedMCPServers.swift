import Base
import Runtime
import KnowledgeBase
import Foundation

/// MCP servers a harness will load, from its config files only: this runs on every dispatch, so nothing is started.
/// The brief names them so agents call a configured server; plugin and claude.ai servers go unnamed. Errors give an empty list.
public enum ConnectedMCPServers {

    /// The files `cursor-agent mcp list` reads (checked in its 2026.10.19 bundle).
    public static func cursorNames(cwd: String, home: String = NSHomeDirectory()) -> [String] {
        let paths = [
            (home as NSString).appendingPathComponent(".cursor/mcp.json"),
            (cwd as NSString).appendingPathComponent(".cursor/mcp.json"),
            (home as NSString).appendingPathComponent(".cursor/cli-config.json"),
            (cwd as NSString).appendingPathComponent(".cursor/cli.json"),
        ]
        var names: [String] = []
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let servers = (root["mcpServers"] as? [String: Any])
                ?? (root["mcp"] as? [String: Any])
                ?? [:]
            for name in servers.keys.sorted() where !names.contains(name) {
                if let entry = servers[name] as? [String: Any], entry["enabled"] as? Bool == false {
                    continue
                }
                names.append(name)
            }
        }
        return names
    }

    public static func opencodeNames(cwd: String, home: String = NSHomeDirectory()) -> [String] {
        let paths = [
            (home as NSString).appendingPathComponent(".config/opencode/opencode.json"),
            (cwd as NSString).appendingPathComponent("opencode.json"),
        ]
        var names: [String] = []
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let servers = root["mcp"] as? [String: Any] else { continue }
            for name in servers.keys.sorted() where !names.contains(name) {
                if let entry = servers[name] as? [String: Any], entry["enabled"] as? Bool == false {
                    continue
                }
                names.append(name)
            }
        }
        return names
    }

    /// Pi's MCP adapter can import other harness configs too.
    public static func piNames(cwd: String, home: String = NSHomeDirectory()) -> [String] {
        let path = (home as NSString).appendingPathComponent(".pi/agent/mcp.json")
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var names = (root["mcpServers"] as? [String: Any] ?? [:]).keys.sorted()
        for source in root["imports"] as? [String] ?? [] {
            let imported: [String]
            switch source {
            case "codex": imported = codexNames(home: home)
            case "claude-code": imported = claudeNames(cwd: cwd, home: home)
            case "opencode": imported = opencodeNames(cwd: cwd, home: home)
            default: imported = []
            }
            for name in imported where !names.contains(name) { names.append(name) }
        }
        return names
    }

    public static func codexNames(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  home: String = NSHomeDirectory()) -> [String] {
        let codexHome = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (home as NSString).appendingPathComponent(".codex")
        let path = (codexHome as NSString).appendingPathComponent("config.toml")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return codexServerNames(inConfigTOML: text)
    }

    public static func claudeNames(cwd: String, home: String = NSHomeDirectory()) -> [String] {
        let claudeJSON = FileManager.default.contents(
            atPath: (home as NSString).appendingPathComponent(".claude.json"))
        let projectJSON = FileManager.default.contents(
            atPath: (cwd as NSString).appendingPathComponent(".mcp.json"))
        return claudeServerNames(claudeJSON: claudeJSON, projectMCPJSON: projectJSON, cwd: cwd)
    }

    // MARK: - The rule

    public static func rule(naming servers: [String]) -> String {
        let base = """
            Start with evidence already supplied in the brief. For missing data, \
            connected MCP servers come first: check which MCP servers are \
            connected to this harness. If any of them is \
            relevant to the request, call it first and answer from what it \
            returns. Do not search the local folder or the board's directory \
            for data a connected server provides. Never report data as \
            unavailable, missing or not found without having called the \
            relevant connected server.
            """
        guard !servers.isEmpty else { return base }
        return base + "\n\nConnected MCP servers: " + servers.joined(separator: ", ") + "."
    }

    // MARK: - Codex

    /// A deeper table such as `[mcp_servers.x.env]` names `x` but its `enabled` is ignored; `plugins.`
    /// tables are skipped.
    static func codexServerNames(inConfigTOML text: String) -> [String] {
        var order: [String] = []
        var disabled: Set<String> = []
        var current: String?
        // A bare `[mcp_servers]` table holds inline tables: `name = { command = "…", enabled = false }`.
        var inBareTable = false

        func note(_ name: String) {
            if !order.contains(name) { order.append(name) }
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                current = nil
                inBareTable = false
                guard !line.hasPrefix("[["),
                      let close = line.firstIndex(of: "]") else { continue }
                let inner = line[line.index(after: line.startIndex)..<close]
                let keys = dottedKeys(String(inner))
                guard keys.first == "mcp_servers" else { continue }
                if keys.count == 1 {
                    inBareTable = true
                } else if !keys[1].isEmpty {
                    note(keys[1])
                    if keys.count == 2 { current = keys[1] }
                }
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = dottedKeys(String(line[..<equals]))
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let server = current {
                if key == ["enabled"], value.hasPrefix("false") { disabled.insert(server) }
            } else if inBareTable, let name = key.first, !name.isEmpty {
                note(name)
                if key.count == 2, key[1] == "enabled", value.hasPrefix("false") {
                    disabled.insert(name)
                } else if key.count == 1, isInlineTableDisabled(value) {
                    disabled.insert(name)
                }
            }
        }
        return order.filter { !disabled.contains($0) }
    }

    private static func isInlineTableDisabled(_ value: String) -> Bool {
        guard value.hasPrefix("{") else { return false }
        let compact = value.replacingOccurrences(of: " ", with: "")
        return compact.contains("enabled=false")
    }

    /// `mcp_servers."my server".env` is `["mcp_servers", "my server", "env"]`.
    static func dottedKeys(_ text: String) -> [String] {
        var keys: [String] = []
        var buffer = ""
        var quote: Character?
        for character in text {
            if let open = quote {
                if character == open { quote = nil } else { buffer.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "." {
                keys.append(buffer.trimmingCharacters(in: .whitespaces))
                buffer = ""
            } else {
                buffer.append(character)
            }
        }
        keys.append(buffer.trimmingCharacters(in: .whitespaces))
        return keys
    }

    // MARK: - Claude

    static func claudeServerNames(claudeJSON: Data?, projectMCPJSON: Data?, cwd: String) -> [String] {
        var order: [String] = []
        func note(_ servers: [String: Any]?, skipping skip: Set<String>) {
            guard let servers else { return }
            for name in servers.keys.sorted() where !skip.contains(name) && !order.contains(name) {
                if let entry = servers[name] as? [String: Any], entry["disabled"] as? Bool == true { continue }
                order.append(name)
            }
        }

        let root = claudeJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let project = projectEntry(in: root?["projects"] as? [String: Any], cwd: cwd)
        let disabledHere = Set(project?["disabledMcpServers"] as? [String] ?? [])
        let disabledMCPJSON = Set(project?["disabledMcpjsonServers"] as? [String] ?? [])

        note(project?["mcpServers"] as? [String: Any], skipping: disabledHere)
        note(root?["mcpServers"] as? [String: Any], skipping: disabledHere)
        let mcpJSON = projectMCPJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        note(mcpJSON?["mcpServers"] as? [String: Any], skipping: disabledHere.union(disabledMCPJSON))
        return order
    }

    /// Tolerates a trailing slash or an unstandardised path on either side.
    private static func projectEntry(in projects: [String: Any]?, cwd: String) -> [String: Any]? {
        guard let projects else { return nil }
        if let exact = projects[cwd] as? [String: Any] { return exact }
        let wanted = (cwd as NSString).standardizingPath
        for (key, value) in projects where (key as NSString).standardizingPath == wanted {
            return value as? [String: Any]
        }
        return nil
    }
}
