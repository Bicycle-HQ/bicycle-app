import Base
import Foundation

public enum ReadinessProbe {
    /// `.code`: TCP connect. Others: an HTTP GET answered with status < 500.
    public static func answers(_ url: URL, kind: ServeRecipe.Kind) async -> Bool {
        if kind == .code {
            guard let port = url.port else { return false }
            return LoopbackPort.answers(port: port)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "GET"
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode < 500
    }
}
