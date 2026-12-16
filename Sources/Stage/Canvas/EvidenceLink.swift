import Foundation
import Base

// Turns an Evidence click's model-written path into a file, a web URL or a refusal. Anything
// resolving outside the board's `cwd` (via `..` or a symlink) is refused.
public enum EvidenceLink {

    public static let actionType = "open_evidence"

    public enum Resolution: Equatable, Sendable {
        /// Absolute and symlink-resolved, inside the board's cwd.
        case open(path: String)
        case web(URL)
        case refused(given: String, reason: String)
    }

    /// `nil` for any other action.
    public static func resolve(action: IslandAction, cwd: String?) -> Resolution? {
        guard action.actionType == actionType else { return nil }

        let given = path(in: action.paramsJSON)
        let trimmed = given.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .refused(given: given, reason: "no path") }

        // Only https is a web source; `http://` falls through to the file rules.
        if let url = try? PreviewTrust.web.validatedURL(trimmed) { return .web(url) }

        guard let cwd, !cwd.isEmpty else { return .refused(given: given, reason: "the board has no directory") }

        let bare = stripLineSuffix(trimmed)
        let root = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath()
        let candidate = bare.hasPrefix("/")
            ? URL(fileURLWithPath: bare)
            : root.appendingPathComponent(bare)
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()

        let rootComponents = root.pathComponents
        let components = resolved.pathComponents
        let inside = components.count > rootComponents.count
            && Array(components.prefix(rootComponents.count)) == rootComponents
        guard inside else { return .refused(given: given, reason: "outside the board's directory") }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return .refused(given: given, reason: "no such file")
        }
        return .open(path: resolved.path)
    }

    /// Only a trailing run of digits is a line suffix; `notes:draft.md` is a name.
    public static func stripLineSuffix(_ path: String) -> String {
        guard let range = path.range(of: #":\d+(-\d+)?$"#, options: .regularExpression) else { return path }
        return String(path[..<range.lowerBound])
    }

    /// `Loader.swift:40-58` → `40...58`, else `nil`.
    public static func lineRange(_ path: String) -> ClosedRange<Int>? {
        guard let range = path.range(of: #":\d+(-\d+)?$"#, options: .regularExpression) else { return nil }
        let digits = path[path.index(after: range.lowerBound)..<range.upperBound].split(separator: "-")
        guard let first = digits.first.flatMap({ Int($0) }), first > 0 else { return nil }
        guard digits.count > 1, let second = Int(digits[1]), second > 0 else { return first...first }
        // `58-40` still means those two lines.
        return Swift.min(first, second)...Swift.max(first, second)
    }

    /// The one place `resolve`'s reason literals are mapped.
    public static func refusalLabel(_ reason: String) -> String {
        switch reason {
        case "no path": return "no_path"
        case "the board has no directory": return "no_board_directory"
        case "outside the board's directory": return "outside_board_directory"
        case "no such file": return "no_such_file"
        default: return "other"
        }
    }

    /// Unstripped: the only place a `:40-58` suffix still exists.
    public static func citedPath(in action: IslandAction) -> String {
        path(in: action.paramsJSON)
    }

    private static func path(in paramsJSON: String) -> String {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["path"] as? String else { return "" }
        return path
    }
}
