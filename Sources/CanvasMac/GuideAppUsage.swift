import Base
import Foundation
import Runtime
import SQLite3
import Work

// Counts only MCP tool calls the agents made (never tool lists or prompts); nothing else of a chat is read or leaves the Mac.

struct AppUsage: Sendable {
    struct Action: Sendable {
        var name: String
        var count: Int
        var samples: [String]
    }

    struct App: Sendable {
        /// "Google Calendar" and "google_calendar" meet here.
        var key: String
        var name: String
        var domain: String?
        var calls: Int
        var actions: [Action]
    }

    var apps: [App]
    var partial: Bool
    var ms: Int
    var countedAt: Date? = nil

    var calls: Int { apps.reduce(0) { $0 + $1.calls } }
    var isEmpty: Bool { apps.isEmpty }

    func facts(apps limit: Int = 3, actions perApp: Int = 3) -> [String] {
        apps.prefix(limit).map { app in
            "\(app.name): \(app.calls) calls; most often " + app.actions.prefix(perApp).map { action in
                "\(action.name) (\(action.count)"
                    + (action.samples.isEmpty ? "" : ", e.g. " + action.samples.prefix(2).joined(separator: "; "))
                    + ")"
            }.joined(separator: ", ")
        }
    }
}

struct AppUsageCall: Codable, Sendable {
    var id: String?
    var server: String
    var tool: String
    var sample: String?
    var at: String?
    var app: String? = nil
}

/// Per-file date and size let a later count read only new or changed files.
struct AppUsageLedger: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var modified: Date
        var size: Int
        var calls: [AppUsageCall]
    }

    /// Bump to re-read ledgers saved before a format change.
    static let currentVersion = 2
    var version = AppUsageLedger.currentVersion
    var countedAt: Date
    var partial: Bool
    var entries: [String: Entry]
}

enum AgentAppUsage {
    static let window: TimeInterval = 30 * 24 * 3600
    /// How long the tour waits on a count that has never finished once.
    static let budget: TimeInterval = 2

    private enum Source { case claude, codex, pi }

    struct Count: Sendable {
        var ledger: AppUsageLedger
        var listed: Int
        var read: Int
        var ms: Int
    }

    /// Synchronous: run it off the main thread.
    static func count(previous: AppUsageLedger?, home: String = NSHomeDirectory(), now: Date = Date(),
                      deadline: Date? = nil,
                      progress: ((String, AppUsageLedger.Entry) -> Void)? = nil) -> Count {
        let started = Date()
        let cutoff = now.addingTimeInterval(-window)
        let late = { deadline.map { Date() >= $0 } ?? false }
        let join = { (base: String, path: String) in (base as NSString).appendingPathComponent(path) }
        var entries: [String: AppUsageLedger.Entry] = [:]
        var partial = false

        let openCodePath = join(home, ".local/share/opencode/opencode.db")
        var openCode = CallReader()
        openCode.addOpenCode(path: openCodePath, since: cutoff,
                            servers: ConnectedMCPServers.opencodeNames(cwd: home, home: home))
        let openCodeKey = "opencode:" + openCodePath
        let openCodeEntry = AppUsageLedger.Entry(modified: now, size: 0, calls: openCode.calls)
        entries[openCodeKey] = openCodeEntry
        progress?(openCodeKey, openCodeEntry)

        var files: [(path: String, modified: Date, size: Int, source: Source)] = []
        var listingCut = false
        func collect(_ root: String, _ source: Source) {
            guard !listingCut else { return }
            let url = URL(fileURLWithPath: root, isDirectory: true)
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return }
            var seen = 0
            for case let file as URL in walker {
                seen += 1
                // The listing alone can take over 2 s, so it checks the deadline too.
                if seen % 128 == 0, late() {
                    listingCut = true
                    return
                }
                guard file.pathExtension == "jsonl",
                      let values = try? file.resourceValues(forKeys: Set(keys)),
                      let modified = values.contentModificationDate, modified >= cutoff else { continue }
                files.append((file.path, modified, values.fileSize ?? 0, source))
            }
        }
        collect(join(home, ".claude/projects"), .claude)
        collect(join(home, ".codex/sessions"), .codex)
        collect(join(home, ".pi/agent/sessions"), .pi)
        files.sort { $0.modified > $1.modified }
        if listingCut {
            partial = true
            for (path, entry) in previous?.entries ?? [:] where !path.hasPrefix("opencode:") && entry.modified >= cutoff {
                entries[path] = entry
            }
        }

        var read = 0
        for file in files {
            let old = previous?.entries[file.path]
            if let old, old.size == file.size, abs(old.modified.timeIntervalSince(file.modified)) < 0.001 {
                entries[file.path] = old
                progress?(file.path, old)
                continue
            }
            if late() {
                partial = true
                if let old { entries[file.path] = old }
                continue
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: file.path), options: .alwaysMapped)
            else { continue }
            var reader = CallReader()
            let finished: Bool
            switch file.source {
            case .claude:
                finished = eachLine(in: data, containing: Array(#""name":"mcp__"#.utf8), deadline: deadline) { line in
                    reader.addClaude(line: line)
                }
            case .codex:
                finished = eachLine(in: data, containing: Array(#""server":""#.utf8), deadline: deadline) { line in
                    reader.addCodex(line: line)
                }
            case .pi:
                finished = eachLine(in: data, containing: Array(#""name":"mcp"#.utf8), deadline: deadline) { line in
                    reader.addPi(line: line)
                }
            }
            guard finished else {
                partial = true
                if let old { entries[file.path] = old }
                continue
            }
            read += 1
            let entry = AppUsageLedger.Entry(modified: file.modified, size: file.size, calls: reader.calls)
            entries[file.path] = entry
            progress?(file.path, entry)
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        return Count(ledger: AppUsageLedger(countedAt: now, partial: partial, entries: entries),
                     listed: files.count, read: read, ms: ms)
    }

    /// Filtered again by the current configs; the ledger keeps every call as read.
    static func usage(from ledger: AppUsageLedger, home: String = NSHomeDirectory(), now: Date = Date(),
                      ms: Int) -> AppUsage {
        let cutoff = now.addingTimeInterval(-window)
        let cutoffStamp = isoStamp(cutoff)
        let configured = ConfiguredServers.read(home: home)
        var tally = Tally()
        for entry in ledger.entries.values.sorted(by: { $0.modified > $1.modified }) where entry.modified >= cutoff {
            for call in entry.calls where (call.at ?? "~") >= cutoffStamp {
                tally.add(call, counts: configured.counts(server:))
            }
        }
        let dropped = tally.dropped.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        Trace.line("guide tour v2 app usage kept=\(tally.kept) dropped=\(dropped.reduce(0) { $0 + $1.value })"
                   + " dropped_servers=\(dropped.prefix(8).map { "\($0.key):\($0.value)" }.joined(separator: ","))")
        return AppUsage(apps: tally.apps(hosts: configured.hosts), partial: ledger.partial, ms: ms,
                        countedAt: ledger.countedAt)
    }

    /// Synchronous: run it off the main actor.
    static func scan(home: String = NSHomeDirectory(), now: Date = Date(),
                     budget: TimeInterval = AgentAppUsage.budget) -> AppUsage {
        let started = Date()
        let counted = count(previous: nil, home: home, now: now, deadline: started.addingTimeInterval(budget))
        return usage(from: counted.ledger, home: home, now: now, ms: Int(Date().timeIntervalSince(started) * 1000))
    }

    // MARK: Lines

    private static func eachLine(in data: Data, containing needle: [UInt8], deadline: Date?,
                                 _ body: (Data) -> Void) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress, raw.count > 0 else { return true }
            let count = raw.count
            var offset = 0
            var hits = 0
            while offset < count {
                guard let found = needle.withUnsafeBufferPointer({ pattern in
                    memmem(base + offset, count - offset, pattern.baseAddress, pattern.count)
                }) else { return true }
                let at = base.distance(to: UnsafeRawPointer(found))
                var start = at
                while start > 0, raw[start - 1] != 0x0A { start -= 1 }
                var end = at
                if let newline = memchr(base + at, 0x0A, count - at) {
                    end = base.distance(to: UnsafeRawPointer(newline))
                } else {
                    end = count
                }
                body(Data(bytes: base + start, count: end - start))
                offset = end + 1
                hits += 1
                if hits % 64 == 0, let deadline, Date() >= deadline { return false }
            }
            return true
        }
    }

    static func isoStamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: Composio

    static func isComposioCall(server: String, tool: String) -> Bool {
        ComposioToolkits.isComposio(serverName: server) || tool.uppercased().hasPrefix("COMPOSIO_")
    }

    /// Composio's tools are meta-tools: the app is in the input (`tools[].tool_slug`, `toolkits[].name`, `tool_slugs[]`, ...). Empty when no app is named.
    static func composioApps(tool: String, input: Any?) -> [(toolkit: String, action: String, input: Any?)] {
        var input = input
        if let text = input as? String, let data = text.data(using: .utf8) {
            input = try? JSONSerialization.jsonObject(with: data)
        }
        let fields = input as? [String: Any] ?? [:]
        let upper = tool.uppercased()
        guard upper.hasPrefix("COMPOSIO_") else {
            guard let toolkit = ComposioToolkits.toolkit(ofToolSlug: tool) else { return [] }
            return [(toolkit, ComposioToolkits.action(ofToolSlug: tool), input)]
        }
        if let tools = fields["tools"] as? [[String: Any]] {
            let executed = tools.compactMap { entry -> (toolkit: String, action: String, input: Any?)? in
                guard let slug = entry["tool_slug"] as? String,
                      let toolkit = ComposioToolkits.toolkit(ofToolSlug: slug) else { return nil }
                return (toolkit, ComposioToolkits.action(ofToolSlug: slug), entry["arguments"])
            }
            if !executed.isEmpty { return executed }
        }
        var toolkits: [String] = []
        func note(_ toolkit: String?) {
            guard let toolkit = toolkit?.lowercased().trimmingCharacters(in: .whitespaces), !toolkit.isEmpty,
                  !toolkits.contains(toolkit) else { return }
            toolkits.append(toolkit)
        }
        func noteNamed(_ value: Any?) {
            switch value {
            case let name as String: note(name)
            case let entry as [String: Any]:
                note((entry["name"] ?? entry["toolkit"] ?? entry["slug"] ?? entry["toolkit_slug"]) as? String)
            case let list as [Any]: list.forEach(noteNamed)
            default: break
            }
        }
        noteNamed(fields["toolkit"])
        noteNamed(fields["toolkit_slug"])
        noteNamed(fields["toolkits"])
        let slugs = [fields["tool_slug"] as? String].compactMap { $0 } + (fields["tool_slugs"] as? [String] ?? [])
        slugs.forEach { note(ComposioToolkits.toolkit(ofToolSlug: $0)) }
        let action = String(upper.dropFirst("COMPOSIO_".count)).lowercased()
        return toolkits.map { ($0, action, nil) }
    }

    // MARK: Server names

    static func appAndAction(server: String, tool: String) -> (key: String, name: String, action: String)? {
        var server = server
        var tool = tool
        let lowered = server.lowercased()
        if isInternal(server) { return nil }
        if let dot = tool.firstIndex(of: "."), lowered == "codex_apps" || lowered.hasSuffix("_apps") {
            server = String(tool[..<dot])
            tool = String(tool[tool.index(after: dot)...])
        }
        var name: String
        if server.hasPrefix("claude_ai_") {
            name = server.dropFirst("claude_ai_".count).replacingOccurrences(of: "_", with: " ")
        } else if server.hasPrefix("plugin_") {
            let rest = String(server.dropFirst("plugin_".count))
            let parts = rest.split(separator: "_").map(String.init)
            if parts.count >= 2, parts.count % 2 == 0,
               parts.prefix(parts.count / 2) == parts.suffix(parts.count / 2) {
                name = ComposioToolkits.displayName(slug: parts.prefix(parts.count / 2).joined(separator: "_"))
            } else {
                name = ComposioToolkits.displayName(slug: parts.last ?? rest)
            }
        } else {
            name = ComposioToolkits.displayName(slug: server)
        }
        name = name.trimmingCharacters(in: .whitespaces)
        let key = appKey(name)
        guard !key.isEmpty, !tool.isEmpty else { return nil }
        return (key, name, tool)
    }

    static func appKey(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(Character.init))
    }

    static func serverHosts(home: String) -> [String: String] {
        ConfiguredServers.read(home: home).hosts
    }

    static func isBicycleOwn(_ server: String) -> Bool {
        let lowered = server.lowercased()
        return lowered.hasPrefix("bicycle") || lowered.hasPrefix("canvas")
    }

    /// Bicycle's own, `ccd_*`, browser/computer-use bridges and UUID-named servers are never the person's apps.
    static func isInternal(_ server: String) -> Bool {
        if isBicycleOwn(server) { return true }
        let lowered = server.lowercased().trimmingCharacters(in: .whitespaces)
        if lowered.hasPrefix("ccd_") || lowered.hasPrefix("ccd-") { return true }
        if bridgeKeys.contains(appKey(server)) { return true }
        return lowered.range(of: "^[0-9a-f]{8}[-_][0-9a-f]{4}[-_][0-9a-f]{4}[-_][0-9a-f]{4}[-_][0-9a-f]{12}$",
                             options: .regularExpression) != nil
    }

    static let bridgeKeys: Set<String> = ["claudeinchrome", "computeruse", "browserbridge", "chromebridge"]

    /// A call counts only when its server is one the person connected. Read off the main actor.
    struct ConfiguredServers: Sendable {
        var keys: Set<String> = []
        var hosts: [String: String] = [:]
        var composioNames: Set<String> = []

        func counts(server: String) -> Bool {
            if AgentAppUsage.isInternal(server) { return false }
            let lowered = server.lowercased()
            if lowered.hasPrefix("claude_ai_") { return true }
            if lowered == "codex_apps" || lowered.hasSuffix("_apps") { return true }
            if ComposioToolkits.isComposio(serverName: server, composioURLNames: composioNames) { return true }
            // Claude Code rewrites non-[A-Za-z0-9_-] as `_`; `appKey` drops all of them so both sides compare equal.
            return keys.contains(AgentAppUsage.appKey(server))
        }

        static func read(home: String) -> ConfiguredServers {
            var found = ConfiguredServers()
            let join = { (base: String, path: String) in (base as NSString).appendingPathComponent(path) }
            func note(call: String, app: String, url: String?) {
                let key = AgentAppUsage.appKey(call)
                if !key.isEmpty { found.keys.insert(key) }
                guard let url, let host = URL(string: url)?.host, !host.isEmpty else { return }
                if ComposioToolkits.isComposioURL(url) { found.composioNames.insert(call) }
                if let appKey = AgentAppUsage.appAndAction(server: app, tool: "-")?.key, found.hosts[appKey] == nil {
                    found.hosts[appKey] = host
                }
            }
            func url(_ value: Any) -> String? {
                guard let entry = value as? [String: Any] else { return nil }
                return (entry["url"] as? String) ?? (entry["serverUrl"] as? String)
            }
            func noteTable(_ servers: [String: Any]?, prefix: String = "") {
                for (name, value) in servers ?? [:] where value is [String: Any] {
                    note(call: prefix + name, app: prefix + name, url: url(value))
                }
            }
            func json(_ path: String) -> [String: Any]? {
                guard let data = FileManager.default.contents(atPath: path) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }

            if let root = json(join(home, ".claude.json")) {
                noteTable(root["mcpServers"] as? [String: Any])
                for (path, value) in root["projects"] as? [String: Any] ?? [:] {
                    noteTable((value as? [String: Any])?["mcpServers"] as? [String: Any])
                    noteTable(json(join(path, ".mcp.json"))?["mcpServers"] as? [String: Any])
                }
            }
            noteTable(json(join(home, ".mcp.json"))?["mcpServers"] as? [String: Any])
            let installed = json(join(home, ".claude/plugins/installed_plugins.json"))?["plugins"] as? [String: Any]
            for (id, value) in installed ?? [:] {
                let plugin = String(id.split(separator: "@").first ?? Substring(id))
                for case let install as [String: Any] in value as? [Any] ?? [] {
                    guard let dir = install["installPath"] as? String else { continue }
                    var tables: [[String: Any]] = []
                    if let file = json(join(dir, ".mcp.json")) {
                        tables.append(file["mcpServers"] as? [String: Any] ?? file)
                    }
                    switch json(join(dir, ".claude-plugin/plugin.json"))?["mcpServers"] {
                    case let table as [String: Any]: tables.append(table)
                    case let path as String:
                        if let file = json(join(dir, path)) { tables.append(file["mcpServers"] as? [String: Any] ?? file) }
                    default: break
                    }
                    for table in tables {
                        for (name, server) in table where server is [String: Any] {
                            let call = "plugin_\(plugin)_\(name)"
                            note(call: call, app: call, url: url(server))
                        }
                    }
                }
            }
            noteTable(json(join(home, "Library/Application Support/Claude/claude_desktop_config.json"))?["mcpServers"]
                as? [String: Any])
            for path in [".cursor/mcp.json", ".cursor/cli-config.json"] {
                let root = json(join(home, path))
                noteTable(root?["mcpServers"] as? [String: Any])
                noteTable(root?["mcp"] as? [String: Any])
            }
            noteTable(json(join(home, ".config/opencode/opencode.json"))?["mcp"] as? [String: Any])
            noteTable(json(join(home, ".pi/agent/mcp.json"))?["mcpServers"] as? [String: Any])
            let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
                ?? join(home, ".codex")
            if let text = try? String(contentsOfFile: join(codexHome, "config.toml"), encoding: .utf8) {
                var current: String?
                for raw in text.split(separator: "\n") {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    if line.hasPrefix("[") {
                        let inner = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                        let parts = inner.split(separator: ".", maxSplits: 1).map(String.init)
                        current = parts.count == 2 && parts[0] == "mcp_servers" && !parts[1].contains(".")
                            ? parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) : nil
                        if let current { note(call: current, app: current, url: nil) }
                    } else if let current, line.hasPrefix("url"), let eq = line.firstIndex(of: "=") {
                        let value = line[line.index(after: eq)...]
                            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                        note(call: current, app: current, url: value)
                    }
                }
            }
            return found
        }
    }

    // MARK: Tally

    private struct Tally {
        struct Counted {
            var name: String
            var actions: [String: (count: Int, samples: [String])] = [:]
        }

        var byApp: [String: Counted] = [:]
        var seen: Set<String> = []
        var kept = 0
        var dropped: [String: Int] = [:]

        mutating func add(_ call: AppUsageCall, counts: (String) -> Bool) {
            if let id = call.id, !id.isEmpty {
                guard seen.insert(id).inserted else { return }
            }
            guard counts(call.server) else {
                dropped[call.server, default: 0] += 1
                return
            }
            let key: String, name: String, action: String
            if let toolkit = call.app {
                name = ComposioToolkits.displayName(slug: toolkit)
                key = AgentAppUsage.appKey(name)
                action = call.tool
            } else if AgentAppUsage.isComposioCall(server: call.server, tool: call.tool) {
                dropped["composio(setup)", default: 0] += 1
                return
            } else if let found = AgentAppUsage.appAndAction(server: call.server, tool: call.tool) {
                (key, name, action) = found
            } else {
                dropped[call.server, default: 0] += 1
                return
            }
            guard !key.isEmpty, !action.isEmpty else {
                dropped[call.server, default: 0] += 1
                return
            }
            kept += 1
            var app = byApp[key] ?? Counted(name: name)
            var entry = app.actions[action] ?? (0, [])
            entry.count += 1
            if entry.samples.count < 3, let sample = call.sample, !entry.samples.contains(sample) {
                entry.samples.append(sample)
            }
            app.actions[action] = entry
            byApp[key] = app
        }

        func apps(hosts: [String: String]) -> [AppUsage.App] {
            byApp.map { key, counted in
                let actions = counted.actions.map { AppUsage.Action(name: $0.key, count: $0.value.count,
                                                                    samples: $0.value.samples) }
                    .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
                return AppUsage.App(key: key, name: counted.name, domain: hosts[key],
                                    calls: actions.reduce(0) { $0 + $1.count }, actions: actions)
            }
            .sorted { $0.calls != $1.calls ? $0.calls > $1.calls : $0.name < $1.name }
        }
    }

    private struct CallReader {
        var calls: [AppUsageCall] = []

        mutating func add(server: String, tool: String, input: Any?, id: String?, at: String?) {
            guard AgentAppUsage.appAndAction(server: server, tool: tool) != nil else { return }
            guard AgentAppUsage.isComposioCall(server: server, tool: tool) else {
                calls.append(AppUsageCall(id: id, server: server, tool: tool, sample: AgentAppUsage.sample(input),
                                          at: at))
                return
            }
            let apps = AgentAppUsage.composioApps(tool: tool, input: input)
            guard !apps.isEmpty else {
                calls.append(AppUsageCall(id: id, server: server, tool: tool, sample: nil, at: at))
                return
            }
            for (index, app) in apps.enumerated() {
                calls.append(AppUsageCall(id: id.map { index == 0 ? $0 : "\($0)#\(index)" }, server: server,
                                          tool: app.action, sample: AgentAppUsage.sample(app.input), at: at,
                                          app: app.toolkit))
            }
        }

        mutating func addClaude(line: Data) {
            guard line.range(of: Data(#""role":"assistant""#.utf8)) != nil,
                  let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  root["type"] as? String == "assistant",
                  let content = (root["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return }
            let at = root["timestamp"] as? String
            for block in content where block["type"] as? String == "tool_use" {
                guard let name = block["name"] as? String, name.hasPrefix("mcp__") else { continue }
                let parts = name.dropFirst(5).components(separatedBy: "__")
                guard parts.count >= 2 else { continue }
                add(server: parts[0], tool: parts.dropFirst().joined(separator: "__"), input: block["input"],
                    id: block["id"] as? String, at: at)
            }
        }

        mutating func addCodex(line: Data) {
            guard let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = root["payload"] as? [String: Any] else { return }
            let at = root["timestamp"] as? String
            switch payload["type"] as? String {
            case "item_completed":
                guard let item = payload["item"] as? [String: Any], item["type"] as? String == "McpToolCall",
                      let server = item["server"] as? String, let tool = item["tool"] as? String else { return }
                add(server: server, tool: tool, input: item["arguments"], id: item["id"] as? String, at: at)
            case "mcp_tool_call_end":
                guard let invocation = payload["invocation"] as? [String: Any],
                      let server = invocation["server"] as? String,
                      let tool = invocation["tool"] as? String else { return }
                add(server: server, tool: tool, input: invocation["arguments"], id: payload["call_id"] as? String,
                    at: at)
            default:
                return
            }
        }

        mutating func addPi(line: Data) {
            guard let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let message = root["message"] as? [String: Any], message["role"] as? String == "assistant",
                  let content = message["content"] as? [[String: Any]] else { return }
            let at = root["timestamp"] as? String
            for block in content where block["type"] as? String == "toolCall" {
                guard let name = block["name"] as? String else { continue }
                let arguments = block["arguments"] as? [String: Any]
                if name == "mcp", let server = arguments?["server"] as? String,
                   let tool = arguments?["tool"] as? String {
                    add(server: server, tool: tool, input: arguments?["args"] ?? arguments?["arguments"],
                        id: block["id"] as? String, at: at)
                } else if name.hasPrefix("mcp__") {
                    let parts = name.dropFirst(5).components(separatedBy: "__")
                    guard parts.count >= 2 else { continue }
                    add(server: parts[0], tool: parts.dropFirst().joined(separator: "__"), input: arguments,
                        id: block["id"] as? String, at: at)
                }
            }
        }

        mutating func addOpenCode(path: String, since cutoff: Date, servers: [String]) {
            guard !servers.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
                sqlite3_close(db)
                return
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 200)
            var statement: OpaquePointer?
            let sql = "SELECT id, data, time_created FROM part WHERE time_created >= ? "
                + "AND data LIKE '%\"type\":\"tool\"%' ORDER BY time_created DESC LIMIT 5000"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(cutoff.timeIntervalSince1970 * 1000))
            let prefixes = servers.map { name in
                (name, String(name.map { $0.isLetter || $0.isNumber ? $0 : "_" }) + "_")
            }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let idText = sqlite3_column_text(statement, 0), let dataText = sqlite3_column_text(statement, 1),
                      let root = try? JSONSerialization.jsonObject(with: Data(String(cString: dataText).utf8))
                          as? [String: Any],
                      let tool = root["tool"] as? String,
                      let (server, prefix) = prefixes.first(where: { tool.hasPrefix($0.1) }) else { continue }
                let created = Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 2)) / 1000)
                let input = (root["state"] as? [String: Any])?["input"]
                add(server: server, tool: String(tool.dropFirst(prefix.count)), input: input,
                    id: String(cString: idText), at: AgentAppUsage.isoStamp(created))
            }
        }
    }

    static func sample(_ input: Any?) -> String? {
        guard let input = input as? [String: Any] else { return nil }
        var parts: [String] = []
        for key in input.keys.sorted() {
            let value: String
            switch input[key] {
            case let text as String: value = text
            case let number as NSNumber: value = number.stringValue
            default: continue
            }
            let flat = value.components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !flat.isEmpty else { continue }
            parts.append("\(key): " + (flat.count > 40 ? String(flat.prefix(40)) + "…" : flat))
            if parts.count == 2 { break }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

// MARK: - The saved count

/// A live scan outran its 2 s budget, so the count runs once in the background and is saved; later counts read only new or changed files.
final class AppUsageStore: @unchecked Sendable {
    static let shared = AppUsageStore()

    static let refreshAfter: TimeInterval = 10 * 60

    private let lock = NSLock()
    private var ledger: AppUsageLedger?
    private var loaded = false
    private var counting = false
    private var progress: [String: AppUsageLedger.Entry] = [:]

    private var fileURL: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        let dir = base.appendingPathComponent("Canvas", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("app-usage-count.json")
    }

    /// Call with `lock` held.
    private func loadLocked() {
        guard !loaded else { return }
        loaded = true
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(AppUsageLedger.self, from: data),
              saved.version == AppUsageLedger.currentVersion else { return }
        ledger = saved
    }

    func refresh(reason: String) {
        DispatchQueue.global(qos: .utility).async { self.countIfDue(reason: reason) }
    }

    @discardableResult
    func countNow(reason: String) -> (count: AgentAppUsage.Count, usage: AppUsage)? {
        lock.lock()
        loadLocked()
        guard !counting else {
            lock.unlock()
            return nil
        }
        counting = true
        progress = [:]
        let previous = ledger
        lock.unlock()
        return runCount(previous: previous, reason: reason)
    }

    private func countIfDue(reason: String) {
        lock.lock()
        loadLocked()
        let fresh = ledger.map { !$0.partial && Date().timeIntervalSince($0.countedAt) < Self.refreshAfter } ?? false
        guard !counting, !fresh else {
            lock.unlock()
            return
        }
        counting = true
        progress = [:]
        let previous = ledger
        lock.unlock()
        runCount(previous: previous, reason: reason)
    }

    @discardableResult
    private func runCount(previous: AppUsageLedger?, reason: String) -> (count: AgentAppUsage.Count, usage: AppUsage) {
        let now = Date()
        let counted = AgentAppUsage.count(previous: previous, now: now) { [self] key, entry in
            lock.lock()
            progress[key] = entry
            lock.unlock()
        }
        let usage = AgentAppUsage.usage(from: counted.ledger, now: now, ms: counted.ms)
        if let url = fileURL, let data = try? JSONEncoder().encode(counted.ledger) {
            try? data.write(to: url, options: .atomic)
        }
        lock.lock()
        ledger = counted.ledger
        counting = false
        progress = [:]
        lock.unlock()
        let age = previous.map { Int(now.timeIntervalSince($0.countedAt)) } ?? -1
        Trace.line("guide tour v2 app usage cache files=\(counted.listed) read=\(counted.read) ms=\(counted.ms)"
                   + " apps=\(usage.apps.count) calls=\(usage.calls) age_s=\(age) reason=\(reason)"
                   + " partial=\(counted.ledger.partial)"
                   + " top=\(usage.apps.prefix(4).map { "\($0.name):\($0.calls)" }.joined(separator: ","))")
        return (counted, usage)
    }

    func usage(wait: TimeInterval = AgentAppUsage.budget) async -> (usage: AppUsage, source: String) {
        let started = Date()
        refresh(reason: "tour")
        let saved: AppUsageLedger? = await OffPool.run { [self] in
            lock.withLock {
                loadLocked()
                return ledger
            }
        }
        if let saved {
            return (await OffPool.run {
                AgentAppUsage.usage(from: saved, ms: Int(Date().timeIntervalSince(started) * 1000))
            }, "saved")
        }
        let deadline = started.addingTimeInterval(wait)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            if let done = lock.withLock({ ledger }) {
                return (await OffPool.run {
                    AgentAppUsage.usage(from: done, ms: Int(Date().timeIntervalSince(started) * 1000))
                }, "fresh")
            }
        }
        let sofar = lock.withLock { AppUsageLedger(countedAt: Date(), partial: true, entries: progress) }
        return (await OffPool.run {
            AgentAppUsage.usage(from: sofar, ms: Int(Date().timeIntervalSince(started) * 1000))
        }, "partial")
    }
}

// MARK: - Logos

/// Cached on disk, misses included, so a tour asks once per app.
enum AppLogos {
    private static var directory: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        let dir = base.appendingPathComponent("Canvas/app-logos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static let requestTimeout: TimeInterval = 10

    static let maxInFlight = 6

    private actor Limiter {
        private var inFlight = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            if inFlight < AppLogos.maxInFlight {
                inFlight += 1
                return
            }
            await withCheckedContinuation { waiting.append($0) }
        }

        func release() {
            if waiting.isEmpty {
                inFlight -= 1
            } else {
                waiting.removeFirst().resume()
            }
        }
    }

    private static let limiter = Limiter()

    static let missLifetime: TimeInterval = 7 * 24 * 3600

    private static func cacheKey(domain: String?, name: String) -> String {
        let raw = domain.map { "d-" + $0 } ?? "n-" + name
        return String(raw.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
    }

    /// `.some(nil)` is a cached miss; nil means nothing cached.
    static func cached(domain: String?, name: String) -> String?? {
        guard let dir = directory else { return nil }
        let key = cacheKey(domain: domain, name: name)
        let miss = dir.appendingPathComponent(key + ".none")
        if let values = try? miss.resourceValues(forKeys: [.contentModificationDateKey]),
           let at = values.contentModificationDate {
            if Date().timeIntervalSince(at) < missLifetime { return .some(nil) }
            try? FileManager.default.removeItem(at: miss)
        }
        let meta = dir.appendingPathComponent(key + ".type")
        guard let type = try? String(contentsOf: meta, encoding: .utf8),
              let bytes = try? Data(contentsOf: dir.appendingPathComponent(key + ".img")) else { return nil }
        return .some("data:\(type);base64," + bytes.base64EncodedString())
    }

    /// Failures are not cached.
    static func logo(domain: String?, name: String) async -> String? {
        if let cached = cached(domain: domain, name: name) { return cached }
        await limiter.acquire()
        let url = await fetch(domain: domain, name: name)
        await limiter.release()
        return url
    }

    private static func fetch(domain: String?, name: String) async -> String? {
        if let cached = cached(domain: domain, name: name) { return cached }
        var components = URLComponents(string: BicycleGateway.baseURL + "/v1/logos")
        var items: [URLQueryItem] = []
        if let domain { items.append(URLQueryItem(name: "domain", value: domain)) }
        items.append(URLQueryItem(name: "name", value: name))
        components?.queryItems = items
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        // The server's first fetch of a logo takes 0.3-2.5 s; at 3 s with twenty in flight, requests timed out.
        request.timeoutInterval = requestTimeout
        do {
            let (data, response) = try await BicycleAuthorization.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let dir = directory else { return nil }
            let key = cacheKey(domain: domain, name: name)
            if status == 404 {
                try? Data().write(to: dir.appendingPathComponent(key + ".none"))
                return nil
            }
            let type = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "")
                .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard (200..<300).contains(status), !data.isEmpty, type.hasPrefix("image/") else { return nil }
            try? data.write(to: dir.appendingPathComponent(key + ".img"))
            try? type.write(to: dir.appendingPathComponent(key + ".type"), atomically: true, encoding: .utf8)
            return "data:\(type);base64," + data.base64EncodedString()
        } catch {
            Trace.line("app logo failed name=\(name) domain=\(domain ?? "-") error=\((error as NSError).code)")
            return nil
        }
    }

    static func logos(for apps: [AppUsage.App]) async -> [String: String] {
        await withTaskGroup(of: (String, String?).self) { group in
            for app in apps {
                group.addTask { (app.key, await logo(domain: app.domain, name: app.name)) }
            }
            var found: [String: String] = [:]
            for await (key, url) in group {
                if let url { found[key] = url }
            }
            return found
        }
    }
}

// MARK: - The island

extension AppUsage {
    func cardText(logos: [String: String]) -> String {
        let s = OpenUILang.string
        let top = Array(apps.prefix(6))
        let rest = apps.dropFirst(6).reduce(0) { $0 + $1.calls }
        var labels = top.map(\.name)
        var values = top.map(\.calls)
        if rest > 0 {
            labels.append("Other")
            values.append(rest)
        }
        var children = ["h", "pie"]
        var lines = [
            OpenUILang.statement("h", "CardHeader(\(s("What your agents did in your apps")), "
                                 + "\(s("Last 30 days, \(calls) app calls from their chats on this Mac")))"),
            OpenUILang.statement("pie", "PieChart([\(labels.map(s).joined(separator: ", "))], "
                                 + "[\(values.map(String.init).joined(separator: ", "))], \(s("donut")))"),
        ]
        for (index, app) in top.enumerated() {
            let n = index + 1
            let line = "\(app.calls) calls" + (app.actions.first.map { ", mostly \($0.name)" } ?? "")
            if let logo = logos[app.key] {
                let image = "{src: \(s(logo)), alt: \(s(app.name))}"
                lines.append(OpenUILang.statement("l\(n)", "ListBlock([c\(n)], \(s("image")))"))
                lines.append(OpenUILang.statement("c\(n)", "ListItem(\(s(app.name)), \(s(line)), \(image))"))
            } else {
                lines.append(OpenUILang.statement("l\(n)", "ListBlock([c\(n)])"))
                lines.append(OpenUILang.statement("c\(n)", "ListItem(\(s(app.name)), \(s(line)))"))
            }
            children.append("l\(n)")
        }
        lines.insert(OpenUILang.statement("root", "Card(\(OpenUILang.list(children)))"), at: 0)
        return lines.joined(separator: "\n")
    }
}
