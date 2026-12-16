import Foundation
import Base

/// When several apply, the highest `rank` wins.
public enum BoardRunStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case idle
    case running
    case needsInput
    case failed
    case doneUnseen

    public var rank: Int {
        switch self {
        case .needsInput: 4
        case .failed: 3
        case .running: 2
        case .doneUnseen: 1
        case .idle: 0
        }
    }
}

public struct BoardRunSummary: Codable, Sendable, Equatable {
    public var status: BoardRunStatus
    public var count: Int
    public var detail: String?

    public init(status: BoardRunStatus = .idle, count: Int = 0, detail: String? = nil) {
        self.status = status
        self.count = count
        self.detail = detail
    }

    public static let idle = BoardRunSummary()
}

public struct SessionListVM: Codable, Sendable, Equatable {
    public struct Row: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        public var title: String
        public var updatedAt: Date
        public var ageLabel: String
        public var isCurrent: Bool
        public var status: BoardRunSummary

        public init(id: UUID, title: String, updatedAt: Date, ageLabel: String, isCurrent: Bool,
                    status: BoardRunSummary = .idle) {
            self.id = id
            self.title = title
            self.updatedAt = updatedAt
            self.ageLabel = ageLabel
            self.isCurrent = isCurrent
            self.status = status
        }
    }

    public struct Group: Codable, Sendable, Equatable, Identifiable {
        /// `""`: no folder.
        public var id: String
        public var path: String
        public var name: String
        public var rows: [Row]
        public var collapsed: Bool

        public init(id: String, path: String, name: String, rows: [Row], collapsed: Bool) {
            self.id = id
            self.path = path
            self.name = name
            self.rows = rows
            self.collapsed = collapsed
        }

        public var hasMore: Bool { rows.count > SessionListVM.visibleCount }

        public var holdsCurrent: Bool { rows.contains(where: \.isCurrent) }

        /// The current row is shown even past `visibleCount`.
        public func shown(expanded: Bool) -> [Row] {
            guard !expanded, hasMore else { return rows }
            var shown = Array(rows.prefix(SessionListVM.visibleCount))
            if let current = rows.dropFirst(SessionListVM.visibleCount).first(where: \.isCurrent) {
                shown.append(current)
            }
            return shown
        }
    }

    public struct Source: Sendable, Equatable {
        public var id: UUID
        public var title: String
        /// `""`: none.
        public var folder: String
        public var createdAt: Date?
        public var updatedAt: Date
        public var archivedAt: Date?
        public var status: BoardRunSummary

        public init(id: UUID, title: String, folder: String = "", createdAt: Date? = nil, updatedAt: Date,
                    archivedAt: Date? = nil, status: BoardRunSummary = .idle) {
            self.status = status
            self.id = id
            self.title = title
            self.folder = folder
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.archivedAt = archivedAt
        }
    }

    public static let visibleCount = 5
    public static let noFolderName = "No folder"

    public var groups: [Group]
    public var archived: [Row]
    public var currentID: UUID?
    public var hasBoards: Bool

    public init(groups: [Group], archived: [Row], currentID: UUID?, hasBoards: Bool) {
        self.groups = groups
        self.archived = archived
        self.currentID = currentID
        self.hasBoards = hasBoards
    }

    /// `held` boards and `hidden` folders stay out of the list unless they hold the current board.
    public init(sources: [Source], currentID: UUID?, held: Set<UUID> = [], hidden: [String: Date] = [:],
                collapsed: Set<String> = [], now: Date,
                dateLabel: (Date) -> String = SessionListVM.defaultDateLabel) {
        let live = sources.filter { $0.archivedAt == nil }
        let listed = live.filter { !held.contains($0.id) || $0.id == currentID }
        func row(_ source: Source) -> Row {
            Row(id: source.id, title: source.title, updatedAt: source.updatedAt,
                ageLabel: Self.ageLabel(source.updatedAt, now: now, dateLabel: dateLabel),
                isCurrent: source.id == currentID, status: source.status)
        }
        var order: [String] = []
        var byFolder: [String: [Source]] = [:]
        for source in listed {
            let key = source.folder.trimmingCharacters(in: .whitespaces)
            if byFolder[key] == nil { order.append(key) }
            byFolder[key, default: []].append(source)
        }
        let folders = order.map { key -> (key: String, sources: [Source]) in
            (key, byFolder[key, default: []].sorted(by: Self.newerFirst))
        }
        .sorted { Self.newerFirst($0.sources[0], $1.sources[0]) }
        .filter { folder in
            guard let removedAt = hidden[folder.key] else { return true }
            if let currentID, folder.sources.contains(where: { $0.id == currentID }) { return true }
            return folder.sources.contains { ($0.createdAt ?? .distantPast) > removedAt }
        }
        groups = folders.map { folder in
            Group(id: folder.key, path: folder.key, name: Self.folderName(folder.key),
                  rows: folder.sources.map(row), collapsed: collapsed.contains(folder.key))
        }
        archived = sources.filter { $0.archivedAt != nil }
            .sorted { a, b in
                let x = a.archivedAt ?? .distantPast, y = b.archivedAt ?? .distantPast
                return x != y ? x > y : Self.newerFirst(a, b)
            }
            .map(row)
        self.currentID = currentID
        hasBoards = !live.isEmpty
    }

    public init(listings: [BoardListing], currentID: UUID?, now: Date,
                dateLabel: (Date) -> String = SessionListVM.defaultDateLabel) {
        self.init(sources: listings.map { listing in
            Source(id: listing.boardID, title: listing.title, folder: listing.folder ?? "",
                   updatedAt: BoardTime.date(listing.updatedAt) ?? .distantPast)
        }, currentID: currentID, now: now, dateLabel: dateLabel)
    }

    /// Ties fall to creation, then id, so the order never flickers.
    static func newerFirst(_ a: Source, _ b: Source) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        let x = a.createdAt ?? .distantPast, y = b.createdAt ?? .distantPast
        if x != y { return x > y }
        return a.id.uuidString < b.id.uuidString
    }

    public static func folderName(_ key: String) -> String {
        guard !key.isEmpty else { return noFolderName }
        return key.split(separator: "/").last.map(String.init) ?? key
    }

    /// A clock skew is "now".
    public static func ageLabel(_ date: Date, now: Date,
                                dateLabel: (Date) -> String = SessionListVM.defaultDateLabel) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400))d"
        default: return dateLabel(date)
        }
    }

    /// Without a locale's formatter; the Mac passes its own, localised.
    public static func defaultDateLabel(_ date: Date) -> String {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.month, .day], from: date)
        guard let month = parts.month, let day = parts.day, (1...12).contains(month) else { return "" }
        return "\(months[month - 1]) \(day)"
    }
}
