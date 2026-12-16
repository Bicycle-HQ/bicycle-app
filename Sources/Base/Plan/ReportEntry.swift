import Foundation

// The board's latest agent reports as the decider reads them.

extension Decide {

    /// Newest first.
    public static let maxReports = 3

    public struct ReportEntry: Sendable, Equatable, Codable {

        /// One change or finding.
        public struct Point: Sendable, Equatable, Codable {
            /// The change's why, or the finding itself.
            public var text: String
            /// The file path, URL or place label. Empty for a finding with no source.
            public var name: String
            /// Whiteboard element ids resolve to the whiteboard. `nil` for a finding with no source.
            public var address: Address?
            /// Where the view moves while it is named; `nil` when not on the board.
            public var shown: Address?

            public init(text: String, name: String, address: Address?, shown: Address?) {
                self.text = text
                self.name = name
                self.address = address
                self.shown = shown
            }
        }

        public enum About: String, Sendable, Equatable {
            case changes
            case findings
        }

        /// `report-1` is the newest.
        public var key: String
        public var task: UUID?
        public var notice: String
        public var failed: Bool
        public var changes: [Point]
        public var findings: [Point]
        /// `Decide.Report.measured`.
        public var measured: String? = nil

        public init(key: String, task: UUID?, notice: String, failed: Bool = false, changes: [Point] = [],
                    findings: [Point] = []) {
            self.key = key
            self.task = task
            self.notice = notice
            self.failed = failed
            self.changes = changes
            self.findings = findings
        }

        public func points(_ about: About) -> [Point] {
            about == .changes ? changes : findings
        }

        public func optionKey(_ about: About) -> String { key + "-" + about.rawValue }

        public func optionLabel(_ about: About) -> String {
            let count = points(about).count
            let notice = notice.count > 80 ? String(notice.prefix(80)) + "…" : notice
            switch about {
            case .changes:
                let tally = count == 0 ? "it recorded no changes" : count == 1 ? "1 change" : "\(count) changes"
                return "What the agent changed, and why, in the run that reported “\(notice)” (\(tally))"
            case .findings:
                let tally = count == 0 ? "it recorded no findings" : count == 1 ? "1 finding" : "\(count) findings"
                return "What the agent found, in the run that reported “\(notice)” (\(tally))"
            }
        }
    }

    public struct ReportAnswer: Sendable, Equatable {
        public var entry: ReportEntry
        public var about: ReportEntry.About

        public init(entry: ReportEntry, about: ReportEntry.About) {
            self.entry = entry
            self.about = about
        }

        /// `index` is 0-based: `change1`, `finding2`.
        public func cueKey(_ index: Int) -> String {
            (about == .changes ? "change" : "finding") + "\(index + 1)"
        }

        public var traceName: String {
            entry.key + ":" + about.rawValue + ":"
                + entry.points(about).map { ($0.shown ?? $0.address)?.optionKey ?? "-" }.joined(separator: ",")
        }
    }
}
