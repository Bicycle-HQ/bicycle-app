import Foundation
import Base

// Opens http(s) links, or an `.mp4` in Canvas's video-jobs folder, in the default browser; never a
// turn. Anything else is refused: the address is unchecked model text.
public enum IslandLink {

    public static let actionType = "open_url"

    public enum Resolution: Equatable, Sendable {
        case open(URL)
        case refused(given: String, reason: String)
    }

    public static func resolve(action: IslandAction, videoJobsRoot: URL? = defaultVideoJobsRoot) -> Resolution? {
        guard action.actionType == actionType else { return nil }
        let given = url(in: action.paramsJSON)
        let trimmed = given.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .refused(given: given, reason: "no url") }
        if let url = URL(string: trimmed), url.isFileURL {
            guard let local = videoFile(url, root: videoJobsRoot) else {
                return .refused(given: given, reason: "file url outside the video folder")
            }
            return .open(local)
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return .refused(given: given, reason: "not an http or https url")
        }
        return .open(url)
    }

    /// Answer islands sometimes write repo files as `@OpenUrl` links; `EvidenceLink.resolve` decides if one is inside the board's folder.
    public static func evidenceAction(for given: String) -> IslandAction {
        let trimmed = given.trimmingCharacters(in: .whitespacesAndNewlines)
        var path = trimmed
        if let url = URL(string: trimmed), url.isFileURL { path = url.path }
        let data = (try? JSONSerialization.data(withJSONObject: ["path": path])) ?? Data()
        return IslandAction(actionType: EvidenceLink.actionType,
                            paramsJSON: String(data: data, encoding: .utf8) ?? "{}",
                            message: "")
    }

    public static var defaultVideoJobsRoot: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Canvas/video-jobs", isDirectory: true)
    }

    /// Only `<root>/<uuid>/<name>.mp4`, after `..` and symlinks are resolved.
    static func videoFile(_ url: URL, root: URL?) -> URL? {
        guard let root else { return nil }
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parts = file.pathComponents
        guard parts.count == base.count + 2,
              Array(parts.prefix(base.count)) == base,
              UUID(uuidString: parts[base.count]) != nil,
              file.pathExtension.lowercased() == "mp4" else { return nil }
        return file
    }

    /// No query or fragment in the log.
    public static func describe(_ url: URL) -> String {
        (url.host ?? "") + url.path
    }

    private static func url(in paramsJSON: String) -> String {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = object["url"] as? String else { return "" }
        return url
    }
}
