import Foundation

/// What a channel gave on a turn besides the words. A new channel is a new case with its own parts.
public enum TurnAttachment: Codable, Sendable, Equatable {
    case image(path: String)
    /// Text or a link the person pasted.
    case pasted(String)
    /// The marked screenshot when it is sent, and the targets the marks named. `capture` names the marks once.
    case laser(screenshot: String?, targets: [String], capture: UUID? = nil)

    public init(_ item: PastedItem) {
        self = item.kind == .image ? .image(path: item.text) : .pasted(item.text)
    }

    /// One rendered piece: a line under a brief heading, and the image file the line captions.
    public struct Part: Sendable, Equatable {
        public let heading: String
        public let line: String
        public let image: String?
    }

    /// The one rendering of a turn's attachment, read by the agent brief and the voice request alike.
    public var parts: [Part] {
        switch self {
        case let .image(path):
            [Part(heading: TaskBrief.imagesHeading, line: "Pasted image (saved at \(path)):", image: path)]
        case let .pasted(text): [Part(heading: TaskBrief.pastedHeading, line: text, image: nil)]
        case let .laser(screenshot, targets, _):
            (screenshot.map { [Part(heading: TaskBrief.imagesHeading,
                                    line: targets.isEmpty ? Self.laserNoHit : Self.laserShot, image: $0)] } ?? [])
                + targets.map { Part(heading: TaskBrief.pastedHeading, line: $0, image: nil) }
        }
    }

    /// The parts the voice keeps in its history; pasted text already rides the live context and the turn's words.
    public var voiceParts: [Part] {
        if case .pasted = self { return [] }
        return parts
    }

    /// Worded so no reader takes the screenshot for an item on the board.
    public static let laserNoHit = "The person pointed here (screenshot attached); no item was hit."
    public static let laserShot = "The person pointed here (screenshot attached, marks in yellow)."

    /// The brief section each part goes under, and its line there.
    public var briefLines: [(heading: String, line: String)] {
        parts.map { part in
            (heading: part.heading, line: part.image.map { part.line + "\n![](" + $0 + ")" } ?? part.line)
        }
    }

    /// Names a capture one turn owns, so a later turn does not take it again; nil for pasted text, which stays live.
    public var captureKey: String? {
        switch self {
        case let .image(path): path
        case .pasted: nil
        case let .laser(screenshot, targets, capture):
            capture?.uuidString ?? screenshot ?? targets.joined(separator: "\n")
        }
    }

    /// The turn's laser marks; the screenshot is saved once per capture in `folder`.
    public static func marked(_ marks: LaserMarks, folder: URL?) -> TurnAttachment? {
        let shot = marks.sendsImage ? marks.imagePNG.flatMap { save($0, capture: marks.capture, in: folder) } : nil
        guard shot != nil || !marks.promptLines.isEmpty else { return nil }
        return .laser(screenshot: shot, targets: marks.promptLines, capture: marks.capture)
    }

    private static func save(_ png: Data, capture: UUID, in folder: URL?) -> String? {
        #if os(WASI)
        return nil  // no local agents in the browser
        #else
        guard let folder else { return nil }
        let file = folder.appendingPathComponent("laser-\(capture.uuidString).png")
        if FileManager.default.fileExists(atPath: file.path) { return file.path }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: file)
            return file.path
        } catch {
            return nil
        }
        #endif
    }

    /// The words of a turn that pasted an image; its chat row names the file on a line of its own.
    public static let pastedImageTurn = "[pasted] image"

    /// The image a pasted-image chat row names; nil for any other row.
    public static func pastedImage(inTurn text: String) -> TurnAttachment? {
        guard text.hasPrefix(pastedImageTurn) else { return nil }
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("/") }.map { .image(path: $0) }
    }
}

/// Everything the person gave on one turn: the one person's part of every agent brief.
public struct TurnInput: Sendable, Equatable {
    public var words: [String]
    public var attachments: [TurnAttachment]

    public init(words: [String], attachments: [TurnAttachment] = []) {
        self.words = words
        self.attachments = attachments
    }

    /// The words with what the channels captured on turn `op`.
    public init(words: [String], op: UUID?) {
        self.init(words: words, attachments: op.map(TurnRecords.attachments(for:)) ?? [])
    }

    /// Words for running work: the words alone, or the brief's turn sections when something came with them.
    public var followUp: String {
        attachments.isEmpty ? words.joined(separator: "\n\n") : TaskBrief(turn: self, board: TaskBrief.Board()).text
    }
}

extension TaskEvent {
    /// The person's words to an agent carry what came with them on the turn.
    public func carrying(_ attachments: [TurnAttachment]) -> TaskEvent {
        switch self {
        case let .refine(words, by): .refine(TurnInput(words: [words], attachments: attachments).followUp, by: by)
        case let .askAgent(words, by): .askAgent(TurnInput(words: [words], attachments: attachments).followUp, by: by)
        default: self
        }
    }
}
