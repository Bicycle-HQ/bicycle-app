import Foundation

public struct GraphExit: Error {
    public let message: String
    public let code: Int32
    public init(_ message: String, code: Int32 = 1) {
        self.message = message
        self.code = code
    }
}

/// Port of `internal/evals/kb-oneshot/graph` with the same arguments and output text.
public final class GraphQuery {
    public static let defaultLimit = 40
    static let exts = ["", ".ts", ".tsx", ".js", ".jsx", ".mjs", "/index.ts", "/index.tsx", "/index.js", "/index.jsx"]
    static let selfWords: Set<String> = ["self", "Self", "cls", "this", "super", "super()"]
    static let skipDirs: Set<String> = [".git", ".build", "node_modules", "__pycache__", ".next", "dist", "build",
                                        ".venv", "venv"]

    let db: GraphDatabase
    let repo: String
    /// One build-target folder per line ("." for the top folder).
    let targetsFile: String?
    private var emitLine: (String) -> Void

    private var ancestorMap: [String: Set<String>]?
    private var fileEdgeCache: OrderedCounter<FilePair>?
    private var importEdgeCache: [String: [(String, String, String)]] = [:]
    var sourceCache: [String: SourceText] = [:]

    struct FilePair: Hashable {
        let src: Int
        let dst: Int
    }

    public init(database: GraphDatabase, repo: String, targetsFile: String? = nil,
                emit: @escaping (String) -> Void = { print($0) }) {
        self.db = database
        self.repo = repo
        self.targetsFile = targetsFile
        self.emitLine = emit
    }

    public static let commands = ["overview", "modules", "entry-points", "def", "callers", "callees", "file", "search",
                                  "grep", "ls", "brief"]

    public func run(_ command: String, _ args: [String], limit: Int) throws {
        switch command {
        case "overview": try overview(limit)
        case "modules": try modules(args, limit)
        case "def": try def(args, limit)
        case "search": try search(args, limit)
        case "callers": try callers(args, limit)
        case "callees": try callees(args, limit)
        case "file": try file(args, limit)
        case "ls": try ls(args, limit)
        case "brief": try brief(args, limit)
        case "entry-points": try entryPoints(args, limit)
        case "grep": try grep(args, limit)
        default: throw GraphExit("unknown command \(command)", code: 2)
        }
    }

    // MARK: helpers

    func emit(_ line: String) { emitLine(line) }

    func out(_ lines: [String], _ limit: Int) {
        for line in Py.prefix(lines, limit) { emit(line) }
        if lines.count > limit { emit("... \(lines.count - limit) more (raise --limit)") }
    }

    static func truthy(_ s: String?) -> Bool { !(s ?? "").isEmpty }

    static func qualified(_ container: String?, _ name: String) -> String {
        (truthy(container) ? container! + "." : "") + name
    }

    static func qualified(_ row: GraphRow) -> String { qualified(row.text("container"), row.str("name")) }

    public static func shellPath(_ path: String) -> String {
        let needs = path.unicodeScalars.contains { !Py.isWord($0) && !"@%+=:,./-".unicodeScalars.contains($0) }
        return needs ? Py.quote(path) : path
    }

    /// Words rejoined, so an unquoted path with spaces still works.
    func pathArg(_ args: [String]) -> String {
        var path = Py.strip(args.joined(separator: " "))
        let scalars = Array(path.unicodeScalars)
        if scalars.count >= 2, scalars[0] == scalars[scalars.count - 1], scalars[0] == "'" || scalars[0] == "\"" {
            path = String(String.UnicodeScalarView(scalars[1..<scalars.count - 1]))
        }
        if !repo.isEmpty {
            let root = Py.rstrip(repo, "/")
            if path.hasPrefix(root + "/") { path = String(path.dropFirst(root.count + 1)) }
        }
        while path.hasPrefix("./") { path = String(path.dropFirst(2)) }
        return Py.rstrip(path, "/")
    }

    static func likeEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    func findSymbols(_ name: String) throws -> [GraphRow] {
        let sql = "SELECT s.id, s.name, s.kind, s.container, s.line, s.end_line, f.path FROM symbols s "
            + "JOIN files f ON f.id = s.file_id WHERE "
        if name.contains("%") {
            return try db.rows(sql + "s.name LIKE ? ORDER BY f.path, s.line", [.text(name)])
        }
        if let dot = name.lastIndex(of: ".") {
            let container = String(name[..<dot])
            let base = String(name[name.index(after: dot)...])
            return try db.rows(sql + "s.name = ? AND s.container = ? ORDER BY f.path, s.line",
                               [.text(base), .text(container)])
        }
        return try db.rows(sql + "s.name = ? ORDER BY f.path, s.line", [.text(name)])
    }

    // MARK: member edges resolved by name only

    func ancestors(_ container: String) throws -> Set<String> {
        if ancestorMap == nil {
            var bases: [String: Set<String>] = [:]
            try db.each("SELECT s.name, r.name FROM refs r JOIN symbols s ON s.id = r.source_id "
                        + "WHERE r.kind = 'inherit'") { row in
                bases[row[0].string ?? "", default: []].insert(row[1].string ?? "")
            }
            ancestorMap = bases
        }
        let bases = ancestorMap!
        var seen: Set<String> = []
        var todo = [container]
        while let next = todo.popLast() {
            for b in bases[next] ?? [] where !seen.contains(b) {
                seen.insert(b)
                todo.append(b)
            }
        }
        return seen
    }

    /// Drops name-only member matches (`logger.info` to `Response.info`).
    func memberEdgeOK(_ qualifier: String?, _ sourceContainer: String?, _ targetContainer: String?,
                      _ sameFile: Bool) throws -> Bool {
        guard let target = targetContainer, !target.isEmpty else { return true }
        if let q = qualifier, !q.isEmpty, q == target || q.hasSuffix("." + target) { return true }
        if qualifier == nil || Self.selfWords.contains(qualifier!) {
            if let source = sourceContainer, !source.isEmpty {
                if source == target { return true }
                return try ancestors(source).contains(target)
            }
            return sameFile
        }
        return false
    }

    static let edgeSQL = """
        SELECT r.file_id src, t.file_id dst, r.qualifier q, s.container sc, t.container tc, r.target_id tid
        FROM refs r JOIN symbols t ON t.id = r.target_id LEFT JOIN symbols s ON s.id = r.source_id
        WHERE r.status = 1 AND r.kind != 'import' AND r.file_id != t.file_id
        """

    func fileEdges() throws -> OrderedCounter<FilePair> {
        if let cached = fileEdgeCache { return cached }
        var edges = OrderedCounter<FilePair>()
        try db.each(Self.edgeSQL) { r in
            if try memberEdgeOK(r.text("q"), r.text("sc"), r.text("tc"), false) {
                edges.add(FilePair(src: r.int("src"), dst: r.int("dst")))
            }
        }
        fileEdgeCache = edges
        return edges
    }

    // MARK: TS/JS path aliases (the graph leaves `@lib/x` imports external)

    func aliases(_ root: String) -> [(String, [String])] {
        for name in ["tsconfig.json", "jsconfig.json"] {
            let path = Py.join(root, name)
            guard Py.isfile(path) else { continue }
            guard let data = FileManager.default.contents(atPath: path),
                  let text = String(data: data, encoding: .utf8),
                  let json = OrderedJSON.parseJSONC(text) else { continue }
            let opts = json["compilerOptions"] ?? .object([])
            let base = opts["baseUrl"]?.string ?? "."
            return (opts["paths"] ?? .object([])).orderedPairs.map { key, value in
                var targets: [String] = []
                if case .array(let items) = value {
                    targets = items.compactMap(\.string).map { Py.normpath(Py.join(base, Py.rstrip($0, "*"))) }
                }
                return (Py.rstrip(key, "*"), targets)
            }
        }
        return []
    }

    static func resolveAlias(_ spec: String, _ aliasList: [(String, [String])], _ known: Set<String>) -> String? {
        for (prefix, targets) in aliasList where !prefix.isEmpty && spec.hasPrefix(prefix) {
            let rest = String(spec.dropFirst(prefix.count))
            for t in targets {
                let stem = rest.isEmpty ? t : Py.normpath(Py.join(t, rest))
                for ext in exts where known.contains(stem + ext) { return stem + ext }
            }
        }
        return nil
    }

    func importEdges(root: String? = nil) throws -> [(String, String, String)] {
        let root = root ?? repo
        if let cached = importEdgeCache[root] { return cached }
        var known: Set<String> = []
        try db.each("SELECT path FROM files") { known.insert($0[0].string ?? "") }
        let aliasList = root.isEmpty ? [] : aliases(root)
        var edges: [(String, String, String)] = []
        try db.each("SELECT f.path AS src, r.name, r.status, t.path AS dst FROM refs r JOIN files f ON f.id = r.file_id "
                    + "LEFT JOIN files t ON t.id = r.target_file_id WHERE r.kind = 'import'") { r in
            var dst = r.text("dst")
            if dst == nil && !aliasList.isEmpty {
                dst = Self.resolveAlias(r.str("name"), aliasList, known)
            }
            if let d = dst, !d.isEmpty, d != r.str("src") {
                edges.append((r.str("src"), d, r.str("name")))
            }
        }
        importEdgeCache[root] = edges
        return edges
    }

    // MARK: overview

    func overview(_ limit: Int) throws {
        let files = try db.scalar("SELECT count(*) FROM files")
        let langs = try db.rows("SELECT language, count(*) n FROM files GROUP BY language ORDER BY n DESC")
        emit("files \(files): " + langs.map { "\($0[0].string ?? "None") \($0[1].int)" }.joined(separator: ", "))
        let symbols = try db.scalar("SELECT count(*) FROM symbols")
        let resolved = try db.scalar("SELECT count(*) FROM refs WHERE kind != 'import' AND status = 1")
        let total = try db.scalar("SELECT count(*) FROM refs WHERE kind != 'import'")
        emit("definitions \(symbols); call/inherit references \(total), resolved \(resolved)")
        emit("\nfolders (graph module column): files, definitions")
        let rows = try db.rows("SELECT f.module, count(DISTINCT f.id) n, count(s.id) d FROM files f "
                               + "LEFT JOIN symbols s ON s.file_id = f.id GROUP BY f.module ORDER BY n DESC")
        out(rows.map { r in
            let module = r[0].string ?? ""
            return "  \(module.isEmpty ? "<top>" : module): \(r[1].int) files, \(r[2].int) defs"
        }, limit)
        emit("\nmost called definitions (resolved references from other files, name-only member matches dropped):")
        var counts = OrderedCounter<Int>()
        var filesBy: [Int: Set<Int>] = [:]
        var order: [Int] = []
        try db.each(Self.edgeSQL) { r in
            if try memberEdgeOK(r.text("q"), r.text("sc"), r.text("tc"), false) {
                let tid = r.int("tid")
                counts.add(tid)
                if filesBy[tid] == nil { order.append(tid) }
                filesBy[tid, default: []].insert(r.int("src"))
            }
        }
        let top = Py.prefix(Py.sortedBy(order) { a, b in
            let fa = filesBy[a]!.count, fb = filesBy[b]!.count
            return fa != fb ? fa > fb : counts[a] > counts[b]
        }, 25)
        for tid in top {
            guard let r = try db.rows("SELECT s.name, s.container, s.kind, s.line, f.path FROM symbols s JOIN files f "
                                      + "ON f.id = s.file_id WHERE s.id = ?", [.int(Int64(tid))]).first else { continue }
            emit("  \(Self.qualified(r)) [\(r.str("kind"))] \(r.str("path")):\(r.int("line"))  from \(filesBy[tid]!.count) files (\(counts[tid]) refs)")
        }
        emit("\nmost connected files (resolved call/inherit edges in + out):")
        var win: [Int: Int] = [:], wout: [Int: Int] = [:]
        for (pair, w) in try fileEdges().items {
            wout[pair.src, default: 0] += w
            win[pair.dst, default: 0] += w
        }
        let paths = try db.rows("SELECT id, path FROM files").map { ($0[0].int, $0[1].string ?? "") }
        for (fid, path) in Py.prefix(Py.sorted(paths) { -((win[$0.0] ?? 0) + (wout[$0.0] ?? 0)) }, 20) {
            emit("  \(path)  in \(win[fid] ?? 0), out \(wout[fid] ?? 0)")
        }
    }

    // MARK: modules (build targets)

    func buildTargets(paths: [String]) -> [String] {
        if let file = targetsFile, let text = try? String(contentsOfFile: file, encoding: .utf8) {
            var targets: Set<String> = []
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let t = Py.strip(String(line))
                if t.isEmpty { continue }
                targets.insert(t == "." || t == "<top>" ? "" : Py.rstrip(t, "/"))
            }
            return targets.sorted(by: Py.less)
        }
        let root = URL(fileURLWithPath: repo.isEmpty ? "." : repo)
        return RepoBuildTargets.detect(root: root, paths: paths)
    }

    static func slug(_ folder: String) -> String {
        folder.isEmpty ? "root" : folder.replacingOccurrences(of: "/", with: "-")
    }

    func modules(_ args: [String], _ limit: Int) throws {
        let paths = try db.rows("SELECT path FROM files ORDER BY path").map { $0[0].string ?? "" }
        let targets = buildTargets(paths: paths)
        let longestFirst = Py.sortedBy(targets) { a, b in a.count != b.count ? a.count > b.count : Py.less(a, b) }
        var files: [String: [String]] = [:]
        for path in paths {
            files[RepoBuildTargets.target(of: path, longestFirst: longestFirst), default: []].append(path)
        }
        let folders = files.keys.sorted(by: Py.less)
        let targetSet = Set(targets)
        let inTargets = folders.filter(targetSet.contains).count
        var lines = ["build targets (\(targets.count)): "
                     + targets.map { $0.isEmpty ? "<top>" : $0 }.joined(separator: " "),
                     "grouping: modules=\(folders.count) target=\(inTargets) folder=\(folders.count - inTargets) "
                     + "(each file in its innermost build target, else its top folder)"]
        var blocks: [String: [String]] = [:]
        for folder in folders {
            let kind = targetSet.contains(folder) ? "target" : "folder"
            let head = "  \(Self.slug(folder)) [\(kind)] \(files[folder]!.count) files: "
                + Self.shellPath(folder.isEmpty ? "./" : folder + "/")
            lines.append(head)
            blocks[Self.slug(folder)] = [head] + files[folder]!.map { "      " + Self.shellPath($0) }
        }
        guard let slug = args.first else {
            out(lines, max(limit, 200))
            return
        }
        out(blocks[slug] ?? ["no module \(slug)"], max(limit, 120))
    }

    // MARK: def, search

    func def(_ args: [String], _ limit: Int) throws {
        guard !args.isEmpty else { throw GraphExit("usage: graph def <name> [<name> ...]") }
        for (i, name) in args.enumerated() {
            if args.count > 1 { emit((i > 0 ? "\n" : "") + "== \(name)") }
            let rows = try findSymbols(name)
            let lines = rows.map { r in
                "\(Self.qualified(r)) [\(r.str("kind"))] \(r.str("path")):\(r.int("line"))-\(r.int("end_line"))"
            }
            out(lines.isEmpty ? ["no definition named " + name] : lines, limit)
        }
    }

    func search(_ args: [String], _ limit: Int) throws {
        guard let text = args.first else { throw GraphExit("usage: graph search <text>") }
        let rows = try db.rows("SELECT s.name, s.kind, s.container, s.line, s.end_line, f.path FROM symbols s JOIN files f "
                               + "ON f.id = s.file_id WHERE s.name LIKE ? ORDER BY length(s.name), f.path LIMIT 500",
                               [.text("%\(text)%")])
        // Python's `(generator) or [...]` never takes the fallback; kept for parity.
        out(rows.map { "\(Self.qualified($0)) [\($0.str("kind"))] \($0.str("path")):\($0.int("line"))" }, limit)
    }

    // MARK: callers, callees

    func callers(_ args: [String], _ limit: Int) throws {
        guard let name = args.first else { throw GraphExit("usage: graph callers <name>") }
        let targets = try findSymbols(name)
        let ids = targets.map { GraphValue.int(Int64($0.int("id"))) }
        var lines: [String] = []
        var dropped = 0
        if !ids.isEmpty {
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try db.rows("""
                SELECT f.path, r.line, r.kind, r.qualifier, s.name, s.container, t.name tname, t.container tcont,
                       r.file_id = t.file_id same
                FROM refs r JOIN files f ON f.id = r.file_id LEFT JOIN symbols s ON s.id = r.source_id
                JOIN symbols t ON t.id = r.target_id
                WHERE r.target_id IN (\(marks)) AND r.status = 1 ORDER BY f.path, r.line
                """, ids)
            for r in rows {
                if !(try memberEdgeOK(r.text("qualifier"), r.text("container"), r.text("tcont"), r.int("same") != 0)) {
                    dropped += 1
                    continue
                }
                let source = r.text("name")
                let who = Self.qualified(r.text("container"), Self.truthy(source) ? source! : "<top level>")
                let tgt = Self.qualified(r.text("tcont"), r.str("tname"))
                lines.append("\(r.str("path")):\(r.int("line")) in \(who) -> \(tgt) (\(r.str("kind")))")
            }
        }
        emit("resolved callers of \(name) (\(targets.count) definitions): \(lines.count)"
             + (dropped > 0 ? " (\(dropped) matches by method name alone dropped)" : ""))
        out(lines, limit)
        let base = name.lastIndex(of: ".").map { String(name[name.index(after: $0)...]) } ?? name
        if !base.contains("%") {
            let rows = try db.rows("""
                SELECT f.path, count(*) n, min(r.line) l FROM refs r JOIN files f ON f.id = r.file_id
                                              WHERE r.name = ? AND r.kind != 'import' AND r.status != 1
                                              GROUP BY f.path ORDER BY n DESC
                """, [.text(base)])
            if !rows.isEmpty {
                let sum = rows.reduce(0) { $0 + $1.int("n") }
                emit("\nunresolved references by the name \(Py.repr(base)) (may be another type's): \(sum) in \(rows.count) files")
                out(rows.map { "  \($0.str("path")):\($0.int("l")) (\($0.int("n")))" }, min(limit, 20))
            }
        }
    }

    func callees(_ args: [String], _ limit: Int) throws {
        guard let name = args.first else { throw GraphExit("usage: graph callees <name>") }
        let sources = try findSymbols(name)
        if sources.isEmpty {
            emit("no definition named " + name)
            return
        }
        for src in sources.prefix(5) {
            emit("\(Self.qualified(src)) \(src.str("path")):\(src.int("line"))-\(src.int("end_line"))")
            let rows = try db.rows("""
                SELECT r.line, r.name, r.kind, r.status, r.qualifier, t.name tname, t.container tcont, tf.path tpath,
                       t.line tline, r.file_id = t.file_id same
                FROM refs r LEFT JOIN symbols t ON t.id = r.target_id LEFT JOIN files tf ON tf.id = t.file_id
                WHERE r.source_id = ? AND r.kind != 'import' ORDER BY r.line
                """, [.int(Int64(src.int("id")))])
            var kept = Set<Int>()
            var resolved: [GraphRow] = []
            for (i, r) in rows.enumerated() where r.int("status") == 1 && Self.truthy(r.text("tpath")) {
                if try memberEdgeOK(r.text("qualifier"), src.text("container"), r.text("tcont"), r.int("same") != 0) {
                    kept.insert(i)
                    resolved.append(r)
                }
            }
            struct Key: Hashable { let path: String; let line: Int }
            var seen = Set<Key>()
            var lines: [String] = []
            for r in resolved {
                let key = Key(path: r.str("tpath"), line: r.int("tline"))
                if !seen.insert(key).inserted { continue }
                let tgt = Self.qualified(r.text("tcont"), r.str("tname"))
                lines.append("  line \(r.int("line")): \(tgt) -> \(r.str("tpath")):\(r.int("tline"))")
            }
            out(lines, limit)
            var other = OrderedCounter<String>()
            for (i, r) in rows.enumerated() where !kept.contains(i) { other.add(r.str("name")) }
            if !other.isEmpty {
                emit("  unresolved or external: " + other.mostCommon(25).map(\.0).joined(separator: ", "))
            }
        }
        if sources.count > 5 {
            emit("... \(sources.count - 5) more definitions named \(name); use Type.name")
        }
    }

    // MARK: file

    func file(_ args: [String], _ limit: Int) throws {
        guard !args.isEmpty else { throw GraphExit("usage: graph file <path> [<path> ...]") }
        let joined = pathArg(args)
        let exists = try !db.rows("SELECT 1 FROM files WHERE path = ?", [.text(joined)]).isEmpty
        if args.count == 1 || exists {
            try oneFile([joined], limit)
            return
        }
        for (i, a) in args.enumerated() {
            emit((i > 0 ? "\n" : "") + "== \(a)")
            try oneFile([a], limit)
        }
    }

    func oneFile(_ args: [String], _ limit: Int) throws {
        let path = pathArg(args)
        guard let row = try db.rows("SELECT id, path, language, module FROM files WHERE path = ?", [.text(path)]).first else {
            let cands = try db.rows("SELECT path FROM files WHERE path LIKE ? ESCAPE '\\' LIMIT 10",
                                    [.text("%" + Self.likeEscape(path) + "%")])
            var message = "no such file in the graph"
            if !cands.isEmpty {
                message += "; did you mean: " + cands.map { Self.shellPath($0[0].string ?? "") }.joined(separator: ", ")
            }
            if Py.isdir(Py.join(repo, path)) { message += "; for a folder use graph ls \(Self.shellPath(path))" }
            emit(message)
            return
        }
        let fid = row.int("id")
        let rowPath = row.str("path")
        emit("\(rowPath) (\(row.str("language")), folder \(row.str("module")))")
        let syms = try db.rows("SELECT name, kind, container, line, end_line FROM symbols WHERE file_id = ? ORDER BY line",
                               [.int(Int64(fid))])
        emit("definitions: \(syms.count)")
        out(syms.map { "  \(Self.qualified($0)) [\($0.str("kind"))] :\($0.int("line"))-\($0.int("end_line"))" }, limit)
        let edges = try importEdges()
        let imports = Set(edges.filter { $0.0 == rowPath }.map(\.1)).sorted(by: Py.less)
        let importers = Set(edges.filter { $0.1 == rowPath }.map(\.0)).sorted(by: Py.less)
        emit("imports (in-repo): \(imports.count)")
        out(imports.map { "  \(Self.shellPath($0))" }, min(limit, 25))
        emit("imported by: \(importers.count)")
        out(importers.map { "  \(Self.shellPath($0))" }, min(limit, 25))
        var paths: [Int: String] = [:]
        try db.each("SELECT id, path FROM files") { paths[$0[0].int] = $0[1].string ?? "" }
        let fileEdges = try fileEdges().items
        let ins = Py.sorted(fileEdges.filter { $0.0.dst == fid }.map { (Self.shellPath(paths[$0.0.src] ?? ""), $0.1) }) { -$0.1 }
        let outs = Py.sorted(fileEdges.filter { $0.0.src == fid }.map { (Self.shellPath(paths[$0.0.dst] ?? ""), $0.1) }) { -$0.1 }
        emit("files that reference it (resolved calls/inherits, weight): \(ins.count)")
        out(ins.map { "  \($0.0) (\($0.1))" }, min(limit, 20))
        emit("files it references: \(outs.count)")
        out(outs.map { "  \($0.0) (\($0.1))" }, min(limit, 20))
    }

    // MARK: ls

    func ls(_ args: [String], _ limit: Int) throws {
        let root = Py.realpath(repo.isEmpty ? "." : repo)
        let given = args.isEmpty ? "" : pathArg(args)
        let full = Py.realpath(Py.join(root, given))
        if full != root && !full.hasPrefix(root + "/") {
            throw GraphExit("graph ls lists folders inside the repository only")
        }
        if !Py.isdir(full) {
            emit("no folder \(Self.shellPath(given)) in the repository"
                 + (Py.isfile(full) ? "; it is a file: use graph file " + Self.shellPath(given) : ""))
            return
        }
        let rel = Py.relpath(full, root)
        let prefix = rel == "." ? "" : rel + "/"
        var perFile: [String: (String, Int)] = [:]
        try db.each("SELECT f.path, f.language, count(s.id) FROM files f LEFT JOIN symbols s ON s.file_id = f.id "
                    + "WHERE f.path LIKE ? ESCAPE '\\' GROUP BY f.id", [.text(Self.likeEscape(prefix) + "%")]) {
            perFile[$0[0].string ?? ""] = ($0[1].string ?? "", $0[2].int)
        }
        var below: [String: (Int, Int)] = [:]
        for (path, (_, n)) in perFile {
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                let head = String(rest[..<slash])
                let current = below[head] ?? (0, 0)
                below[head] = (current.0 + 1, current.1 + n)
            }
        }
        let names: [String]
        do {
            names = Py.sorted(try Py.listdir(full)) { $0.lowercased() }
        } catch let error as GraphError {
            throw GraphExit(error.description)
        }
        let dirs = names.filter { !$0.hasPrefix(".") && !Self.skipDirs.contains($0) && Py.isdir(Py.join(full, $0)) }
        let files = names.filter { !$0.hasPrefix(".") && Py.isfile(Py.join(full, $0)) }
        emit("\(Self.shellPath(prefix.isEmpty ? "./" : prefix)): \(dirs.count) folders, \(files.count) files")
        var lines: [String] = []
        for d in dirs {
            let (nf, nd) = below[d] ?? (0, 0)
            lines.append("  \(Self.shellPath(prefix + d + "/"))  \(nf) code files, \(nd) definitions")
        }
        for f in files {
            if let (lang, n) = perFile[prefix + f], !lang.isEmpty {
                lines.append("  \(Self.shellPath(prefix + f))  \(lang), \(n) definitions")
            } else {
                lines.append("  \(Self.shellPath(prefix + f))  not in the graph")
            }
        }
        out(lines, max(limit, 80))
    }
}

extension Py {
    /// Python's `sorted` with a tuple key.
    static func sortedBy<T>(_ items: [T], _ less: (T, T) -> Bool) -> [T] {
        items.enumerated().sorted { a, b in
            if less(a.element, b.element) { return true }
            if less(b.element, a.element) { return false }
            return a.offset < b.offset
        }.map(\.element)
    }
}
