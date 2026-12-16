import Foundation

/// `.canvasignore`: `.gitignore` syntax and scoping. For non-git folders and when the git call
/// fails.
struct CanvasIgnore {
    static let fileName = ".canvasignore"

    struct Rule {
        let negated: Bool
        let directoryOnly: Bool
        /// Matched against the whole path relative to the file's folder; otherwise the last component only.
        let anchored: Bool
        let regex: NSRegularExpression

        func matches(_ relativePath: String, isDirectory: Bool) -> Bool {
            if directoryOnly && !isDirectory { return false }
            let subject = anchored ? relativePath : String(relativePath.split(separator: "/").last ?? "")
            let range = NSRange(subject.startIndex..., in: subject)
            return regex.firstMatch(in: subject, options: [], range: range) != nil
        }
    }

    struct File {
        let folder: String
        let rules: [Rule]
    }

    /// Deepest file first.
    let files: [File]

    var patternCount: Int { files.reduce(0) { $0 + $1.rules.count } }
    var isEmpty: Bool { files.allSatisfy { $0.rules.isEmpty } }

    static func load(root: URL, paths: [String]) -> CanvasIgnore {
        var folders: Set<String> = [""]
        for path in paths {
            var components = path.split(separator: "/").dropLast()
            while !components.isEmpty {
                folders.insert(components.joined(separator: "/"))
                components = components.dropLast()
            }
        }
        var files: [File] = []
        for folder in folders {
            let url = folder.isEmpty ? root.appendingPathComponent(fileName)
                : root.appendingPathComponent(folder).appendingPathComponent(fileName)
            guard let data = try? Data(contentsOf: url) else { continue }
            let rules = parse(String(decoding: data, as: UTF8.self))
            if !rules.isEmpty { files.append(File(folder: folder, rules: rules)) }
        }
        files.sort { depth($0.folder) > depth($1.folder) }
        return CanvasIgnore(files: files)
    }

    private static func depth(_ folder: String) -> Int {
        folder.isEmpty ? 0 : folder.split(separator: "/").count
    }

    func isIgnored(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return false }
        for end in 1..<components.count {
            let folder = components[..<end].joined(separator: "/")
            if decision(for: folder, isDirectory: true) == true { return true }
        }
        return decision(for: path, isDirectory: false) ?? false
    }

    private func decision(for path: String, isDirectory: Bool) -> Bool? {
        for file in files {
            let relative: String
            if file.folder.isEmpty {
                relative = path
            } else if path.hasPrefix(file.folder + "/") {
                relative = String(path.dropFirst(file.folder.count + 1))
            } else {
                continue
            }
            for rule in file.rules.reversed() where rule.matches(relative, isDirectory: isDirectory) {
                return !rule.negated
            }
        }
        return nil
    }

    // MARK: - Parsing

    static func parse(_ text: String) -> [Rule] {
        text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
            .compactMap { rule(String($0)) }
    }

    static func rule(_ line: String) -> Rule? {
        var line = line
        if line.hasSuffix("\r") { line.removeLast() }
        // Trailing spaces are dropped unless escaped with a backslash.
        while line.hasSuffix(" ") && !line.hasSuffix("\\ ") { line.removeLast() }
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        var negated = false
        if line.hasPrefix("!") {
            negated = true
            line.removeFirst()
        }
        var directoryOnly = false
        while line.hasSuffix("/") {
            directoryOnly = true
            line.removeLast()
        }
        let anchored = line.contains("/")
        while line.hasPrefix("/") { line.removeFirst() }
        guard !line.isEmpty,
              let regex = try? NSRegularExpression(pattern: "^" + regexBody(line) + "$") else { return nil }
        return Rule(negated: negated, directoryOnly: directoryOnly, anchored: anchored, regex: regex)
    }

    /// `*` and `?` stop at `/`; `**/` is any folders, a trailing `/**` everything inside; `\x` is a literal.
    static func regexBody(_ pattern: String) -> String {
        let chars = Array(pattern)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "*":
                var run = 0
                while i + run < chars.count && chars[i + run] == "*" { run += 1 }
                let atStart = i == 0 || chars[i - 1] == "/"
                let next = i + run
                if run >= 2 && atStart && next == chars.count {
                    out += ".*"
                    i = next
                } else if run >= 2 && atStart && chars[next] == "/" {
                    out += "(?:.*/)?"
                    i = next + 1
                } else {
                    out += "[^/]*"
                    i = next
                }
            case "?":
                out += "[^/]"
                i += 1
            case "\\":
                if i + 1 < chars.count {
                    out += NSRegularExpression.escapedPattern(for: String(chars[i + 1]))
                    i += 2
                } else {
                    i += 1
                }
            case "[":
                if let (cls, end) = characterClass(chars, from: i) {
                    out += cls
                    i = end
                } else {
                    out += "\\["
                    i += 1
                }
            default:
                out += NSRegularExpression.escapedPattern(for: String(c))
                i += 1
            }
        }
        return out
    }

    private static func characterClass(_ chars: [Character], from start: Int) -> (String, Int)? {
        var i = start + 1
        var negated = false
        if i < chars.count && (chars[i] == "!" || chars[i] == "^") {
            negated = true
            i += 1
        }
        var body = ""
        var first = true
        while i < chars.count {
            let c = chars[i]
            if c == "]" && !first {
                let cls = negated ? "[^/" + body + "]" : "[" + body + "]"
                return (cls, i + 1)
            }
            if c == "\\" && i + 1 < chars.count {
                let escaped = chars[i + 1]
                body += (escaped.isLetter || escaped.isNumber ? "" : "\\") + String(escaped)
                i += 2
            } else {
                if c == "[" || c == "]" || c == "\\" || c == "^" || c == "&" { body += "\\" }
                body += String(c)
                i += 1
            }
            first = false
        }
        return nil
    }
}
