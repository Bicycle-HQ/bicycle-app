import Base
import Runtime
import KnowledgeBase
import Foundation

public struct StopEvent: Sendable {
    public let sessionID: String
    public let cwd: String
    public let transcriptPath: String
    /// Matches the transcript user record's `promptId`; see DispatchTracker.
    public let promptID: String
    public let receivedAt: Date
    /// Transcript size in bytes when parsed, not at correlation (up to 120 s later),
    /// so a later turn appending cannot move the TurnWindow's end. `nil` when unknown.
    public let transcriptEndOffset: UInt64?
    /// Capped to 8,000 characters at parse. `nil` means the key was absent.
    public let lastAssistantMessage: String?

    public init(sessionID: String,
                cwd: String,
                transcriptPath: String,
                promptID: String,
                receivedAt: Date,
                transcriptEndOffset: UInt64? = nil,
                lastAssistantMessage: String? = nil) {
        self.sessionID = sessionID
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.promptID = promptID
        self.receivedAt = receivedAt
        self.transcriptEndOffset = transcriptEndOffset
        self.lastAssistantMessage = lastAssistantMessage
    }
}

/// One file per event, published by atomic rename, so reads are never partial or interleaved.
/// Polls because polling is least likely to stop silently.
@MainActor
public final class StopEventWatcher {
    private var timer: Timer?
    private let directory: URL
    private let onEvent: (StopEvent) -> Void

    /// Pre-existing events are swept, not replayed.
    private var startupBaseline: Set<String> = []

    public init(directory: URL = StopHookInstaller.eventsDirectory,
                onEvent: @escaping (StopEvent) -> Void) {
        self.directory = directory
        self.onEvent = onEvent
    }

    public func start() {
        startupBaseline = Set(eventFiles().map(\.lastPathComponent))
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Only a rename to `.event` publishes a file; temp files are excluded.
    private func eventFiles() -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return contents
            .filter { $0.pathExtension == "event" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if l == r { return lhs.lastPathComponent < rhs.lastPathComponent }
                return l < r
            }
    }

    /// Deletes every file, including unparseable ones, or they retry forever.
    public func drain() {
        for file in eventFiles() {
            let name = file.lastPathComponent
            defer { try? FileManager.default.removeItem(at: file) }

            if startupBaseline.contains(name) {
                startupBaseline.remove(name)
                continue
            }
            guard let data = try? Data(contentsOf: file),
                  let event = Self.parse(String(decoding: data, as: UTF8.self))
            else { continue }
            onEvent(event)
        }
    }

    public static func parse(_ text: String) -> StopEvent? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = object["session_id"] as? String
        else { return nil }
        let transcriptPath = object["transcript_path"] as? String ?? ""
        let lastAssistantMessage = (object["last_assistant_message"] as? String)
            .map { String($0.prefix(8_000)) }
        return StopEvent(
            sessionID: sessionID,
            cwd: object["cwd"] as? String ?? "",
            transcriptPath: transcriptPath,
            promptID: object["prompt_id"] as? String ?? "",
            receivedAt: Date(),
            transcriptEndOffset: Self.fileSize(atPath: transcriptPath),
            lastAssistantMessage: lastAssistantMessage
        )
    }

    /// `nil` for unknown, not a false 0.
    private static func fileSize(atPath path: String) -> UInt64? {
        guard !path.isEmpty,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? UInt64
        else { return nil }
        return size
    }
}
