import Foundation

// `grep` uses ICU, not Python's `re`; known differences are the "expected" cases in parity.sh.

extension GraphQuery {
    static let briefChars = 28_000  // about 7k tokens
    static let typeKinds: Set<String> = ["class", "interface", "type", "struct", "enum", "protocol"]
    static let callKinds: Set<String> = ["function", "method"]

    static let entryFile = try! NSRegularExpression(pattern:
        #"(^|/)(main\.(swift|py|go|rs|ts|js|c)|__main__\.py|cmdline\.py|cli\.py|manage\.py|"#
        + #"middleware\.(ts|js)|route\.(ts|js)|page\.(tsx|jsx|ts|js)|layout\.(tsx|jsx)|"#
        + #"server\.(ts|js|py)|app\.py|index\.(ts|js))$|[A-Za-z]+(App|Main)\.swift$"#)
    static let privateDecl = try! NSRegularExpression(pattern: #"^(?:@\w+\s+)*(?:private|fileprivate)\b"#)
    static let projectScripts = try! NSRegularExpression(pattern: #"\[project\.scripts\](.*?)(\n\[|\z)"#,
                                                         options: .dotMatchesLineSeparators)
    static let consoleScripts = try! NSRegularExpression(pattern: #"console_scripts[^\n]*\n(.*?)(\n\S|\z)"#,
                                                         options: .dotMatchesLineSeparators)
    static let executableTarget = try! NSRegularExpression(pattern: #"\.executableTarget\(\s*name:\s*"([^"]+)""#)

    static func search(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    func sourceLines(_ root: String, _ path: String) -> SourceText {
        let full = Py.join(root, path)
        if let cached = sourceCache[full] { return cached }
        let text = SourceText.read(full) ?? SourceText(bytes: [])
        sourceCache[full] = text
        return text
    }

    // MARK: entry-points

    func entryPoints(_ args: [String], _ limit: Int) throws {
        emit("declared in manifests:")
        var found = false
        let pkg = Py.join(repo, "package.json")
        if Py.isfile(pkg), let data = FileManager.default.contents(atPath: pkg),
           let text = String(data: data, encoding: .utf8), let json = OrderedJSON.parse(text) {
            if case .object = json["scripts"] ?? .null {
                for (k, v) in json["scripts"]!.orderedPairs { emit("  package.json script \(k): \(v.pyStr)") }
            }
            if let bin = json["bin"], bin.truthy { emit("  package.json bin: \(bin.pyStr)") }
            if let main = json["main"], main.truthy { emit("  package.json main: \(main.pyStr)") }
            found = true
        }
        for name in ["pyproject.toml", "setup.cfg", "setup.py"] {
            let path = Py.join(repo, name)
            guard Py.isfile(path), let text = Py.readText(path) else { continue }
            let ns = text as NSString
            let range = NSRange(location: 0, length: ns.length)
            guard let m = Self.projectScripts.firstMatch(in: text, range: range)
                    ?? Self.consoleScripts.firstMatch(in: text, range: range) else { continue }
            for line in Py.prefix(Py.splitlines(Py.strip(ns.substring(with: m.range(at: 1)))), 10) {
                emit("  \(name): \(Py.strip(line))")
            }
            found = true
        }
        let swiftpkg = Py.join(repo, "Package.swift")
        if Py.isfile(swiftpkg), let text = Py.readText(swiftpkg) {
            let ns = text as NSString
            for m in Self.executableTarget.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                emit("  Package.swift executable target: \(ns.substring(with: m.range(at: 1)))")
                found = true
            }
        }
        if !found { emit("  (none found)") }
        emit("\nentry-looking files (main, CLI, routes, pages, *App.swift):")
        let paths = try db.rows("SELECT path FROM files ORDER BY path").map { $0[0].string ?? "" }
        var picked = Set<String>()
        var marked = Set<String>()
        for p in paths {
            let lower = p.lowercased()
            if Self.search(Self.entryFile, p) && !lower.contains("/test") && !lower.hasPrefix("test") { picked.insert(p) }
            if p.hasSuffix(".swift"), let text = SourceText.read(Py.join(repo, p)), text.contains("@main") {
                marked.insert(p)
                picked.insert(p)
            }
        }
        out(picked.sorted(by: Py.less).map { "  \($0)" + (marked.contains($0) ? " (@main)" : "") }, limit)
        emit("\nroots of the call graph (definitions nothing in the repo calls, that call the most):")
        let rows = try db.rows("""
            SELECT s.name, s.container, s.kind, s.line, f.path, count(r.id) calls FROM symbols s
                JOIN files f ON f.id = s.file_id JOIN refs r ON r.source_id = s.id AND r.status = 1
                WHERE s.kind IN ('function', 'method') AND NOT EXISTS (SELECT 1 FROM refs x WHERE x.target_id = s.id)
                  AND lower(f.path) NOT LIKE '%test%'
                GROUP BY s.id ORDER BY calls DESC LIMIT ?
            """, [.int(Int64(min(limit, 25)))])
        for r in rows {
            emit("  \(Self.qualified(r)) \(r.str("path")):\(r.int("line"))  calls \(r.int("calls")) resolved")
        }
    }

    // MARK: grep

    static func icuPattern(_ pattern: String) -> String {
        var p = pattern.replacingOccurrences(of: "(?P<", with: "(?<")
        if p.contains("(?P=") {
            p = p.replacingOccurrences(of: #"\(\?P=(\w+)\)"#, with: #"\\k<$1>"#, options: .regularExpression)
        }
        return p
    }

    /// True when a per-line match implies a whole-file match, so files with none can be skipped.
    static func prefilterSafe(_ pattern: String) -> Bool {
        for bad in [#"\A"#, #"\z"#, #"\Z"#, #"\G"#] where pattern.contains(bad) { return false }
        var rest = Substring(pattern)
        while let r = rest.range(of: "(?") {
            let after = rest[r.upperBound...]
            if after.hasPrefix(":") {
            } else if after.hasPrefix("<"), let c = after.dropFirst().first, c.isLetter {
            } else {
                return false
            }
            rest = after
        }
        return true
    }

    /// Line breaks Python's `splitlines` knows and ICU's multiline anchors may not.
    static func hasOddBreaks(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return false }
        return [0x0B, 0x0C, 0x1C, 0x1D, 0x1E].contains { memchr(base, Int32($0), bytes.count) != nil }
    }

    func grep(_ args: [String], _ limit: Int) throws {
        let usage = "usage: graph grep <regex> [folder-or-file] [-i] [-C N]"
        var ignoreCase = false
        var context = 0
        var rest: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-i" {
                ignoreCase = true
            } else if a == "-C" || a == "--context", i + 1 < args.count {
                guard let n = Int(Py.strip(args[i + 1])) else {
                    throw GraphExit("invalid literal for int() with base 10: \(Py.repr(args[i + 1]))")
                }
                context = max(0, min(n, 10))
                i += 1
            } else {
                rest.append(a)
            }
            i += 1
        }
        guard !rest.isEmpty else { throw GraphExit(usage) }
        let regex: NSRegularExpression
        let pattern = Self.icuPattern(rest[0])
        let options: NSRegularExpression.Options = ignoreCase ? [.caseInsensitive] : []
        do {
            regex = try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            throw GraphExit("bad regex: \(Py.repr(rest[0])) is not a valid ICU regular expression")
        }
        let wholeFile = Self.prefilterSafe(pattern)
            ? try? NSRegularExpression(pattern: pattern, options: options.union(.anchorsMatchLines)) : nil
        let scope = rest.count > 1 ? pathArg(Array(rest.dropFirst())) : ""
        let root = repo.isEmpty ? "." : repo
        let files = try db.rows("SELECT id, path FROM files WHERE ? = '' OR path = ? OR path LIKE ? ORDER BY path",
                                [.text(scope), .text(scope), .text(scope + "/%")])
        if files.isEmpty {
            throw GraphExit("no graph files under \(Py.repr(scope)); for files the graph does not index (manifests, plists, "
                            + "env files, docs) use the Grep tool")
        }
        var linesOut: [String] = []
        var hits = 0
        var hitFiles = 0
        for f in files {
            guard let data = FileManager.default.contents(atPath: Py.join(root, f.str("path"))),
                  !Py.isdir(Py.join(root, f.str("path"))) else { continue }
            // Matched within each line's range so anchors and lookaround behave as on the line alone.
            let ns = NSString(string: String(decoding: data, as: UTF8.self))
            if let wholeFile, !data.withUnsafeBytes(Self.hasOddBreaks),
               wholeFile.firstMatch(in: ns as String, range: NSRange(location: 0, length: ns.length)) == nil {
                continue
            }
            var units = [unichar](repeating: 0, count: ns.length)
            ns.getCharacters(&units, range: NSRange(location: 0, length: ns.length))
            let ranges = units.withUnsafeBufferPointer { SourceText.lineBounds(utf16: $0) }
            let haystack = ns as String
            var matched: [Int] = []
            for (k, range) in ranges.enumerated() where regex.firstMatch(in: haystack, range: range) != nil {
                matched.append(k + 1)
            }
            if matched.isEmpty { continue }
            func line(_ n: Int) -> String { ns.substring(with: ranges[n - 1]) }
            hitFiles += 1
            let syms = try db.rows("SELECT name, container, kind, line, end_line FROM symbols WHERE file_id = ?",
                                   [.int(Int64(f.int("id")))])
            func enclosing(_ n: Int) -> String {
                var best: GraphRow?
                for s in syms where s.int("line") <= n && n <= s.int("end_line") {
                    if best == nil || s.int("end_line") - s.int("line") < best!.int("end_line") - best!.int("line") {
                        best = s
                    }
                }
                return best.map { " [in \(Self.qualified($0))]" } ?? ""
            }
            let shown = Self.shellPath(f.str("path"))
            for n in matched {
                hits += 1
                if context > 0 {
                    let lo = max(1, n - context), hi = min(ranges.count, n + context)
                    linesOut.append("\(shown):\(n)\(enclosing(n))")
                    for k in lo...hi {
                        linesOut.append("  \(k == n ? ">" : " ")\(k): \(Py.head(Py.rstripSpace(line(k)), 200))")
                    }
                } else {
                    linesOut.append("\(shown):\(n)\(enclosing(n)): \(Py.head(Py.strip(line(n)), 200))")
                }
            }
        }
        if hits == 0 {
            emit("nothing matches in the graph's source files; for manifests, plists, env files and docs use "
                 + "the Grep tool")
            return
        }
        emit("\(hits) matching lines in \(hitFiles) files")
        out(linesOut, context > 0 ? limit * (2 * context + 2) : limit)
    }

    // MARK: brief

    func signature(_ root: String, _ path: String, _ line: Int, width: Int = 130) -> String {
        let lines = sourceLines(root, path)
        guard line > 0, line <= lines.count else { return "" }
        var text = ""
        var depth = 0
        for k in (line - 1)..<min(line + 3, lines.count) {
            let part = Py.strip(lines[k])
            text = Py.strip(text + " " + part)
            for c in part.unicodeScalars {
                switch c {
                case "(", "[", "<": depth += 1
                case ")", "]", ">": depth -= 1
                default: break
                }
            }
            if depth <= 0 { break }
        }
        var collapsed = String.UnicodeScalarView()
        var inSpace = false
        for c in text.unicodeScalars {
            if Py.isSpace(c) {
                if !inSpace { collapsed.append(" ") }
                inSpace = true
            } else {
                collapsed.append(c)
                inSpace = false
            }
        }
        while collapsed.last == "{" { collapsed.removeLast() }
        let result = Py.rstripSpace(String(collapsed))
        return Py.len(result) <= width ? result : Py.head(result, width - 1) + "…"
    }

    static func isPrivate(_ name: String, _ sig: String) -> Bool {
        if name.hasPrefix("_") && name != "__init__" { return true }
        return search(privateDecl, sig)
    }

    static func groupOf(_ path: String, _ depth: Int) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropLast()
        let joined = parts.prefix(depth).joined(separator: "/")
        return joined.isEmpty ? "<top>" : joined
    }

    func brief(_ args: [String], _ limit: Int) throws {
        let root = Py.realpath(repo.isEmpty ? "." : repo)
        var rel = args.isEmpty ? "" : pathArg(args)
        if rel == "." { rel = "" }
        let prefix = rel.isEmpty ? "" : rel + "/"
        let files = try db.rows("SELECT id, path, language FROM files WHERE path LIKE ? ESCAPE '\\' ORDER BY path",
                                [.text(Self.likeEscape(prefix) + "%")])
        if files.isEmpty {
            let full = Py.join(root, rel)
            emit("no code files under \(Self.shellPath(rel.isEmpty ? "./" : rel)) in the graph"
                 + (Py.isfile(full) ? "; it is a file: use graph file " + Self.shellPath(rel) : ""))
            return
        }
        let inside = Set(files.map { $0.int("id") })
        let insideArgs = inside.map { GraphValue.int(Int64($0)) }
        let marks = Array(repeating: "?", count: inside.count).joined(separator: ",")
        var pathOf: [Int: String] = [:]
        try db.each("SELECT id, path FROM files") { pathOf[$0[0].int] = $0[1].string ?? "" }
        let depth = rel.isEmpty ? 1 : max(1, rel.split(separator: "/", omittingEmptySubsequences: false).count)
        let syms = try db.rows("SELECT s.id, s.name, s.kind, s.container, s.line, s.file_id FROM symbols s "
                               + "WHERE s.file_id IN (\(marks)) ORDER BY s.file_id, s.line", insideArgs)
        var byFile: [Int: [GraphRow]] = [:]
        for s in syms { byFile[s.int("file_id"), default: []].append(s) }
        var outdeg: [Int: Int] = [:]
        try db.each("SELECT r.source_id FROM refs r JOIN symbols s ON s.id = r.source_id WHERE r.status = 1 AND r.kind != 'import' "
                    + "AND s.file_id IN (\(marks))", insideArgs) { outdeg[$0[0].int, default: 0] += 1 }

        var inRefs = OrderedCounter<Int>()
        var inGroups = OrderedCounter<String>(), outGroups = OrderedCounter<String>()
        var inGroupSyms: [String: OrderedCounter<String>] = [:], outGroupSyms: [String: OrderedCounter<String>] = [:]
        var fileIn: [Int: Int] = [:], fileOut: [Int: Int] = [:]
        var calledOutsideFile: [Int: Int] = [:]
        try db.each("""
            SELECT r.file_id src, t.file_id dst, r.target_id tid, r.qualifier q, s.container sc, t.container tc,
                               t.name tname
                        FROM refs r JOIN symbols t ON t.id = r.target_id LEFT JOIN symbols s ON s.id = r.source_id
                        WHERE r.status = 1 AND r.kind != 'import' AND r.file_id != t.file_id
            """) { r in
            let src = r.int("src"), dst = r.int("dst")
            let srcIn = inside.contains(src), dstIn = inside.contains(dst)
            guard srcIn || dstIn, try memberEdgeOK(r.text("q"), r.text("sc"), r.text("tc"), false) else { return }
            let tname = Self.qualified(r.text("tc"), r.str("tname"))
            let tid = r.int("tid")
            if dstIn {
                calledOutsideFile[tid, default: 0] += 1
                fileIn[dst, default: 0] += 1
            }
            if srcIn { fileOut[src, default: 0] += 1 }
            if dstIn && !srcIn {
                let g = Self.groupOf(pathOf[src] ?? "", depth)
                inRefs.add(tid)
                inGroups.add(g)
                inGroupSyms[g, default: OrderedCounter()].add(tname)
            } else if srcIn && !dstIn {
                let g = Self.groupOf(pathOf[dst] ?? "", depth)
                outGroups.add(g)
                outGroupSyms[g, default: OrderedCounter()].add(tname)
            }
        }

        var impOut: [String: OrderedCounter<String>] = [:], impIn: [String: OrderedCounter<String>] = [:]
        let insidePaths = Set(files.map { $0.str("path") })
        var importedBy: [String: Int] = [:]
        for (src, dst, _) in try importEdges(root: root) {
            if insidePaths.contains(dst) { importedBy[dst, default: 0] += 1 }
            if insidePaths.contains(src) && !insidePaths.contains(dst) {
                impOut[Self.groupOf(dst, depth), default: OrderedCounter()].add(dst)
            } else if insidePaths.contains(dst) && !insidePaths.contains(src) {
                impIn[Self.groupOf(src, depth), default: OrderedCounter()].add(dst)
            }
        }

        var totalLines = 0
        var lang = OrderedCounter<String>()
        var rows: [(GraphRow, Int)] = []
        for f in files {
            let n = sourceLines(root, f.str("path")).count
            totalLines += n
            lang.add(f.text("language") ?? "None")
            rows.append((f, n))
        }
        var sections: [[String]] = []

        var head = ["brief \(Self.shellPath(prefix.isEmpty ? "./" : prefix)): \(files.count) code files, \(totalLines) lines, "
                    + "\(syms.count) definitions; " + lang.mostCommon().map { "\($0.0) \($0.1)" }.joined(separator: ", ")]
        var subOrder: [String] = []
        var sub: [String: (Int, Int, Int)] = [:]
        let prefixLength = Py.len(prefix)
        for (f, n) in rows {
            let rest = Py.dropHead(f.str("path"), prefixLength)
            guard let slash = rest.firstIndex(of: "/") else { continue }
            let name = String(rest[..<slash])
            if sub[name] == nil { subOrder.append(name) }
            let current = sub[name] ?? (0, 0, 0)
            sub[name] = (current.0 + 1, current.1 + n, current.2 + (byFile[f.int("id")]?.count ?? 0))
        }
        if !sub.isEmpty {
            head.append("subfolders: files, lines, definitions")
            for name in Py.sorted(subOrder, by: { -sub[$0]!.1 }) {
                let (nf, nl, nd) = sub[name]!
                head.append("  \(Self.shellPath(prefix + name + "/"))  \(nf) files, \(nl) lines, \(nd) defs")
            }
        }
        sections.append(head)

        func defs(_ f: GraphRow) -> Int { byFile[f.int("id")]?.count ?? 0 }
        let ranked = Py.sorted(rows) { fr -> Int in
            let f = fr.0
            return -((fileIn[f.int("id")] ?? 0) * 2 + (importedBy[f.str("path")] ?? 0) * 2
                     + (fileOut[f.int("id")] ?? 0) + defs(f))
        }
        var flines = ["\nfiles (most connected first): language, lines, definitions, resolved refs in/out from other files, "
                      + "imported by"]
        let maxFiles = 50
        for (f, n) in Py.prefix(ranked, maxFiles) {
            let id = f.int("id")
            flines.append("  \(Self.shellPath(f.str("path")))  \(f.text("language") ?? "None"), \(n) lines, \(defs(f)) defs, "
                          + "in \(fileIn[id] ?? 0)/out \(fileOut[id] ?? 0), imported by \(importedBy[f.str("path")] ?? 0)")
        }
        var cutNotes: [String] = []
        if ranked.count > maxFiles {
            cutNotes.append("\(ranked.count - maxFiles) least connected files left out of the file list")
        }
        sections.append(flines)

        func linkLines(_ arrow: String, _ groups: OrderedCounter<String>, _ groupSyms: [String: OrderedCounter<String>],
                       _ imps: [String: OrderedCounter<String>]) -> [String] {
            func imported(_ g: String) -> Int { imps[g]?.items.reduce(0) { $0 + $1.1 } ?? 0 }
            let keys = Set(groups.keys).union(imps.keys)
            // Ties by folder name, as the Python tool sorts.
            let order = Py.sortedBy(Array(keys)) { a, b in
                let sa = groups[a] + imported(a), sb = groups[b] + imported(b)
                return sa != sb ? sa > sb : Py.less(a, b)
            }
            var lines: [String] = []
            for g in Py.prefix(order, 12) {
                var parts: [String] = []
                if groups[g] > 0 {
                    parts.append("calls \(groups[g]): " + (groupSyms[g]?.mostCommon(5) ?? []).map { "\($0.0) \($0.1)" }
                        .joined(separator: ", "))
                }
                if imported(g) > 0 {
                    parts.append("imports \(imported(g)): " + imps[g]!.mostCommon(4).map { "\(Self.shellPath($0.0)) \($0.1)" }
                        .joined(separator: ", "))
                }
                lines.append("  \(arrow) \(Self.shellPath(g))  " + parts.joined(separator: "; "))
            }
            return lines.isEmpty ? ["  none resolved"] : lines
        }

        var links = ["\noutgoing links: other folders this folder calls or imports (resolved), top targets"]
        links += linkLines("->", outGroups, outGroupSyms, impOut)
        links.append("incoming links: other folders that call or import this folder, what they use "
                     + "(imports list this folder's files)")
        links += linkLines("<-", inGroups, inGroupSyms, impIn)
        sections.append(links)

        var entry = ["\nlikely entry points:"]
        let marked = rows.map { $0.0.str("path") }.filter { p in
            Self.search(Self.entryFile, p)
                || (p.hasSuffix(".swift") && sourceLines(root, p).contains("@main"))
        }
        for p in Py.prefix(marked, 10) { entry.append("  file \(Self.shellPath(p))") }
        var symByID: [Int: GraphRow] = [:]
        for s in syms { symByID[s.int("id")] = s }
        for (sid, c) in inRefs.mostCommon(10) {
            guard let s = symByID[sid] else { continue }
            entry.append("  used from outside \(Self.qualified(s)) \(pathOf[s.int("file_id")] ?? ""):\(s.int("line")) (\(c) refs)")
        }
        let roots = try db.rows("""
            SELECT s.id, count(r.id) calls FROM symbols s JOIN refs r ON r.source_id = s.id AND r.status = 1
                    WHERE s.file_id IN (\(marks)) AND s.kind IN ('function', 'method')
                      AND NOT EXISTS (SELECT 1 FROM refs x WHERE x.target_id = s.id)
                    GROUP BY s.id ORDER BY calls DESC LIMIT 8
            """, insideArgs)
        for r in roots {
            guard let s = symByID[r.int("id")] else { continue }
            entry.append("  root (nothing calls it, calls \(r.int("calls"))) \(Self.qualified(s)) "
                         + "\(pathOf[s.int("file_id")] ?? ""):\(s.int("line"))")
        }
        if entry.count == 1 { entry.append("  none found") }
        sections.append(entry)

        func size(_ lines: [String]) -> Int { lines.reduce(0) { $0 + Py.len($1) + 1 } }
        var budget = Self.briefChars - sections.reduce(0) { $0 + size($1) } - 400
        var symLines = ["\nkey symbols per file, most connected files first (types with their public members, top-level "
                        + "functions, upper-case constants; private left out; [n ext] = refs from other files): line, signature"]
        var cutFiles: [String] = []
        var shortFiles = 0
        var cutSyms = 0

        typealias Entry = (s: GraphRow, sig: String, ext: Int)
        func mark(_ ext: Int) -> String { ext != 0 ? " [\(ext) ext]" : "" }
        func fileBlock(_ f: GraphRow, compact: Bool) -> ([String], Int)? {
            let own = byFile[f.int("id")] ?? []
            let typeNames = Set(own.filter { Self.typeKinds.contains($0.str("kind")) }.map { $0.str("name") })
            var members: [String: [Entry]] = [:]
            var tops: [Entry] = []
            for s in own {
                let kind = s.str("kind"), cont = s.text("container")
                if !Self.typeKinds.contains(kind) && !Self.callKinds.contains(kind) && kind != "constant" { continue }
                let sig = signature(root, f.str("path"), s.int("line"))
                if Self.isPrivate(s.str("name"), sig) { continue }
                let ext = calledOutsideFile[s.int("id")] ?? 0
                if Self.typeKinds.contains(kind) {
                    tops.append((s, sig, ext))
                } else if !Self.truthy(cont) {
                    if kind == "constant" && !(Py.isUpper(s.str("name")) || ext != 0) { continue }
                    tops.append((s, sig, ext))
                } else if typeNames.contains(cont!) && (Self.callKinds.contains(kind) || ext != 0) {
                    members[cont!, default: []].append((s, sig, ext))
                }
            }
            if tops.isEmpty && members.isEmpty { return nil }
            let count = tops.count + members.values.reduce(0) { $0 + $1.count }
            var block = ["  \(Self.shellPath(f.str("path")))"]
            let funcs = tops.filter { !Self.typeKinds.contains($0.s.str("kind")) }
            let types = tops.filter { Self.typeKinds.contains($0.s.str("kind")) }
            let (typeCap, memberCap, funcCap) = compact ? (6, 0, 4) : (12, 8, 10)
            func byExtThenLine(_ a: Entry, _ b: Entry) -> Bool {
                a.ext != b.ext ? a.ext > b.ext : a.s.int("line") < b.s.int("line")
            }
            let typesRanked = Py.sortedBy(types, byExtThenLine)
            for t in Py.sorted(Array(Py.prefix(typesRanked, typeCap)), by: { $0.s.int("line") }) {
                block.append("    :\(t.s.int("line")) \(t.sig.isEmpty ? Self.qualified(t.s) : t.sig)\(mark(t.ext))")
                let mem = members[t.s.str("name")] ?? []
                let initNames: Set<String> = ["__init__", "init", "constructor"]
                let ordered = Py.sortedBy(mem) { a, b in
                    let ia = !initNames.contains(a.s.str("name")), ib = !initNames.contains(b.s.str("name"))
                    if ia != ib { return !ia }
                    let wa = a.ext * 3 + (outdeg[a.s.int("id")] ?? 0), wb = b.ext * 3 + (outdeg[b.s.int("id")] ?? 0)
                    if wa != wb { return wa > wb }
                    return a.s.int("line") < b.s.int("line")
                }
                for m in Py.sorted(Array(Py.prefix(ordered, memberCap)), by: { $0.s.int("line") }) {
                    block.append("      :\(m.s.int("line")) \(m.sig.isEmpty ? m.s.str("name") : m.sig)\(mark(m.ext))")
                }
                if mem.count > memberCap && memberCap != 0 { block.append("      … \(mem.count - memberCap) more members") }
            }
            if types.count > typeCap { block.append("    … \(types.count - typeCap) more types") }
            let funcsRanked = Py.sortedBy(funcs, byExtThenLine)
            for t in Py.sorted(Array(Py.prefix(funcsRanked, funcCap)), by: { $0.s.int("line") }) {
                block.append("    :\(t.s.int("line")) \(t.sig.isEmpty ? Self.qualified(t.s) : t.sig)\(mark(t.ext))")
            }
            if funcs.count > funcCap { block.append("    … \(funcs.count - funcCap) more functions/constants") }
            return (block, count)
        }

        for (f, _) in ranked {
            guard let full = fileBlock(f, compact: false) else { continue }
            var (block, count) = full
            var blockSize = size(block)
            if blockSize > budget || blockSize > Self.briefChars / 6 {
                (block, count) = fileBlock(f, compact: true)!
                blockSize = size(block)
                shortFiles += 1
            }
            if blockSize > budget {
                cutFiles.append(f.str("path"))
                cutSyms += count
                shortFiles -= 1
                continue
            }
            budget -= blockSize
            symLines.append(contentsOf: block)
        }
        sections.append(symLines)
        if shortFiles != 0 {
            cutNotes.append("\(shortFiles) files shown in short form (types and a few functions, no members)")
        }
        if !cutFiles.isEmpty {
            cutNotes.append("key symbols for \(cutFiles.count) files (\(cutSyms) symbols) cut to stay under about "
                            + "\(Self.briefChars / 4) tokens; use graph file or graph brief on a subfolder for: "
                            + Py.prefix(cutFiles, 15).map(Self.shellPath).joined(separator: ", ")
                            + (cutFiles.count > 15 ? " …" : ""))
        }
        for section in sections {
            for line in section { emit(line) }
        }
        emit("\ncut: " + (cutNotes.isEmpty ? "nothing" : cutNotes.joined(separator: "; ")))
    }
}

extension OrderedJSON {
    var truthy: Bool {
        switch self {
        case .object(let pairs): return !pairs.isEmpty
        case .array(let items): return !items.isEmpty
        case .string(let s): return !s.isEmpty
        case .number(let d): return d != 0
        case .bool(let b): return b
        case .null: return false
        }
    }

    var pyStr: String {
        if case .string(let s) = self { return s }
        return pyRepr
    }

    /// Whole numbers print as ints (the parser does not keep "1" apart from "1.0").
    var pyRepr: String {
        switch self {
        case .object: return "{" + orderedPairs.map { Py.repr($0.0) + ": " + $0.1.pyRepr }.joined(separator: ", ") + "}"
        case .array(let items): return "[" + items.map(\.pyRepr).joined(separator: ", ") + "]"
        case .string(let s): return Py.repr(s)
        case .number(let d):
            if d.isNaN { return "nan" }
            if d.isInfinite { return d > 0 ? "inf" : "-inf" }
            if d == d.rounded(), abs(d) < 1e16 { return String(Int64(d)) }
            return String(d)
        case .bool(let b): return b ? "True" : "False"
        case .null: return "None"
        }
    }
}
