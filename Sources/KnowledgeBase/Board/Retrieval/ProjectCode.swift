import Foundation

/// A project's source files as keyword-only retrieval sources: path, then `path:line declaration —
/// doc` lines. No file over 512 KB. Blocking: spawns `git` and reads every file.
public enum ProjectCode {
    static let extensions: [String: CodeSymbols.Language] = [
        "swift": .swift,
        "ts": .javascript, "tsx": .javascript, "js": .javascript, "jsx": .javascript,
        "mjs": .javascript, "cjs": .javascript,
        "py": .python, "go": .go, "rs": .rust,
        "java": .javaKotlin, "kt": .javaKotlin, "kts": .javaKotlin,
        "c": .cFamily, "h": .cFamily, "cc": .cFamily, "cpp": .cFamily, "cxx": .cFamily,
        "hpp": .cFamily, "hh": .cFamily, "m": .cFamily, "mm": .cFamily,
        "rb": .ruby,
        "cs": .pathOnly, "php": .pathOnly, "scala": .pathOnly, "sh": .pathOnly, "lua": .pathOnly, "dart": .pathOnly,
        "ex": .pathOnly, "exs": .pathOnly, "vue": .pathOnly, "svelte": .pathOnly, "sql": .pathOnly,
    ]

    public static func paths(repoPath: String) -> [String] {
        ProjectDocuments.listing(repoPath: repoPath, keep: isCode, untrackedDocs: false).paths
    }

    static func isCode(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last, !name.isEmpty else { return false }
        if components.dropLast().contains(where: { ProjectDocuments.skippedDirectories.contains($0) }) { return false }
        if ProjectDocuments.isNoise(name: name, folders: components.dropLast()) { return false }
        if name.lowercased().hasSuffix(".min.js") { return false }
        return language(of: path) != nil
    }

    public static func hasSourceExtension(_ path: String) -> Bool { language(of: path) != nil }

    public static func language(of path: String) -> CodeSymbols.Language? {
        extensions[(path as NSString).pathExtension.lowercased()]
    }

    public static func sources(boardID: UUID, repoPath: String) -> [BoardRetrievalSource] {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        return paths(repoPath: repoPath).compactMap { path in
            let url = root.appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url) else { return nil }
            let text = String(decoding: data, as: UTF8.self)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            return BoardRetrievalSource(boardID: boardID, sourceID: "code:\(path)", kind: .code,
                                        provenance: url.path, title: path, locator: path,
                                        text: indexText(path: path, text: text), recordedAt: modified)
        }
    }

    public static func indexText(path: String, text: String) -> String {
        let language = Self.language(of: path) ?? CodeSymbols.Language.pathOnly
        let lines = CodeSymbols.extract(text, path: path, language: language).map { symbol in
            var line = "\(path):\(symbol.line) \(symbol.declaration)"
            let words = CodeSymbols.words(symbol.name)
            if words.contains(" ") { line += " (\(words))" }
            if !symbol.doc.isEmpty { line += " — \(symbol.doc)" }
            return line
        }
        return ([path] + lines).joined(separator: "\n")
    }
}

/// Tree-sitter parse where a grammar ships, else (or on failure) a line-based regex finder per language family.
public enum CodeSymbols {
    public enum Language: Sendable {
        case swift, javascript, python, go, rust, javaKotlin, cFamily, ruby
        case pathOnly
    }

    public struct Symbol: Sendable, Equatable {
        /// 1-based.
        public let line: Int
        public let name: String
        /// At most 160 characters.
        public let declaration: String
        /// At most 300 characters; in Python the docstring's first line.
        public let doc: String

        public init(line: Int, name: String, declaration: String, doc: String) {
            self.line = line
            self.name = name
            self.declaration = declaration
            self.doc = doc
        }
    }

    /// Set once at launch; this target stays portable, so it never links the parser itself.
    nonisolated(unsafe) public static var parsedSymbols: (@Sendable (_ path: String, _ text: String) -> [Symbol]?)?

    static func patterns(_ language: Language) -> [NSRegularExpression] {
        let sources: [String]
        switch language {
        case .swift:
            sources = [
                #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|open|package|final|static|class|override|mutating|nonmutating|nonisolated|indirect|convenience|required|dynamic)\s+)*(?:func|struct|enum|protocol|extension|actor|typealias|class)\s+([A-Za-z_][\w.]*)"#,
                #"^\s*(?:(?:public|private|fileprivate|internal|open|package|override|convenience|required|nonisolated)\s+)*(init)\??\s*[(<]"#,
                #"^\s*(?:(?:public|private|fileprivate|internal|open|package|nonisolated)\s+)*static\s+(?:let|var)\s+([A-Za-z_]\w*)"#,
            ]
        case .javascript:
            sources = [
                #"^\s*(?:export\s+)?(?:default\s+)?(?:declare\s+)?(?:abstract\s+)?(?:async\s+)?(?:function\*?|class|interface|type|enum)\s+([A-Za-z_$][\w$]*)"#,
                #"^(?:export\s+)?(?:const|let|var)\s+([A-Za-z_$][\w$]*)"#,
            ]
        case .python:
            sources = [
                #"^\s*(?:async\s+)?(?:def|class)\s+([A-Za-z_]\w*)"#,
                #"^([A-Z][A-Z0-9_]*)\s*(?::[^=]*)?="#,
            ]
        case .go:
            sources = [
                #"^func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)"#,
                #"^type\s+([A-Za-z_]\w*)"#,
                #"^(?:const|var)\s+([A-Za-z_]\w*)"#,
            ]
        case .rust:
            sources = [
                #"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:(?:async|unsafe|const|extern(?:\s+"[^"]*")?)\s+)*(?:fn|struct|enum|trait|type|mod|union)\s+([A-Za-z_]\w*)"#,
                #"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const|static)\s+(?:mut\s+)?([A-Z_][A-Z0-9_]*)"#,
                #"^\s*(?:unsafe\s+)?impl(?:<[^>]*>)?\s+(?:[\w:<>, ]+\s+for\s+)?([A-Za-z_][\w:]*)"#,
                #"^\s*macro_rules!\s*([A-Za-z_]\w*)"#,
            ]
        case .javaKotlin:
            sources = [
                #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|protected|internal|static|final|abstract|open|data|sealed|inner|override|suspend|inline|enum|annotation|value|companion)\s+)*(?:class|interface|object|fun|record|enum)\s+(?:<[^>]*>\s*)?(?:[\w.]+\.)?([A-Za-z_]\w*)"#,
                #"^\s*(?:public|private|protected)\s+(?:(?:static|final|abstract|synchronized|native|default)\s+)*[\w<>\[\],.? ]+\s+([A-Za-z_]\w*)\s*\("#,
            ]
        case .cFamily:
            sources = [
                #"^\s*(?:typedef\s+)?(?:class|struct|enum|union|namespace)\s+(?:class\s+)?([A-Za-z_]\w*)\s*(?:[:{]|$)"#,
                #"^\s*#\s*define\s+([A-Za-z_]\w*)"#,
                #"^(?!\s)(?!(?:if|for|while|switch|return|else|do|case)\b)[A-Za-z_][\w\s\*&:<>,]*?\b([A-Za-z_]\w*(?:::~?\w+)*)\s*\([^;]*$"#,
                #"^\s*[-+]\s*\([^)]*\)\s*([A-Za-z_]\w*)"#,
                #"^@(?:interface|implementation|protocol)\s+([A-Za-z_]\w*)"#,
            ]
        case .ruby:
            sources = [#"^\s*(?:def|class|module)\s+((?:self\.)?[\w:]+[?!=]?)"#]
        case .pathOnly:
            sources = []
        }
        return sources.compactMap { try? NSRegularExpression(pattern: $0) }
    }

    public static func extract(_ text: String, path: String, language: Language? = nil) -> [Symbol] {
        if let parse = parsedSymbols, let parsed = parse(path, text) { return parsed }
        let family = language ?? ProjectCode.language(of: path) ?? .pathOnly
        return extract(text, language: family)
    }

    public static func extract(_ text: String, language: Language) -> [Symbol] {
        let regexes = patterns(language)
        guard !regexes.isEmpty else { return [] }
        let lines = text.components(separatedBy: "\n")
        var symbols: [Symbol] = []
        for (index, raw) in lines.enumerated() {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            guard line.count <= 400, line.contains(where: { $0.isLetter }) else { continue }
            let range = NSRange(line.startIndex..., in: line)
            for regex in regexes {
                guard let match = regex.firstMatch(in: line, range: range), match.numberOfRanges > 1,
                      let nameRange = Range(match.range(at: 1), in: line) else { continue }
                let name = String(line[nameRange])
                symbols.append(Symbol(line: index + 1, name: name,
                                      declaration: String(line.trimmingCharacters(in: .whitespaces).prefix(160)),
                                      doc: doc(lines: lines, at: index, language: language)))
                break
            }
        }
        return symbols
    }

    public static func doc(lines: [String], at index: Int, language: Language) -> String {
        if language == .python, index + 1 < lines.count {
            let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
            for quote in ["\"\"\"", "'''"] where next.hasPrefix(quote) {
                let body = next.dropFirst(3).replacingOccurrences(of: quote, with: "")
                return String(body.trimmingCharacters(in: .whitespaces).prefix(300))
            }
        }
        var collected: [String] = []
        var cursor = index - 1
        while cursor >= 0 {
            let line = lines[cursor].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("@") || line.hasPrefix("#[") { cursor -= 1; continue }
            guard let text = commentText(line, language: language) else { break }
            collected.insert(text, at: 0)
            cursor -= 1
        }
        let joined = collected.filter { !$0.isEmpty }.joined(separator: " ")
        return String(joined.prefix(300))
    }

    static func commentText(_ line: String, language: Language) -> String? {
        let prefixes: [String]
        switch language {
        case .python, .ruby: prefixes = ["#"]
        default: prefixes = ["///", "//!", "//", "/**", "/*", "*/", "*"]
        }
        for prefix in prefixes where line.hasPrefix(prefix) {
            var text = String(line.dropFirst(prefix.count))
            if text.hasSuffix("*/") { text = String(text.dropLast(2)) }
            return text.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    public static func words(_ name: String) -> String {
        var words: [String] = []
        var current = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            if character == "_" || character == "." || character == ":" {
                if !current.isEmpty { words.append(current); current = "" }
                continue
            }
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            let previous = index > 0 ? characters[index - 1] : nil
            if character.isUppercase, !current.isEmpty,
               previous?.isLowercase == true || previous?.isNumber == true
                || (previous?.isUppercase == true && next?.isLowercase == true) {
                words.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.lowercased() }.joined(separator: " ")
    }
}
