import Base
import Runtime
import KnowledgeBase
import Foundation

/// Decodes leniently: interactive sessions carry `pid`/`status`, background ones `id`/`state`.
public struct AgentSession: Identifiable, Hashable, Sendable, Decodable {
    public let pid: Int32?
    public let backgroundID: String?
    public let cwd: String
    public let kind: String
    public let startedAt: Date?
    public let sessionID: String
    public let name: String
    public let activity: String?

    public var voiceLabel: String

    public enum CodingKeys: String, CodingKey {
        case pid
        case id
        case cwd
        case kind
        case startedAt
        case sessionId
        case name
        case status
        case state
    }

    /// `voiceLabel` uses the decoder's rule, so a synthetic session is labelled like a decoded one.
    public init(pid: Int32?, backgroundID: String?, cwd: String, kind: String,
                startedAt: Date?, sessionID: String, name: String, activity: String?) {
        self.pid = pid
        self.backgroundID = backgroundID
        self.cwd = cwd
        self.kind = kind
        self.startedAt = startedAt
        self.sessionID = sessionID
        self.name = name
        self.activity = activity
        self.voiceLabel = AgentSession.singleSessionLabel(
            cwd: cwd, name: name, pid: pid, backgroundID: backgroundID, sessionID: sessionID
        )
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        backgroundID = try c.decodeIfPresent(String.self, forKey: .id)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "unknown"
        sessionID = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "(unnamed)"
        activity = try c.decodeIfPresent(String.self, forKey: .status)
            ?? c.decodeIfPresent(String.self, forKey: .state)
        // Milliseconds since epoch.
        if let ms = try c.decodeIfPresent(Double.self, forKey: .startedAt) {
            startedAt = Date(timeIntervalSince1970: ms / 1000)
        } else {
            startedAt = nil
        }
        voiceLabel = AgentSession.singleSessionLabel(
            cwd: cwd, name: name, pid: pid, backgroundID: backgroundID, sessionID: sessionID
        )
    }

    public var id: String {
        if !sessionID.isEmpty { return sessionID }
        if let pid { return "pid:\(pid)" }
        return backgroundID ?? UUID().uuidString
    }

    public var displayFolder: String {
        cwd.isEmpty ? "—" : (cwd as NSString).lastPathComponent
    }

    // MARK: - voiceLabel

    /// Fallback order: folder, then a human-chosen name, then a stable identifier.
    private static func singleSessionLabel(
        cwd: String, name: String, pid: Int32?, backgroundID: String?, sessionID: String
    ) -> String {
        if let folder = folderName(fromCWD: cwd) { return folder }
        if let name = meaningfulName(name) { return name }
        if let pid { return "pid \(pid)" }
        if let backgroundID, !backgroundID.isEmpty { return backgroundID }
        return sessionID.isEmpty ? "session" : sessionID
    }

    private static func folderName(fromCWD cwd: String) -> String? {
        guard !cwd.isEmpty else { return nil }
        let folder = (cwd as NSString).lastPathComponent
        return folder.isEmpty ? nil : folder
    }

    private static func meaningfulName(_ name: String) -> String? {
        (name.isEmpty || name == "(unnamed)") ? nil : name
    }
}
