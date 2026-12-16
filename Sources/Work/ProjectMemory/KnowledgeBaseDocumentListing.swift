import Foundation

/// Ported from `internal/evals/kb-oneshot/run.py` `document_listing`; keep the two in step.
public enum KnowledgeBaseDocumentListing {
    public static let extensions: Set<String> = ["md", "mdx", "markdown", "rst", "txt", "adoc"]
    static let skippedFolders: Set<String> = ["node_modules", "vendor", "build"]
    static let centralWords = ["readme", "index", "overview", "introduction", "intro", "guide", "architecture",
                               "design", "process", "getting started", "summary", "contents", "spec",
                               "specification", "handbook"]
    static let genericTitles: Set<String> = ["summary", "motivation", "abstract", "basic example", "detailed design",
                                             "background"]
    static let indexStems: Set<String> = ["readme", "index", "summary", "_sidebar", "toc", "contents"]

    /// `nil` paths walks the folder, skipping hidden folders, `node_modules`, `vendor` and `build`.
    public static func make(root: URL, paths: [String]? = nil, limit: Int = 400) -> (text: String, count: Int) {
        let relPaths = (paths ?? walk(root)).filter { extensions.contains(($0 as NSString).pathExtension.lowercased()) }
        var docs: [(rel: String, text: String, size: Int)] = []
        for rel in relPaths {
            let url = root.appendingPathComponent(rel)
            guard let data = try? Data(contentsOf: url) else { continue }
            docs.append((rel, String(decoding: data, as: UTF8.self), data.count))
        }
        let known = Set(docs.map(\.rel))
        var stems: [String: String] = [:]
        for rel in known.sorted() where stems[stem(rel)] == nil { stems[stem(rel)] = rel }

        let linkPattern = try? NSRegularExpression(pattern: #"\]\(([^)\s#]+)(?:#[^)]*)?\)|\[\[([^\]|#]+)"#)
        var inbound: [String: Int] = [:]
        var fromIndex: Set<String> = []
        for doc in docs {
            let isIndex = indexStems.contains(stem(doc.rel))
            var targets: Set<String> = []
            let ns = doc.text as NSString
            for match in linkPattern?.matches(in: doc.text, range: NSRange(location: 0, length: ns.length)) ?? [] {
                if match.range(at: 1).location != NSNotFound {
                    let link = ns.substring(with: match.range(at: 1))
                    guard !link.contains("://"), !link.hasPrefix("mailto:") else { continue }
                    let target = normalize((doc.rel as NSString).deletingLastPathComponent, link)
                    if known.contains(target) { targets.insert(target) }
                } else if match.range(at: 2).location != NSNotFound {
                    let name = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces).lowercased()
                    if let target = stems[name] { targets.insert(target) }
                }
            }
            targets.remove(doc.rel)
            for target in targets {
                inbound[target, default: 0] += 1
                if isIndex { fromIndex.insert(target) }
            }
        }
        let largest = Set(docs.sorted { $0.size > $1.size }.prefix(max(3, docs.count / 8)).map(\.rel))
        let headingPattern = try? NSRegularExpression(pattern: #"^(#{1,2}) +(.+?)\s*$"#, options: [.anchorsMatchLines])

        var rows: [String] = []
        var central: [String] = []
        for doc in docs {
            let ns = doc.text as NSString
            let found = headingPattern?.matches(in: doc.text, range: NSRange(location: 0, length: ns.length)) ?? []
            let heads = found.map { (ns.substring(with: $0.range(at: 1)), ns.substring(with: $0.range(at: 2))) }
            let fileStem = ((doc.rel as NSString).lastPathComponent as NSString).deletingPathExtension
            var title = heads.first?.1 ?? fileStem
            var shown = heads.prefix(12).map { ($0.0 == "##" ? "  " : "") + $0.1 }
            let size = max(1, Int((Double(doc.size) / 1024).rounded()))
            let spacedStem = fileStem.lowercased().replacingOccurrences(of: #"[-_.]+"#, with: " ",
                                                                        options: .regularExpression)
            let generic = genericTitles.contains(title.lowercased())
            if generic {
                // RFCs open with "# Summary"; the file name carries the subject.
                title = "\(spacedStem.trimmingCharacters(in: .whitespaces)) (from the file name)"
                shown.insert("", at: 0)
            }
            var signs: [String] = []
            if fromIndex.contains(doc.rel) { signs.append("linked from README/index") }
            if let count = inbound[doc.rel], count >= 2 { signs.append("linked from \(count) documents") }
            if largest.contains(doc.rel) { signs.append("among the largest") }
            let words = " " + spacedStem + " " + (generic ? "" : title.lowercased()) + " "
            if centralWords.contains(where: { words.range(of: #"\b"# + $0 + #"\b"#, options: .regularExpression) != nil }) {
                signs.append("title word")
            }
            if !signs.isEmpty { central.append("- \(doc.rel) (\(size) KB): \(signs.joined(separator: ", "))") }
            let mark = signs.isEmpty ? "" : " [central: \(signs.joined(separator: ", "))]"
            rows.append("- \(doc.rel) (\(size) KB)\(mark): \(title)"
                        + shown.dropFirst().map { "\n    \($0)" }.joined())
        }
        let more = rows.count - limit
        let head = "Documents that look central (linked from a README or index, linked from several documents, among "
            + "the largest, or a title word such as overview, guide or process):\n"
            + (central.isEmpty ? "- none stand out" : central.prefix(40).joined(separator: "\n"))
            + "\n\nAll documents:\n"
        return (head + rows.prefix(limit).joined(separator: "\n") + (more > 0 ? "\n… \(more) more" : ""), rows.count)
    }

    static func stem(_ rel: String) -> String {
        ((rel as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
    }

    /// `os.path.normpath(join(folder, link)).lstrip("./")`.
    static func normalize(_ folder: String, _ link: String) -> String {
        let joined = link.hasPrefix("/") ? link : (folder.isEmpty ? link : folder + "/" + link)
        var parts: [String] = []
        for part in joined.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if part == "." { continue }
            if part == "..", let last = parts.last, last != ".." { parts.removeLast(); continue }
            parts.append(part)
        }
        var path = parts.joined(separator: "/")
        while let first = path.first, first == "." || first == "/" { path.removeFirst() }
        return path
    }

    /// `os.walk` order: a folder's files (sorted), then its sub-folders (sorted), depth first.
    static func walk(_ root: URL) -> [String] {
        var out: [String] = []
        func visit(_ rel: String) {
            let url = rel.isEmpty ? root : root.appendingPathComponent(rel)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return }
            var files: [String] = []
            var folders: [String] = []
            for name in names.sorted() {
                var isDirectory: ObjCBool = false
                let path = url.appendingPathComponent(name).path
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if !name.hasPrefix("."), !skippedFolders.contains(name) { folders.append(name) }
                } else {
                    files.append(name)
                }
            }
            for name in files { out.append(rel.isEmpty ? name : rel + "/" + name) }
            for name in folders { visit(rel.isEmpty ? name : rel + "/" + name) }
        }
        visit("")
        return out
    }
}
