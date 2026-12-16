import Base
import Foundation

extension Urgency {
    public var storageName: String {
        switch self {
        case .interrupt: "interrupt"
        case .waitForPause: "waitForPause"
        case .showOnly: "showOnly"
        }
    }

    public init?(storageName: String) {
        switch storageName.trimmingCharacters(in: .whitespaces) {
        case "interrupt": self = .interrupt
        case "waitForPause": self = .waitForPause
        case "showOnly": self = .showOnly
        default: return nil
        }
    }

    public static let allCases: [Urgency] = [.interrupt, .waitForPause, .showOnly]
}

extension Decide.EventUrgencyDefaults {
    public static func storageKey(for kind: Decide.NoticeKind) -> String {
        "devEvent.urgency." + kind.rawValue
    }

    public static var storageKeys: [String] { Decide.NoticeKind.allCases.map(storageKey(for:)) }

    /// A missing or unreadable row is the shipped urgency.
    public init(rows: [String: String]) {
        var urgencies = Self.shipped.urgencies
        for kind in Decide.NoticeKind.allCases {
            if let raw = rows[Self.storageKey(for: kind)], let urgency = Urgency(storageName: raw) {
                urgencies[kind] = urgency
            }
        }
        self.init(urgencies: urgencies)
    }

    public var rows: [String: String] {
        var rows: [String: String] = [:]
        for kind in Decide.NoticeKind.allCases {
            rows[Self.storageKey(for: kind)] = urgency(for: kind).storageName
        }
        return rows
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var inForce: Decide.EventUrgencyDefaults = .shipped

    /// The stored set while dev mode is on, the shipped set otherwise; `DevModeStore` sets it.
    public static var current: Decide.EventUrgencyDefaults {
        lock.lock(); defer { lock.unlock() }
        return inForce
    }

    public static func setCurrent(_ urgencies: Decide.EventUrgencyDefaults) {
        lock.lock(); defer { lock.unlock() }
        inForce = urgencies
    }
}

extension Decide.NoticeKind {
    public var currentUrgency: Urgency { Decide.EventUrgencyDefaults.current.urgency(for: self) }
}

/// One helper so the source changes in one place; the consent question and the agent's report both read it.
public enum ReportUrgency {
    public static func of(_ kind: Decide.NoticeKind) -> Urgency {
        kind.currentUrgency
    }
}
