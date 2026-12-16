import Foundation

public struct PastedItem: Sendable, Equatable {
    /// Anything else is refused. An image is the path of the PNG Canvas saved; the board's agent opens the file itself.
    public enum Kind: String, Sendable, Equatable {
        case link
        case text
        case image
    }

    /// A text-only model given a path would describe a picture it never saw, so it is told it cannot see it.
    public static let imageVisibilityGuard = "You cannot see this image unless the image itself is "
        + "attached to the user's message. If they ask what it shows and it is not attached, say you "
        + "can't see it and offer to have the board's agent open the file; never describe its contents."

    public let kind: Kind
    /// The full text, trimmed at the ends only; an image's absolute path. The brief seal never abbreviates it.
    public let text: String
    /// Read by `CurrentState.pullRequestNumber(in:)`, the codebase's one PR detector.
    public let pullRequestNumber: Int?
    public let pastedAt: Date
    /// Names the paste for its chip, remove button and island. Not part of equality: pastes compare by content.
    public let id: UUID
    /// An image's original file name; `nil` for links and text.
    public let title: String?

    public init(kind: Kind, text: String, pullRequestNumber: Int? = nil, pastedAt: Date = Date(),
                id: UUID = UUID(), title: String? = nil) {
        self.kind = kind
        self.text = text
        self.pullRequestNumber = pullRequestNumber
        self.pastedAt = pastedAt
        self.id = id
        self.title = title
    }

    public static func == (lhs: PastedItem, rhs: PastedItem) -> Bool {
        lhs.kind == rhs.kind && lhs.text == rhs.text
            && lhs.pullRequestNumber == rhs.pullRequestNumber && lhs.pastedAt == rhs.pastedAt
    }

    /// Derived from the id so the chip finds its island without a table. A link opens a Preview island with its own id.
    public var islandID: String {
        switch kind {
        case .image: return "image-paste-\(id.uuidString.lowercased())"
        case .text: return "text-paste-\(id.uuidString.lowercased())"
        case .link: return "preview-paste-\(id.uuidString.lowercased())"
        }
    }

    public var chipLabel: String {
        switch kind {
        case .image:
            return title ?? (text as NSString).lastPathComponent
        case .link:
            guard let url = URL(string: text), let host = url.host, !host.isEmpty else { return text }
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        case .text:
            let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            let head = words.prefix(5).joined(separator: " ")
            return words.count > 5 ? head + "…" : head
        }
    }

    public var wordCount: Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// For the preface's opening and the toast preview.
    public func firstLines(_ count: Int) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(count)
            .joined(separator: "\n")
    }
}
