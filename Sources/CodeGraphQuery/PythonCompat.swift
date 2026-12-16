import Foundation

/// Ports of Python behaviour the reference tool relies on, so output matches byte for byte.
enum Py {
    // MARK: posixpath

    static func normpath(_ path: String) -> String {
        if path.isEmpty { return "." }
        var initial = path.hasPrefix("/") ? 1 : 0
        if path.hasPrefix("//") && !path.hasPrefix("///") { initial = 2 }
        var comps: [Substring] = []
        for comp in path.split(separator: "/", omittingEmptySubsequences: false) {
            if comp.isEmpty || comp == "." { continue }
            if comp != ".." || (initial == 0 && comps.isEmpty) || (comps.last == "..") {
                comps.append(comp)
            } else if !comps.isEmpty {
                comps.removeLast()
            }
        }
        let joined = comps.joined(separator: "/")
        let result = String(repeating: "/", count: initial) + joined
        return result.isEmpty ? "." : result
    }

    static func join(_ a: String, _ rest: String...) -> String {
        var path = a
        for b in rest {
            if b.hasPrefix("/") { path = b }
            else if path.isEmpty || path.hasSuffix("/") { path += b }
            else { path += "/" + b }
        }
        return path
    }

    static func split(_ path: String) -> (String, String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        var head = String(path[...slash])
        let tail = String(path[path.index(after: slash)...])
        if !head.allSatisfy({ $0 == "/" }) {
            while head.hasSuffix("/") { head.removeLast() }
        }
        return (head, tail)
    }

    static func abspath(_ path: String) -> String {
        if path.hasPrefix("/") { return normpath(path) }
        return normpath(join(FileManager.default.currentDirectoryPath, path))
    }

    /// strict=False: missing components are kept as written.
    static func realpath(_ path: String) -> String {
        var seen: [String: String?] = [:]
        return abspath(joinRealpath("", path, &seen).0)
    }

    private static func joinRealpath(_ start: String, _ restIn: String, _ seen: inout [String: String?]) -> (String, Bool) {
        var path = start
        var rest = Substring(restIn)
        if rest.hasPrefix("/") {
            rest = rest.dropFirst()
            path = "/"
        }
        while !rest.isEmpty {
            let name: String
            if let slash = rest.firstIndex(of: "/") {
                name = String(rest[..<slash])
                rest = rest[rest.index(after: slash)...]
            } else {
                name = String(rest)
                rest = ""
            }
            if name.isEmpty || name == "." { continue }
            if name == ".." {
                if !path.isEmpty {
                    let (head, tail) = split(path)
                    path = head
                    if tail == ".." { path = join(path, "..", "..") }
                } else {
                    path = ".."
                }
                continue
            }
            let newpath = join(path, name)
            var st = stat()
            guard lstat(newpath, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK else {
                path = newpath
                continue
            }
            if let known = seen[newpath] {
                if let resolved = known { path = resolved; continue }
                return (join(newpath, String(rest)), false)
            }
            seen[newpath] = .some(nil)
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: newpath) else {
                path = newpath
                continue
            }
            let (resolved, ok) = joinRealpath(path, target, &seen)
            path = resolved
            if !ok { return (join(path, String(rest)), false) }
            seen[newpath] = .some(path)
        }
        return (path, true)
    }

    static func relpath(_ path: String, _ start: String) -> String {
        let a = abspath(start).split(separator: "/").map(String.init)
        let b = abspath(path).split(separator: "/").map(String.init)
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        let parts = Array(repeating: "..", count: a.count - i) + b[i...]
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    static func isdir(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func isfile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func listdir(_ path: String) throws -> [String] {
        guard let dir = opendir(path) else {
            let code = errno
            throw GraphError(description: "[Errno \(code)] \(String(cString: strerror(code))): \(repr(path))")
        }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    // MARK: strings

    /// Its safe set is ASCII only.
    static func quote(_ s: String) -> String {
        if s.isEmpty { return "''" }
        let safe = s.unicodeScalars.allSatisfy { c in
            c.isASCII && (CharacterSet.alphanumerics.contains(c) || "_@%+=:,./-".unicodeScalars.contains(c))
        }
        if safe { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    static func isWord(_ c: Unicode.Scalar) -> Bool {
        c == "_" || c.properties.isAlphabetic || c.properties.numericType != nil
    }

    static func repr(_ s: String) -> String {
        let quote: Character = (s.contains("'") && !s.contains("\"")) ? "\"" : "'"
        var out = String(quote)
        for c in s.unicodeScalars {
            switch c {
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if Character(c) == quote { out += "\\" + String(quote) }
                else if c.value < 0x20 || c.value == 0x7f { out += String(format: "\\x%02x", c.value) }
                else { out.unicodeScalars.append(c) }
            }
        }
        out.append(quote)
        return out
    }

    /// Code point order.
    static func less(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
    }

    static func isSpace(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x09...0x0D, 0x1C...0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    static func strip(_ s: String) -> String {
        let view = s.unicodeScalars
        var lo = view.startIndex, hi = view.endIndex
        while lo < hi, isSpace(view[lo]) { lo = view.index(after: lo) }
        while hi > lo, isSpace(view[view.index(before: hi)]) { hi = view.index(before: hi) }
        if lo == view.startIndex && hi == view.endIndex { return s }
        return String(view[lo..<hi])
    }

    static func rstripSpace(_ s: String) -> String {
        var view = s.unicodeScalars
        while let last = view.last, isSpace(last) { view.removeLast() }
        return String(view)
    }

    /// `s[:n]` in code points.
    static func head(_ s: String, _ n: Int) -> String {
        let view = s.unicodeScalars
        if view.count <= n { return s }
        return String(String.UnicodeScalarView(view.prefix(max(0, n))))
    }

    /// `s[n:]` in code points.
    static func dropHead(_ s: String, _ n: Int) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.dropFirst(max(0, n))))
    }

    static func len(_ s: String) -> Int { s.unicodeScalars.count }

    static func splitlines(_ s: String) -> [String] {
        let text = SourceText(bytes: Array(s.utf8))
        return (0..<text.count).map { text[$0] }
    }

    /// Universal newlines; nil when the file cannot be read.
    static func readText(_ path: String) -> String? {
        guard !isdir(path), let data = FileManager.default.contents(atPath: path) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard data.contains(0x0D) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func isUpper(_ s: String) -> Bool {
        var cased = false
        for c in s.unicodeScalars {
            if c.properties.isLowercase || c.properties.generalCategory == .titlecaseLetter { return false }
            if c.properties.isUppercase { cased = true }
        }
        return cased
    }

    static func rstrip(_ s: String, _ chars: Character) -> String {
        var s = s
        while s.last == chars { s.removeLast() }
        return s
    }

    // MARK: sequences

    static func sorted<T, K: Comparable>(_ items: [T], by key: (T) -> K) -> [T] {
        let keys: [K] = items.map(key)
        let order: [Int] = Array(items.indices).sorted { (a: Int, b: Int) -> Bool in
            if keys[a] < keys[b] { return true }
            if keys[b] < keys[a] { return false }
            return a < b
        }
        return order.map { items[$0] }
    }

    /// Python's negative-index semantics.
    static func prefix<T>(_ items: [T], _ n: Int) -> ArraySlice<T> {
        let end = n >= 0 ? min(n, items.count) : max(0, items.count + n)
        return items[..<end]
    }
}

struct OrderedCounter<Key: Hashable> {
    private(set) var keys: [Key] = []
    private var counts: [Key: Int] = [:]

    subscript(_ key: Key) -> Int { counts[key] ?? 0 }

    mutating func add(_ key: Key, _ n: Int = 1) {
        if counts[key] == nil { keys.append(key) }
        counts[key, default: 0] += n
    }

    var items: [(Key, Int)] { keys.map { ($0, counts[$0]!) } }
    var isEmpty: Bool { keys.isEmpty }

    /// Ties in insertion order.
    func mostCommon(_ n: Int? = nil) -> [(Key, Int)] {
        let ordered = Py.sorted(items) { -$0.1 }
        return n.map { Array(ordered.prefix(max(0, $0))) } ?? ordered
    }
}
