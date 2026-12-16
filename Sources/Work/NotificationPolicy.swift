import Foundation

/// The one owner of what interrupts the person; the side panel always shows everything.
public struct NotificationPolicy: Codable, Sendable, Equatable {

    public enum Event: String, Codable, Sendable, CaseIterable {
        /// A permission or builder question only the person can answer.
        case needsYou
        case result
        case failed
        /// Spoken in a call on its board, otherwise never; not a setting.
        case progress

        public static let configurable: [Event] = [.needsYou, .result, .failed]

        public init(_ kind: SessionNotification.Kind) {
            switch kind {
            case .permission, .question: self = .needsYou
            case .completion: self = .result
            case .error: self = .failed
            case .notice: self = .progress
            }
        }
    }

    public enum Place: String, Codable, Sendable, CaseIterable {
        case onBoard
        case away
    }

    /// Where the person is, seen from one board.
    public struct Presence: Sendable, Equatable {
        public var place: Place
        public var inCall: Bool

        public init(_ place: Place, inCall: Bool) {
            self.place = place
            self.inCall = inCall
        }

        public static let callOnBoard = Presence(.onBoard, inCall: true)
    }

    public enum Channel: String, Codable, Sendable, CaseIterable {
        case sidePanel
        case banner
        case speak
    }

    public enum SpokenStyle: String, Codable, Sendable, CaseIterable {
        case oneLine
        case gist
    }

    /// What to do beyond the side panel.
    public struct Delivery: Sendable, Equatable {
        public var speak: Bool
        public var banner: Bool

        public init(_ channel: Channel) {
            speak = channel == .speak
            banner = channel == .banner
        }
    }

    /// Minutes after midnight; `start` > `end` spans midnight.
    public struct QuietHours: Codable, Sendable, Equatable {
        public var enabled: Bool
        public var start: Int
        public var end: Int

        public init(enabled: Bool = false, start: Int = 22 * 60, end: Int = 7 * 60) {
            self.enabled = enabled
            self.start = start
            self.end = end
        }

        public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
            guard enabled, start != end else { return false }
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            return start < end ? (start..<end).contains(minute) : (minute >= start || minute < end)
        }
    }

    /// Only the cells the person changed.
    public var choices: [Event: [Place: Channel]]
    public var style: SpokenStyle
    public var mutedBoards: Set<UUID>
    public var quietHours: QuietHours

    public init() {
        choices = [:]
        style = .gist
        mutedBoards = []
        quietHours = QuietHours()
    }

    /// Missing keys take the default, so an older saved policy keeps what still exists.
    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        choices = try saved.decodeIfPresent([Event: [Place: Channel]].self, forKey: .choices) ?? choices
        style = try saved.decodeIfPresent(SpokenStyle.self, forKey: .style) ?? style
        mutedBoards = try saved.decodeIfPresent(Set<UUID>.self, forKey: .mutedBoards) ?? mutedBoards
        quietHours = try saved.decodeIfPresent(QuietHours.self, forKey: .quietHours) ?? quietHours
    }

    public func channel(for event: Event, at place: Place) -> Channel {
        if let chosen = choices[event]?[place] { return chosen }
        switch (event, place) {
        case (.needsYou, .onBoard), (.result, .onBoard), (.progress, .onBoard): return .speak
        case (.needsYou, .away): return .banner
        case (.result, .away), (.failed, _), (.progress, .away): return .sidePanel
        }
    }

    public mutating func set(_ channel: Channel, for event: Event, at place: Place) {
        choices[event, default: [:]][place] = channel
    }

    public func decide(event: Event, presence: Presence, board: UUID?, now: Date = Date()) -> Delivery {
        let questionOnly = Delivery(event == .needsYou ? .banner : .sidePanel)
        if let board, mutedBoards.contains(board) { return questionOnly }
        let chosen = channel(for: event, at: presence.place)
        // A call the person started is not cut by the clock.
        if presence.inCall { return Delivery(event == .progress && presence.place == .away ? .sidePanel : chosen) }
        if event == .progress || presence.place == .onBoard { return Delivery(.sidePanel) }
        if quietHours.contains(now) { return questionOnly }
        // With no call, Bicycle never speaks on its own.
        return Delivery(chosen == .speak ? .banner : chosen)
    }

    /// The spoken form: one line or the whole gist, naming the board when one is given.
    public func spoken(_ announcement: CompletionAnnouncer.Announcement, board: String?) -> CompletionAnnouncer.Announcement {
        var text = style == .oneLine ? announcement.headline : announcement.full
        if let board, !board.isEmpty { text = "On \(board): \(text)" }
        return CompletionAnnouncer.Announcement(full: text, headline: announcement.headline, id: announcement.id)
    }
}
