import Base
import Runtime
import Foundation

/// Reads the apps behind a Composio MCP server from `composio connections list`, using the CLI's own login.
/// Only slugs and counts are kept; account ids and aliases are never read.
public enum ComposioToolkits {

    public struct Toolkit: Sendable, Equatable, Hashable, Codable {
        public let slug: String
        public let activeAccounts: Int
        public let inactiveAccounts: Int

        public init(slug: String, activeAccounts: Int, inactiveAccounts: Int) {
            self.slug = slug
            self.activeAccounts = activeAccounts
            self.inactiveAccounts = inactiveAccounts
        }

        public var isConnected: Bool { activeAccounts > 0 }
        public var displayName: String { ComposioToolkits.displayName(slug: slug) }
    }

    public enum Reading: Sendable, Equatable {
        case toolkits(connected: [Toolkit], needsReconnecting: [Toolkit])
        case notInstalled
        case loggedOut
        case unreadable

        public var problemLine: String? {
            switch self {
            case .toolkits: nil
            case .notInstalled: "Install the Composio CLI to see which apps are connected."
            case .loggedOut: "Log in to the Composio CLI to see which apps are connected."
            case .unreadable: "Couldn't read Composio connections."
            }
        }

        public var appNames: [String] {
            guard case let .toolkits(connected, stale) = self else { return [] }
            return connected.map(\.displayName) + stale.map { $0.displayName + " (reconnect)" }
        }
    }

    /// Seconds; the CLI takes about 2.5 s.
    public static let timeout: TimeInterval = 10

    // MARK: - Which server is Composio

    public static func isComposio(serverName: String, composioURLNames: Set<String> = []) -> Bool {
        serverName.lowercased().contains("composio") || composioURLNames.contains(serverName)
    }

    /// File reads only; empty on any error.
    public static func serverNamesWithComposioURL(cwd: String, home: String = NSHomeDirectory()) -> Set<String> {
        var names = Set<String>()
        func scanJSON(_ path: String, keys: [String]) {
            guard let data = FileManager.default.contents(atPath: path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            var tables: [[String: Any]] = keys.compactMap { root[$0] as? [String: Any] }
            // `~/.claude.json` also keeps servers per project.
            if let projects = root["projects"] as? [String: Any] {
                for case let project as [String: Any] in projects.values {
                    if let servers = project["mcpServers"] as? [String: Any] { tables.append(servers) }
                }
            }
            for servers in tables {
                for (name, value) in servers {
                    guard let entry = value as? [String: Any] else { continue }
                    let url = (entry["url"] as? String) ?? (entry["serverUrl"] as? String)
                    if let url, isComposioURL(url) { names.insert(name) }
                }
            }
        }
        let join = { (base: String, path: String) in (base as NSString).appendingPathComponent(path) }
        scanJSON(join(home, ".claude.json"), keys: ["mcpServers"])
        scanJSON(join(cwd, ".mcp.json"), keys: ["mcpServers"])
        scanJSON(join(home, ".cursor/mcp.json"), keys: ["mcpServers", "mcp"])
        scanJSON(join(cwd, ".cursor/mcp.json"), keys: ["mcpServers", "mcp"])
        scanJSON(join(home, ".config/opencode/opencode.json"), keys: ["mcp"])
        scanJSON(join(cwd, "opencode.json"), keys: ["mcp"])
        scanJSON(join(home, ".pi/agent/mcp.json"), keys: ["mcpServers"])

        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? join(home, ".codex")
        if let text = try? String(contentsOfFile: join(codexHome, "config.toml"), encoding: .utf8) {
            names.formUnion(codexServersWithComposioURL(text))
        }
        return names
    }

    public static func isComposioURL(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == "composio.dev" || host.hasSuffix(".composio.dev")
    }

    /// `url = "…"` lines inside a `[mcp_servers.<name>]` table, or an inline `name = { url = "…" }`
    /// under a bare `[mcp_servers]`.
    static func codexServersWithComposioURL(_ text: String) -> Set<String> {
        var names = Set<String>()
        var current: String?
        var inBareTable = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                current = nil
                inBareTable = false
                guard !line.hasPrefix("[["), let close = line.firstIndex(of: "]") else { continue }
                let keys = ConnectedMCPServers.dottedKeys(String(line[line.index(after: line.startIndex)..<close]))
                guard keys.first == "mcp_servers" else { continue }
                if keys.count == 1 { inBareTable = true } else if keys.count == 2 { current = keys[1] }
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = ConnectedMCPServers.dottedKeys(String(line[..<equals]))
            let value = String(line[line.index(after: equals)...])
            if let server = current, key == ["url"], let url = quoted(value), isComposioURL(url) {
                names.insert(server)
            } else if inBareTable, let name = key.first, value.contains("composio.dev") {
                names.insert(name)
            }
        }
        return names
    }

    private static func quoted(_ value: String) -> String? {
        let parts = value.split(whereSeparator: { $0 == "\"" || $0 == "'" })
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    // MARK: - Reading the CLI

    /// Also looks in `~/.local/bin` and `~/.composio`, where its installer puts it.
    public static func executablePath() -> String? {
        if let found = LoginShellPath.find("composio") { return found }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.composio/composio", home + "/.composio/bin/composio"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Blocking: call it off the main actor, or use `read()`.
    public static func readBlocking(executable: String? = executablePath(),
                                    timeout: TimeInterval = timeout) -> Reading {
        guard let executable else { return .notInstalled }
        let directory = (executable as NSString).deletingLastPathComponent
        let path = [directory, LoginShellPath.pathValue].joined(separator: ":")
        guard let output = try? ProcessRunner.run(
            binary: executable, args: ["connections", "list"],
            idleTimeout: timeout, readerGrace: 0.5, label: "composio",
            environmentOverrides: ["PATH": path, "NO_COLOR": "1"]
        ) else {
            return .unreadable
        }
        return interpret(status: output.status, stdout: output.stdout, stderr: output.stderr)
    }

    public static func read() async -> Reading {
        await OffPool.run { readBlocking() }
    }

    public static func interpret(status: Int32, stdout: Data, stderr: Data) -> Reading {
        if status == 0, let toolkits = parseConnections(stdout) {
            let sorted = toolkits.sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            return .toolkits(connected: sorted.filter(\.isConnected),
                             needsReconnecting: sorted.filter { !$0.isConnected })
        }
        let said = (String(decoding: stderr, as: UTF8.self) + String(decoding: stdout, as: UTF8.self))
            .lowercased()
        // Logged out, the CLI exits 0 and prints nothing; logged in with no apps it prints an object.
        if said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .loggedOut }
        if ["composio login", "not logged in", "not authenticated", "unauthorized", "no api key"]
            .contains(where: said.contains) {
            return .loggedOut
        }
        return .unreadable
    }

    /// `nil` when the output is not a JSON object of account arrays; toolkits with no accounts are left
    /// out.
    public static func parseConnections(_ data: Data) -> [Toolkit]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var toolkits: [Toolkit] = []
        for (slug, value) in root {
            guard let accounts = value as? [[String: Any]], !slug.isEmpty else { continue }
            let active = accounts.filter { ($0["status"] as? String)?.uppercased() == "ACTIVE" }.count
            let inactive = accounts.count - active
            if active + inactive > 0 {
                toolkits.append(Toolkit(slug: slug, activeAccounts: active, inactiveAccounts: inactive))
            }
        }
        return toolkits
    }

    // MARK: - Names

    static let wordOverrides: [String: String] = [
        "github": "GitHub", "gitlab": "GitLab", "linkedin": "LinkedIn", "posthog": "PostHog",
        "hubspot": "HubSpot", "youtube": "YouTube", "elevenlabs": "ElevenLabs", "metaads": "Meta Ads",
        "clickup": "ClickUp", "sendgrid": "SendGrid", "openai": "OpenAI", "whatsapp": "WhatsApp",
        "mcp": "MCP", "ai": "AI", "api": "API", "crm": "CRM",
    ]

    /// Keyed by lowercased letters and digits: Composio writes `googlecalendar` in tool slugs and
    /// `google_calendar` in toolkit fields.
    static let appNames: [String: String] = [
        "googlecalendar": "Google Calendar", "googledrive": "Google Drive", "googlesheets": "Google Sheets",
        "googledocs": "Google Docs", "googleslides": "Google Slides", "googlemeet": "Google Meet",
        "googletasks": "Google Tasks", "googlephotos": "Google Photos", "googlemaps": "Google Maps",
        "googleads": "Google Ads", "googleanalytics": "Google Analytics", "googlebigquery": "BigQuery",
        "googlesearchconsole": "Google Search Console", "microsoftteams": "Microsoft Teams",
        "onedrive": "OneDrive", "sharepoint": "SharePoint", "falai": "fal.ai", "perplexityai": "Perplexity",
        "serpapi": "SerpApi", "googlesuper": "Google", "twitter": "X (Twitter)", "vidiqmcp": "vidIQ",
        "composiosearch": "Composio Search",
    ]

    /// Toolkits whose slug part contains `_`, longest first; any other toolkit is the part before the
    /// first `_`.
    static let multiWordToolkits = [
        "GRAFANA_CLOUD_MCP", "COMPOSIO_SEARCH", "GOOGLE_MAPS", "VIDIQ_MCP", "ONE_DRIVE", "FAL_AI",
    ]

    /// `GMAIL_SEND_EMAIL` → `gmail`, `FAL_AI_GET_MODELS` → `fal_ai`.
    public static func toolkit(ofToolSlug slug: String) -> String? {
        let upper = slug.uppercased().trimmingCharacters(in: .whitespaces)
        guard !upper.isEmpty else { return nil }
        if let known = multiWordToolkits.first(where: { upper == $0 || upper.hasPrefix($0 + "_") }) {
            return known.lowercased()
        }
        return String(upper.split(separator: "_").first ?? Substring(upper)).lowercased()
    }

    public static func action(ofToolSlug slug: String) -> String {
        let lower = slug.lowercased().trimmingCharacters(in: .whitespaces)
        guard let toolkit = toolkit(ofToolSlug: slug), lower.hasPrefix(toolkit + "_") else { return lower }
        return String(lower.dropFirst(toolkit.count + 1))
    }

    /// `grafana_cloud_mcp` → "Grafana Cloud MCP", `linkedin` → "LinkedIn".
    public static func displayName(slug: String) -> String {
        let collapsed = String(slug.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)
            .map(Character.init))
        if let known = appNames[collapsed] { return known }
        let words = slug.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
        guard !words.isEmpty else { return slug }
        return words.map { word -> String in
            let lower = word.lowercased()
            if let override = wordOverrides[lower] { return override }
            return lower.prefix(1).uppercased() + lower.dropFirst()
        }.joined(separator: " ")
    }
}
