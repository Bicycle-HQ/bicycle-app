import CodeParse
import Foundation
import GRDB

/// Calls resolve same file, then a unique match in the module or its imports, then repo-wide (not JS/TS).
/// Several candidates at the first step that has any are ambiguous; overloads in one file resolve to the first.
enum CodeGraphResolver {
    /// For Swift the package target folder, else the file's folder.
    static func module(of path: String, grammar: CodeGrammar) -> String {
        let components = path.split(separator: "/").map(String.init)
        if grammar == .swift {
            for root in ["Sources", "Tests", "Plugins"] {
                if let index = components.firstIndex(of: root), index + 1 < components.count - 1 {
                    return components[...(index + 1)].joined(separator: "/")
                }
            }
        }
        return components.dropLast().joined(separator: "/")
    }

    struct File {
        let id: Int64
        let path: String
        let stem: String
        let family: String
        let grammar: CodeGrammar?
        let module: String
    }

    struct Symbol {
        let id: Int64
        let fileID: Int64
        let kind: String
        let line: Int
        let container: String?
    }

    static let typeKinds: Set<String> = ["class", "interface", "type"]
    static let valueKinds: Set<String> = ["constant", "property"]
    /// A call by one of these names resolves only within its own file.
    static let libraryNames: Set<String> = [
        "map", "filter", "reduce", "forEach", "flatMap", "compactMap", "sorted", "sort", "joined", "join",
        "append", "contains", "includes", "first", "last", "min", "max", "split", "push", "pop", "shift",
        "keys", "values", "items", "get", "set", "has", "slice", "indexOf", "insert", "remove", "removeAll",
        "prefix", "suffix", "dropFirst", "dropLast", "enumerated", "reversed", "count", "format", "then",
        "catch", "finally", "trim", "replace", "replacing", "lowercased", "uppercased", "lower", "upper",
        "strip", "startswith", "endswith", "hasPrefix", "hasSuffix", "toString", "description",
        "extend", "update", "copy", "len", "print", "range", "isEmpty", "union", "intersection", "subtracting",
        "encode", "decode", "hash", "close", "send", "write", "read", "next",
    ]
    static let sourceExtensions = ["", ".swift", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py", ".go", ".rs",
                                   ".java", ".kt", ".rb", ".h", ".hpp", ".c", ".cc", ".cpp"]

    static func resolve(_ queue: DatabaseQueue) throws {
        let (files, symbols): ([Int64: File], [String: [Symbol]]) = try queue.read { db in
            var files: [Int64: File] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, path, language, module FROM files") {
                let path: String = row["path"]
                let grammar = CodeGrammar(rawValue: row["language"])
                let stem = (path as NSString).deletingPathExtension
                files[row["id"]] = File(id: row["id"], path: path, stem: stem, family: grammar?.family ?? "",
                                        grammar: grammar, module: row["module"])
            }
            var symbols: [String: [Symbol]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT id, file_id, name, kind, line, container FROM symbols WHERE kind NOT IN ('extension', 'impl')
                """) {
                symbols[row["name"], default: []].append(Symbol(id: row["id"], fileID: row["file_id"],
                                                                kind: row["kind"], line: row["line"],
                                                                container: row["container"]))
            }
            return (files, symbols)
        }
        let index = PathIndex(files: files.values)

        // Imports first: they set each file's scope.
        struct Pending { let id: Int64; let fileID: Int64; let name: String; let kind: String; var sourceContainer: String? = nil; var qualifier: String? = nil }
        let dirtyImports: [Pending] = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, file_id, name, kind FROM refs WHERE dirty = 1 AND kind = 'import'")
                .map { Pending(id: $0["id"], fileID: $0["file_id"], name: $0["name"], kind: $0["kind"]) }
        }
        if !dirtyImports.isEmpty {
            var rescoped: Set<Int64> = []
            try queue.write { db in
                let previous = try db.makeStatement(sql: "SELECT target_file_id, target_module FROM refs WHERE id = ?")
                let update = try db.makeStatement(sql: """
                    UPDATE refs SET target_file_id = ?, target_module = ?, status = ?, dirty = 0 WHERE id = ?
                    """)
                for reference in dirtyImports {
                    guard let file = files[reference.fileID] else { continue }
                    let target = index.resolveImport(reference.name, from: file)
                    let before = try Row.fetchOne(previous, arguments: [reference.id])
                    let beforeFile: Int64? = before?["target_file_id"]
                    let beforeModule: String? = before?["target_module"]
                    if beforeFile != target.file || beforeModule != target.module { rescoped.insert(reference.fileID) }
                    let status = target.file != nil || target.module != nil ? 1 : 3
                    try update.execute(arguments: [target.file, target.module, status, reference.id])
                }
                for fileID in rescoped {
                    try db.execute(sql: "UPDATE refs SET dirty = 1 WHERE file_id = ? AND kind != 'import'",
                                   arguments: [fileID])
                }
            }
        }

        let scopes: [Int64: (files: Set<Int64>, modules: Set<String>)] = try queue.read { db in
            var out: [Int64: (Set<Int64>, Set<String>)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT file_id, target_file_id, target_module FROM refs WHERE kind = 'import' AND status = 1
                """) {
                let fileID: Int64 = row["file_id"]
                var scope = out[fileID] ?? ([], [])
                if let target: Int64 = row["target_file_id"] { scope.0.insert(target) }
                if let module: String = row["target_module"] { scope.1.insert(module) }
                out[fileID] = scope
            }
            return out.mapValues { (files: $0.0, modules: $0.1) }
        }

        // In batches so memory stays flat.
        while true {
            let batch: [Pending] = try queue.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT r.id, r.file_id, r.name, r.kind, r.qualifier, s.container, s.kind AS source_kind, s.name AS source_name
                    FROM refs r LEFT JOIN symbols s ON s.id = r.source_id
                    WHERE r.dirty = 1 AND r.kind != 'import' LIMIT 20000
                    """).map { row in
                    let sourceKind: String? = row["source_kind"]
                    let container: String? = sourceKind.map { typeKinds.contains($0) || $0 == "extension" || $0 == "impl" } == true
                        ? row["source_name"] : row["container"]
                    return Pending(id: row["id"], fileID: row["file_id"], name: row["name"], kind: row["kind"],
                                   sourceContainer: container, qualifier: row["qualifier"])
                }
            }
            if batch.isEmpty { break }
            try queue.write { db in
                let update = try db.makeStatement(sql: "UPDATE refs SET target_id = ?, status = ?, dirty = 0 WHERE id = ?")
                for reference in batch {
                    guard let file = files[reference.fileID] else {
                        try update.execute(arguments: [nil as Int64?, 3, reference.id])
                        continue
                    }
                    var candidates = (symbols[reference.name] ?? []).filter { files[$0.fileID]?.family == file.family }
                    if reference.kind == "inherit" { candidates = candidates.filter { typeKinds.contains($0.kind) } }
                    // A member call such as `.frame(…)` must not land on a constant.
                    if reference.kind == "call" { candidates = candidates.filter { !valueKinds.contains($0.kind) } }
                    var container = reference.sourceContainer
                    // `data.append(…)` on a variable is the library's, even when the file defines its own `append`.
                    if libraryNames.contains(reference.name), let qualifier = reference.qualifier,
                       !["self", "this", "Self", "cls"].contains(qualifier), qualifier.first?.isUppercase != true {
                        candidates = []
                    }
                    if let qualifier = reference.qualifier, ["self", "this", "Self", "cls"].contains(qualifier) {
                        let own = candidates.filter { $0.container == container }
                        if !own.isEmpty { candidates = own }
                    } else if let qualifier = reference.qualifier, qualifier.first?.isUppercase == true {
                        candidates = candidates.filter { $0.container == qualifier }
                        container = qualifier
                    } else if reference.qualifier == nil, reference.kind == "call" {
                        // A bare name does not reach another type's members (`Task { … }` is not `Work.Task`).
                        candidates = candidates.filter { $0.container == nil || $0.container == container }
                    }
                    let scope = scopes[file.id]
                    let (target, status) = pick(candidates, name: reference.name, container: container, file: file, files: files, scope: scope)
                    try update.execute(arguments: [target, status, reference.id])
                }
            }
        }
    }

    static func pick(_ candidates: [Symbol], name: String, container: String?, file: File, files: [Int64: File],
                     scope: (files: Set<Int64>, modules: Set<String>)?) -> (Int64?, Int) {
        guard !candidates.isEmpty else { return (nil, 3) }
        func oneFile(_ list: [Symbol]) -> Int64? {
            guard let first = list.min(by: { $0.line < $1.line }) else { return nil }
            return list.allSatisfy { $0.fileID == first.fileID } ? first.id : nil
        }
        let local = candidates.filter { $0.fileID == file.id }
        if !local.isEmpty {
            let sameType = local.filter { $0.container == container }
            if !sameType.isEmpty, let first = sameType.min(by: { $0.line < $1.line }) { return (first.id, 1) }
            let containers = Set(local.map(\.container))
            if containers.count == 1, let first = local.min(by: { $0.line < $1.line }) { return (first.id, 1) }
            return (nil, 2)
        }
        if libraryNames.contains(name) { return (nil, 3) }
        let inScope = candidates.filter { candidate in
            guard let other = files[candidate.fileID] else { return false }
            return other.module == file.module || scope?.files.contains(other.id) == true
                || scope?.modules.contains(other.module) == true
        }
        if !inScope.isEmpty { return oneFile(inScope).map { ($0, 1) } ?? (nil, 2) }
        // JS reaches another file only through an import; a same-named function elsewhere is not the one called.
        if file.family == "js" { return (nil, 3) }
        // Swift sees only its own target and the targets it imports.
        var visible = candidates
        if file.grammar == .swift {
            visible = candidates.filter { candidate in
                guard let other = files[candidate.fileID] else { return false }
                return other.grammar != .swift || !PathIndex.isSwiftTarget(other.module)
            }
            if visible.isEmpty { return (nil, 3) }
        }
        return oneFile(visible).map { ($0, 1) } ?? (nil, 2)
    }

    struct PathIndex {
        var byPath: [String: Int64] = [:]
        var byStem: [String: Int64] = [:]
        var byLast: [String: [(id: Int64, path: String, stem: String)]] = [:]
        var modules: [String: String] = [:]
        var modulesByLast: [String: [String]] = [:]

        init(files: Dictionary<Int64, File>.Values) {
            var folders: Set<String> = []
            for file in files {
                byPath[file.path] = file.id
                if byStem[file.stem] == nil { byStem[file.stem] = file.id }
                let last = (file.path as NSString).lastPathComponent
                byLast[last, default: []].append((file.id, file.path, file.stem))
                let lastStem = (last as NSString).deletingPathExtension
                if lastStem != last { byLast[lastStem, default: []].append((file.id, file.path, file.stem)) }
                var folder = (file.path as NSString).deletingLastPathComponent
                while !folder.isEmpty, folders.insert(folder).inserted {
                    folder = (folder as NSString).deletingLastPathComponent
                }
                folders.insert(file.module)
            }
            for folder in folders where !folder.isEmpty {
                modules[folder] = folder
                modulesByLast[(folder as NSString).lastPathComponent, default: []].append(folder)
            }
        }

        /// Tried relative to the file, then as a repository path, then as a suffix.
        func resolveImport(_ name: String, from file: File) -> (file: Int64?, module: String?) {
            let directory = (file.path as NSString).deletingLastPathComponent
            var forms: [(path: String, relative: Bool)] = []
            switch file.grammar {
            case .python?:
                if name.hasPrefix(".") {
                    let dots = name.prefix { $0 == "." }.count
                    var base = directory
                    for _ in 1..<max(1, dots) { base = (base as NSString).deletingLastPathComponent }
                    let rest = name.dropFirst(dots).replacingOccurrences(of: ".", with: "/")
                    forms.append((rest.isEmpty ? base : join(base, rest), true))
                } else {
                    forms.append((name.replacingOccurrences(of: ".", with: "/"), false))
                }
            case .java?, .kotlin?:
                let path = name.replacingOccurrences(of: ".", with: "/")
                forms.append((path, false))
                forms.append(((path as NSString).deletingLastPathComponent, false))
            case .rust?:
                var parts = name.components(separatedBy: "::").filter { !$0.isEmpty }
                var base = ""
                if parts.first == "crate" { parts.removeFirst() }
                else if parts.first == "self" { parts.removeFirst(); base = directory }
                else if parts.first == "super" {
                    base = (directory as NSString).deletingLastPathComponent
                    while parts.first == "super" { parts.removeFirst() }
                }
                while !parts.isEmpty {
                    let path = parts.joined(separator: "/")
                    forms.append((base.isEmpty ? path : join(base, path), !base.isEmpty))
                    parts.removeLast()
                }
            case .go?:
                var parts = name.components(separatedBy: "/")
                while !parts.isEmpty {
                    forms.append((parts.joined(separator: "/"), false))
                    parts.removeFirst()
                }
            case .swift?:
                forms.append((name, false))
            default:
                if name.hasPrefix("./") || name.hasPrefix("../") {
                    forms.append((join(directory, name), true))
                } else {
                    var path = name
                    for alias in ["@/", "~/", "src/"] where path.hasPrefix(alias) {
                        path = String(path.dropFirst(alias.count))
                        break
                    }
                    if file.grammar == .c || file.grammar == .cpp { forms.append((join(directory, path), true)) }
                    if file.family == "js", !name.hasPrefix("@/"), !name.hasPrefix("~/"), !name.hasPrefix("src/") {
                        break
                    }
                    forms.append((path, false))
                }
            }
            for form in forms {
                let path = normalize(form.path)
                guard !path.isEmpty else { continue }
                if let id = byPath[path] { return (id, nil) }
                for ext in sourceExtensions.dropFirst() {
                    if let id = byPath[path + ext] { return (id, nil) }
                }
                for index in ["/index", "/__init__", "/mod"] {
                    for ext in sourceExtensions.dropFirst() {
                        if let id = byPath[path + index + ext] { return (id, modules[path]) }
                    }
                }
                if let module = modules[path], file.grammar != .swift || Self.isSwiftTarget(module) {
                    return (nil, module)
                }
                if form.relative { continue }
                let last = (path as NSString).lastPathComponent
                let fileMatches = (byLast[last] ?? []).filter {
                    $0.path == path || $0.path.hasSuffix("/" + path) || $0.stem.hasSuffix("/" + path) || $0.stem == path
                }
                if fileMatches.count == 1 { return (fileMatches[0].id, nil) }
                let moduleMatches = (modulesByLast[last] ?? []).filter {
                    ($0 == path || $0.hasSuffix("/" + path)) && (file.grammar != .swift || Self.isSwiftTarget($0))
                }
                if moduleMatches.count == 1 { return (nil, moduleMatches[0]) }
            }
            return (nil, nil)
        }

        static func isSwiftTarget(_ module: String) -> Bool {
            let parent = ((module as NSString).deletingLastPathComponent as NSString).lastPathComponent
            return parent == "Sources" || parent == "Tests" || parent == "Plugins"
        }

        func join(_ base: String, _ path: String) -> String {
            base.isEmpty ? path : base + "/" + path
        }

        func normalize(_ path: String) -> String {
            var out: [Substring] = []
            for part in path.split(separator: "/") {
                if part == "." { continue }
                if part == ".." { if !out.isEmpty { out.removeLast() }; continue }
                out.append(part)
            }
            return out.joined(separator: "/")
        }
    }
}
