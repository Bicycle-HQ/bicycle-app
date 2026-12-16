import Foundation

// px0 reads `path` and `line` from the query once at boot, so the URL is the whole instruction.
// `path` is relative to the board's cwd and re-checked here.
public enum Px0Link {

    /// `path` equal to `cwd` names no file; px0 then opens its git diff view when the folder has uncommitted changes.
    public static func url(
        port: Int,
        cwd: String,
        path: String,
        lines: ClosedRange<Int>?
    ) -> String? {
        guard (1024...65_535).contains(port), !cwd.isEmpty, !path.isEmpty else { return nil }

        let root = URL(fileURLWithPath: cwd).standardizedFileURL.pathComponents
        let file = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard file.count >= root.count, Array(file.prefix(root.count)) == root else { return nil }
        let relative = file.dropFirst(root.count).joined(separator: "/")

        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.path = "/"
        guard !relative.isEmpty else { return components.string }
        var items = [URLQueryItem(name: "path", value: relative)]
        // px0 can land on one line only, so a range sends its first line.
        if let lines { items.append(URLQueryItem(name: "line", value: String(lines.lowerBound))) }
        components.queryItems = items
        return components.string
    }
}
