import Compose
import Runtime
import Foundation

/// Uses `URLSession.shared` like the turn senders, so the first turn reuses this pooled connection. Failures only trace.
final class VoiceConnectionWarmer: @unchecked Sendable {
    static let shared = VoiceConnectionWarmer()

    typealias Target = VoiceConnectionWarmup.Target

    private let lock = NSLock()
    private var target: Target?
    private var keepAlive: ConnectionKeepAlive?

    func begin(_ target: Target?) {
        end()
        guard let target else {
            AppModel.trace("llm warm-up skipped: no cloud host for this route")
            return
        }
        let keepAlive = ConnectionKeepAlive { await Self.send(target) }
        lock.withLock {
            self.target = target
            self.keepAlive = keepAlive
        }
        Task { await keepAlive.start() }
    }

    func confirm(_ target: Target?) {
        let current = lock.withLock { self.target }
        guard target != current else { return }
        AppModel.trace("llm warm-up retarget from=\(current?.url.host ?? "none") to=\(target?.url.host ?? "none")")
        begin(target)
    }

    func noteRequest(to url: URL?) {
        let (target, keepAlive) = lock.withLock { (self.target, self.keepAlive) }
        guard let target, let keepAlive, let host = url?.host,
              host.caseInsensitiveCompare(target.url.host ?? "") == .orderedSame
        else { return }
        Task { await keepAlive.noteUse() }
    }

    func end() {
        let keepAlive = lock.withLock {
            let current = self.keepAlive
            self.keepAlive = nil
            self.target = nil
            return current
        }
        if let keepAlive { Task { await keepAlive.stop() } }
    }

    private static func send(_ target: Target) async {
        var request = URLRequest(url: target.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = target.method
        let host = target.url.host ?? "(none)"
        let started = Date()
        do {
            let (_, response) = try await BicycleAuthorization.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppModel.trace("llm warm-up host=\(host) method=\(target.method) status=\(status) elapsed_ms=\(elapsedMS(since: started))")
        } catch {
            AppModel.trace("llm warm-up host=\(host) method=\(target.method) error=\(error.localizedDescription) elapsed_ms=\(elapsedMS(since: started))")
        }
    }

    private static func elapsedMS(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }
}
