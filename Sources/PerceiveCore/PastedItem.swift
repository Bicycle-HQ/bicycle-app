import Foundation
import Base
import KnowledgeBase

public enum PasteClassifier {

    /// `holdsImageOrFile` is true for an image or a file URL.
    public struct Pasteboard: Sendable, Equatable {
        public let string: String?
        public let urlString: String?
        public let holdsImageOrFile: Bool

        public init(string: String? = nil, urlString: String? = nil, holdsImageOrFile: Bool = false) {
            self.string = string
            self.urlString = urlString
            self.holdsImageOrFile = holdsImageOrFile
        }
    }

    public enum Outcome: Sendable, Equatable {
        /// No toast, trace, or turn.
        case nothing
        /// Said out loud: a ⌘V that silently declines looks broken.
        case refused(reason: String)
        case pasted(PastedItem)
    }

    public static let imageRefusal = "Clipboard is a file — images, text and links only for now."

    /// Image and file first: a file copied in Finder also carries its path as a string.
    public static func classify(_ board: Pasteboard, at now: Date = Date()) -> Outcome {
        if board.holdsImageOrFile { return .refused(reason: "image") }

        if let urlString = board.urlString.map(Self.trimmed), isWebLink(urlString) {
            return .pasted(link(urlString, at: now))
        }

        let text = Self.trimmed(board.string ?? "")
        guard !text.isEmpty else { return .nothing }

        // A single token only, so a paragraph containing a link stays a paragraph.
        if !text.contains(where: { $0.isWhitespace || $0.isNewline }), isWebLink(text) {
            return .pasted(link(text, at: now))
        }

        // No pull-request read: in long text "#22" is more likely a passing reference than the subject.
        return .pasted(PastedItem(kind: .text, text: text, pullRequestNumber: nil, pastedAt: now))
    }

    private static func link(_ url: String, at now: Date) -> PastedItem {
        PastedItem(kind: .link, text: url,
                   pullRequestNumber: CurrentState.pullRequestNumber(in: url), pastedAt: now)
    }

    public static func image(savedAt path: String, at now: Date = Date(), id: UUID = UUID(),
                             title: String? = nil) -> PastedItem {
        PastedItem(kind: .image, text: path, pullRequestNumber: nil, pastedAt: now, id: id, title: title)
    }

    private static func isWebLink(_ candidate: String) -> Bool {
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Derived here so a test can reach it; `CanvasMac` has no test target.
public struct PasteToastText: Sendable, Equatable {
    public let symbolName: String
    public let title: String
    /// Colour alone is never the signal, so the kind is spelled out.
    public let kindWord: String
    public let preview: String
    public let pullRequestPill: String?
    public let talkHint: String?
    public let isMuted: Bool

    public static let previewLineLimit = 60

    public static func make(_ item: PastedItem, talkIsOn: Bool) -> PasteToastText {
        PasteToastText(
            symbolName: item.kind == .link ? "link" : item.kind == .image ? "photo" : "doc.plaintext",
            title: "Pasted",
            kindWord: item.kind.rawValue,
            preview: preview(item),
            pullRequestPill: item.pullRequestNumber.map { "PR \($0)" },
            talkHint: talkIsOn ? nil : "· press Talk to use it",
            isMuted: !talkIsOn
        )
    }

    /// A link reads as host and path; text reads as its size and how it starts.
    private static func preview(_ item: PastedItem) -> String {
        switch item.kind {
        case .link:
            guard let url = URL(string: item.text), let host = url.host else { return item.text }
            return host + url.path
        case .image:
            return URL(fileURLWithPath: item.text).lastPathComponent
        case .text:
            let first = item.firstLines(1).trimmingCharacters(in: .whitespaces)
            let clipped = first.count > previewLineLimit
                ? String(first.prefix(previewLineLimit)) : first
            // The ellipsis appears only when there is more.
            let more = clipped != first || first != item.text
            return "\(grouped(item.wordCount)) words · \"\(clipped)\(more ? "…" : "")\""
        }
    }

    /// Not `NumberFormatter`: its grouping follows the locale, and this string is asserted in a test.
    static func grouped(_ value: Int) -> String {
        let digits = Array(String(value))
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return out
    }
}
