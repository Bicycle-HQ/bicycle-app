import Foundation
import Base

// The web-view island uses the persistent website data store, so a site logged into stays logged in across restarts.

extension BoardCanvasCoordinator {

    public enum WebViewIslandError: Error, Equatable, Sendable {
        case invalidURL(String)
    }

    /// Mints a web-view island (`webview-<uuid>`) loading `rawURL`, labelled with the URL. Only `http`/`https`; else throws.
    @discardableResult
    public func revealWebView(
        rawURL: String,
        author: CanvasObject.Author = .user,
        label: String? = nil
    ) throws -> CanvasObject {
        let url = try Self.validatedWebURL(rawURL)
        let entry = NativeIslandCatalog.webview
        let id = "webview-\(UUID().uuidString)"
        let object = CanvasObject(
            id: id,
            kind: .island,
            frame: frameOutsideTaskAreas(size: entry.defaultFrame.size, parent: nil),
            label: label ?? url.absoluteString,
            author: author,
            island: CanvasObject.IslandPayload(
                minimized: false, islandType: entry.type, webURL: url
            )
        )
        guard case .applied = applyJournaled(
            CanvasWrite(op: .create(object), baseRevision: nil, author: author)
        ) else {
            throw WebViewIslandError.invalidURL(rawURL)
        }
        Trace.line("web-view island minted id=\(id) url=\(url.absoluteString)")
        canvas.reveal(id)
        return document[id] ?? object
    }

    /// Unjournaled: the page opened on is journaled at mint; following links is live-only state.
    public func noteWebViewURL(islandID: String, url: String) {
        guard var object = document[islandID],
              object.island?.islandType == NativeIslandCatalog.webview.type,
              object.label != url
        else { return }
        object.label = url
        _ = applyUnjournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .user))
    }

    /// The same gate `IslandWebHost` applies, so a bad URL never mints an island.
    static func validatedWebURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              }),
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host, !host.isEmpty
        else {
            throw WebViewIslandError.invalidURL(raw)
        }
        components.scheme = scheme
        guard let url = components.url else { throw WebViewIslandError.invalidURL(raw) }
        return url
    }
}
