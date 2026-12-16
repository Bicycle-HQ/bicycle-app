import Foundation

/// YouTube's embed refuses to play with no referrer, so a YouTube island loads a one-iframe page with `origin` as base URL.
public enum YouTubeEmbed {
    /// Only sent as the referrer; nothing is fetched from it.
    public static let origin = URL(string: "https://usebicycle.app/")!

    /// No-cookie host; no other channels' related videos at the end.
    public static func embedURL(videoID: String) -> URL {
        URL(string: "https://www.youtube-nocookie.com/embed/\(videoID)?rel=0&playsinline=1")!
    }

    public static func watchURL(videoID: String) -> URL {
        URL(string: "https://youtu.be/\(videoID)")!
    }

    /// `/embed/<id>` on youtube.com or youtube-nocookie.com.
    public static func isEmbed(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), url.scheme?.lowercased() == "https" else { return false }
        let hosts = ["www.youtube-nocookie.com", "youtube-nocookie.com", "www.youtube.com", "youtube.com"]
        return hosts.contains(host) && url.path.hasPrefix("/embed/") && url.path.count > "/embed/".count
    }

    /// One iframe filling the island. Nil for any other URL.
    public static func wrapperHTML(for url: URL) -> String? {
        guard isEmbed(url) else { return nil }
        let src = url.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return """
            <!doctype html><html><head><meta charset="utf-8">\
            <meta name="viewport" content="width=device-width,initial-scale=1">\
            <style>html,body{margin:0;height:100%;background:#000}\
            iframe{position:fixed;inset:0;width:100%;height:100%;border:0}</style></head>\
            <body><iframe src="\(src)" referrerpolicy="strict-origin-when-cross-origin" \
            allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen></iframe>\
            </body></html>
            """
    }
}
