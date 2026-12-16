import Base
import Foundation

// One `snapshot --worktree` streams the graph to a file; an ignore file keeps the parse to the changed folders.

// The value types (`CallGraph`, `GraphSymbol`, `GraphCall`) are in Base/ChangeMap/CallGraph.swift.

enum ChangeMapGraph {
    static let timeLimit: TimeInterval = 120

    /// A hunk in a field, variable or config key belongs to the function or type around it.
    static let cardKinds: Set<String> = [
        "function", "method", "constructor", "class", "struct", "enum", "protocol", "interface",
        "type", "trait", "impl", "extension", "actor", "rpc", "service", "message",
    ]
    static let callTypes: Set<String> = ["CALLS", "ASYNC_CALLS", "CONSTRUCTS"]

    /// The bundled binary (next to the app's executable), then the one the
    /// Entire CLI installs.
    static func binary() -> String? {
        var candidates: [String] = []
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("entire-graph") {
            candidates.append(bundled.path)
        }
        candidates.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/entire/plugins/pkg/graph/entire-graph").path)
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Blocking: run off the cooperative pool. On the time limit, what was written so far is read, marked partial.
    static func build(binary: String, worktree: String, changed paths: [String]) -> CallGraph {
        let out = URL(fileURLWithPath: worktree + ".graph.ndjson")
        let scope = URL(fileURLWithPath: worktree + ".graph.ignore")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        FileManager.default.createFile(atPath: scope.path, contents: Data(scopeRules(paths).utf8))
        defer {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: scope)
        }
        let started = ContinuousClock.now
        var partial = false
        do {
            let handle = try FileHandle(forWritingTo: out)
            defer { try? handle.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["snapshot", "--repo", worktree, "--worktree", "--format", "ndjson",
                                 "--ignore-file", scope.path]
            process.currentDirectoryURL = URL(fileURLWithPath: worktree)
            SpawnLog.note(label: "change-map-graph", binary: binary, args: ["snapshot"], directory: worktree)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = handle
            process.standardError = FileHandle.nullDevice
            // Runs behind the person's work, at low priority.
            process.qualityOfService = .utility
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            try process.run()
            if exited.wait(timeout: .now() + timeLimit) == .timedOut {
                partial = true
                process.terminate()
                if exited.wait(timeout: .now() + 3) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + 3)
                }
            }
            Trace.line("change-map: graph \(partial ? "stopped at the time limit" : "exit \(process.terminationStatus)") "
                + "in \(ChangeMapBuilder.seconds(since: started))")
        } catch {
            Trace.line("change-map: graph did not start: \(error.localizedDescription)")
            return CallGraph(partial: true)
        }
        let readStarted = ContinuousClock.now
        var graph = read(out)
        graph.partial = partial
        Trace.line("change-map: read \(graph.symbols.count) symbols, \(graph.calls.count) calls "
            + "in \(ChangeMapBuilder.seconds(since: readStarted))")
        return graph
    }

    /// Ignore everything, keep every folder walkable, then re-include the changed folders (a root file by name).
    static func scopeRules(_ paths: [String]) -> String {
        var rules = ["/**", "!/**/"]
        for path in paths {
            let folder = (path as NSString).deletingLastPathComponent
            let rule = folder.isEmpty ? "!/\(path)" : "!/\(folder)/**"
            if !rules.contains(rule) { rules.append(rule) }
        }
        return rules.joined(separator: "\n") + "\n"
    }

    /// Other relations are most of the stream and are skipped before parsing.
    static func read(_ file: URL) -> CallGraph {
        var graph = CallGraph()
        guard let reader = try? FileHandle(forReadingFrom: file) else { return graph }
        defer { try? reader.close() }
        var pending = Data()
        func take(_ line: Data) {
            guard !line.isEmpty else { return }
            let isSymbol = line.range(of: Data(#""record_type":"symbol""#.utf8)) != nil
            let isCall = !isSymbol && line.range(of: Data(#""record_type":"relation""#.utf8)) != nil
                && callTypes.contains { line.range(of: Data(#""type":"\#($0)""#.utf8)) != nil }
            guard isSymbol || isCall,
                  let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            else { return }
            if isSymbol {
                guard let id = record["id"] as? String, let kind = record["kind"] as? String,
                      cardKinds.contains(kind),
                      let name = record["name"] as? String, let path = record["file_path"] as? String,
                      let start = record["start_line"] as? Int, let end = record["end_line"] as? Int
                else { return }
                graph.symbols[id] = GraphSymbol(id: id, kind: kind, name: name, path: path, startLine: start, endLine: end)
            } else {
                guard let type = record["type"] as? String, callTypes.contains(type),
                      let from = record["from_id"] as? String, let to = record["to_id"] as? String,
                      record["target_kind"] as? String == "symbol"
                else { return }
                graph.calls.append(GraphCall(from: from, to: to,
                                             confidence: (record["confidence"] as? NSNumber)?.doubleValue ?? 0.5))
            }
        }
        while let chunk = try? reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            pending.append(chunk)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                take(pending[start..<newline])
                start = pending.index(after: newline)
            }
            pending = Data(pending[start...])
        }
        take(pending)  // A stream cut at the time limit ends mid-line; JSON parsing drops it.
        return graph
    }
}
