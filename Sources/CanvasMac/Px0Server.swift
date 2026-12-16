import AppKit
import Base
import Runtime
import Stage
import Foundation

/// One px0 per board folder, released by the same rule as every served preview.
/// `url(for:)` returns nil instead of throwing; the caller falls back to `NSWorkspace`.
@MainActor
final class Px0Server {
    private let supervisor: ServeSupervisor

    init(supervisor: ServeSupervisor) { self.supervisor = supervisor }

    func url(for path: String, lines: ClosedRange<Int>?, cwd: String, boardID: UUID) async -> URL? {
        let root = URL(fileURLWithPath: cwd).standardizedFileURL.path
        guard let binary = Px0Launch.locateBinary() else {
            Trace.line("px0 not installed")
            return nil
        }
        let recipe = ResolvedServeRecipe(kind: .code, command: nil, folder: root, portHint: nil,
                                         readyPath: "/", title: "px0")
        let holder = ServeHolder(boardID: boardID, token: "px0")
        let handle: ServeHandle
        do {
            handle = try supervisor.acquire(recipe, launch: Px0Launch.launch(binary: binary, root: root),
                                            holder: holder)
        } catch {
            // A launch that throws leaves the holder at `.failed`; release it.
            supervisor.release(holder)
            Trace.line("px0 start failed cwd=\(root) error=\(error)")
            return nil
        }
        // Alive but not answering: restart rather than wait again.
        if supervisor.status(handle.key) == .notReady {
            do {
                try supervisor.restart(handle.key)
            } catch {
                Trace.line("px0 restart failed cwd=\(root) error=\(error)")
                return nil
            }
        }
        guard await supervisor.waitUntilReady(handle.key),
              let port = supervisor.url(handle.key)?.port,
              let string = Px0Link.url(port: port, cwd: root, path: path, lines: lines),
              let url = try? PreviewURLPolicy.validatedURL(string) else {
            Trace.line("px0 no url path=\(path) cwd=\(root)")
            return nil
        }
        // px0 reads its git view once at boot and shows no changes until its first index is done, so wait for it.
        if URL(fileURLWithPath: path).standardizedFileURL.path == root {
            await Self.waitForIndex(port: port)
        }
        return url
    }

    static let codeTaskIDPrefix = "px0:"

    static func isPx0Island(_ islandID: String, descriptor: PreviewDescriptor) -> Bool {
        descriptor.taskID?.hasPrefix(codeTaskIDPrefix) == true
    }

    /// Reuses the px0 already serving the folder, else starts one. `boardCwd` stands in for a folder an island saved before it was kept.
    func liveURL(islandID: String, descriptor: PreviewDescriptor, boardID: UUID,
                 boardCwd: String?) async -> URL? {
        guard let taskID = descriptor.taskID, taskID.hasPrefix(Self.codeTaskIDPrefix),
              let cwd = descriptor.projectPath ?? boardCwd else {
            Trace.line("px0 island reconnect failed island=\(islandID) reason=no folder saved")
            return nil
        }
        let path = String(taskID.dropFirst(Self.codeTaskIDPrefix.count))
        let line = URLComponents(url: descriptor.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "line" })?.value.flatMap { Int($0) }
        guard let url = await url(for: path, lines: line.map { $0...$0 }, cwd: cwd, boardID: boardID) else {
            Trace.line("px0 island reconnect failed island=\(islandID) reason=px0 has no url path=\(path)")
            return nil
        }
        return url
    }

    static let indexWait: TimeInterval = 8

    private static func waitForIndex(port: Int) async {
        guard let meta = URL(string: "http://127.0.0.1:\(port)/api/meta") else { return }
        let deadline = Date().addingTimeInterval(indexWait)
        while Date() < deadline {
            if let (data, _) = try? await URLSession.shared.data(from: meta),
               String(decoding: data, as: UTF8.self).contains("\"ready\":true") { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        Trace.line("px0 index not ready after \(Int(indexWait))s port=\(port)")
    }
}
