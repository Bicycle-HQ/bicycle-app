import Foundation

/// No interpolation, multi-line values or layering: each is a way to misread a credential.
public enum DotEnv {

    public static func parse(at url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8)
        else { return [:] }

        var out: [String: String] = [:]
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst("export ".count)) }

            // First `=` only: tokens and base64 values contain more of them.
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<separator].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }

            let rawValue = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            out[key] = unquoted(rawValue)
        }
        return out
    }

    private static func unquoted(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        let first = value.first, last = value.last
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}
