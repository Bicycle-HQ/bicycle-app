import Base
import Runtime
import KnowledgeBase
import Foundation

/// Replaces one key's line in a hand-edited `.env` and leaves every other byte as it was.
/// `DotEnv.parse` round-trips lose comments, `export` and order, so this edits text lines.
public enum CredentialWriter {

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case emptyKey
        case malformedKey(String)
        case emptyValue(String)
        /// A newline would write a second declaration into the file.
        case valueContainsNewline(String)

        public var description: String {
            switch self {
            case .emptyKey:
                return "A credential needs a name."
            case let .malformedKey(key):
                return "\"\(key)\" is not a usable environment variable name."
            case let .emptyValue(key):
                return "\(key) was given no value. Leaving it out says the same thing more clearly."
            case let .valueContainsNewline(key):
                return "The value for \(key) spans more than one line, which a .env file cannot hold."
            }
        }
    }

    /// Never logs, echoes or throws `value`: this holds a live credential as a plain String.
    public static func upsert(key: String, value: String, into fileURL: URL) throws {
        guard !key.isEmpty else { throw Failure.emptyKey }
        guard key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), !key.first!.isNumber else {
            throw Failure.malformedKey(key)
        }

        // Pastes carry a trailing newline; interior newlines are refused below.
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.emptyValue(key) }
        guard !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw Failure.valueContainsNewline(key)
        }

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let updated = replacing(key: key, with: trimmed, in: existing)

        try writeAtomically(Data(updated.utf8), to: fileURL)
    }

    private static func replacing(key: String, with value: String, in source: String) -> String {
        var lines = source.components(separatedBy: "\n")
        var replaced = false

        for (offset, line) in lines.enumerated() where declares(key, in: line) {
            let prefix = line.trimmingCharacters(in: .whitespaces).hasPrefix("export ") ? "export " : ""
            lines[offset] = "\(prefix)\(key)=\(value)"
            replaced = true
            break
        }

        if !replaced {
            // Keeps the file newline-terminated whether or not it ended in one.
            if lines.last?.isEmpty == true {
                lines[lines.count - 1] = "\(key)=\(value)"
            } else {
                lines.append("\(key)=\(value)")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    /// Same reading as `DotEnv.parse`, so the two agree on which line is in force.
    private static func declares(_ key: String, in line: String) -> Bool {
        var text = line.trimmingCharacters(in: .whitespaces)
        // A commented-out declaration is not a value.
        guard !text.isEmpty, !text.hasPrefix("#") else { return false }
        if text.hasPrefix("export ") { text = String(text.dropFirst("export ".count)) }
        guard let separator = text.firstIndex(of: "=") else { return false }
        return text[text.startIndex..<separator].trimmingCharacters(in: .whitespaces) == key
    }

    /// Mode is set on the temp file before the rename, so the credential is never world-readable.
    private static func writeAtomically(_ data: Data, to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString)")

        guard FileManager.default.createFile(
            atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        do {
            // `replaceItemAt` keeps the original file's mode, so 0600 is re-asserted.
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
