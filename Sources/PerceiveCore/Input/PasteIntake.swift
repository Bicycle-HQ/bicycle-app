import Base
import Foundation

@MainActor
public protocol PasteIntakeHost: AnyObject {
    func clipboard() -> PasteClassifier.Pasteboard
    func showRefusal(_ reason: String)
    func isTalking(boardID: UUID) -> Bool
    func updatePastedItem(_ item: PastedItem, for boardID: UUID)
    /// Opens in the Preview island its paste-strip chip owns (`item.islandID`).
    func openPastedPreview(_ item: PastedItem, url: URL, trust: PreviewTrust, boardID: UUID)
    func showPasteBanner(_ item: PastedItem, talkIsOn: Bool, boardID: UUID)
    func sendUserTurn(_ text: String, context: String?) async
    /// `nil` when the clipboard holds no image.
    func clipboardImage() -> PastedImageBytes?
    /// Written to the board's conversation with no reply, so Chat shows it.
    func keepImageTurn(_ text: String, context: String, boardID: UUID)
    /// When true, the skill's paste opening is the one reply and the paste sends no turn.
    func skillOwnsPaste(_ item: PastedItem) -> Bool
    func clipboardDocument() -> URL?
    /// Reads the PDF off the main actor.
    func addDocument(at url: URL, boardID: UUID)
    /// The host sends this paste's turn itself, later (a pasted link being read).
    func holdsPasteTurn(_ item: PastedItem, boardID: UUID) -> Bool
}

extension PasteIntakeHost {
    public func clipboardImage() -> PastedImageBytes? { nil }
    public func keepImageTurn(_ text: String, context: String, boardID: UUID) {}
    public func skillOwnsPaste(_ item: PastedItem) -> Bool { false }
    public func clipboardDocument() -> URL? { nil }
    public func addDocument(at url: URL, boardID: UUID) {}
    public func holdsPasteTurn(_ item: PastedItem, boardID: UUID) -> Bool { false }
}

public struct PastedImageBytes: Sendable {
    public let data: Data
    public let filename: String
    public let size: BoardSize

    public init(data: Data, filename: String, size: BoardSize) {
        self.data = data
        self.filename = filename
        self.size = size
    }
}

@MainActor
public final class PasteIntake {
    public weak var host: (any PasteIntakeHost)?

    public init(host: (any PasteIntakeHost)? = nil) {
        self.host = host
    }

    /// A paste is a turn, the way a click is one; it rides on the turn's `context`. With Talk off
    /// the paste is kept for the next conversation on this board.
    public func paste(boardID: UUID) {
        guard let host else { return }
        // Before the image: Finder also puts the file's icon on the clipboard.
        if let document = host.clipboardDocument() {
            host.addDocument(at: document, boardID: boardID)
            return
        }
        // Before the classifier, which refuses anything image-like.
        if let image = host.clipboardImage() {
            addImage(image, boardID: boardID)
            return
        }
        switch PasteClassifier.classify(host.clipboard()) {
        case .nothing:
            return

        case let .refused(reason):
            Trace.line("paste: refused reason=\(reason)")
            host.showRefusal(PasteClassifier.imageRefusal)

        case let .pasted(item):
            let talking = host.isTalking(boardID: boardID)
            host.updatePastedItem(item, for: boardID)
            if item.kind == .link,
               let trust = try? PreviewTrust.forUserEnteredURL(item.text),
               let url = try? trust.validatedURL(item.text) {
                host.openPastedPreview(item, url: url, trust: trust, boardID: boardID)
            }
            Trace.line("paste: kind=\(item.kind.rawValue) "
                       + "board=\(String(boardID.uuidString.prefix(8))) "
                       + "chars=\(item.text.count) "
                       + "pr=\(item.pullRequestNumber.map(String.init) ?? "none") "
                       + "talk=\(talking ? "on" : "off")")
            host.showPasteBanner(item, talkIsOn: talking, boardID: boardID)
            guard talking else { return }
            // A pull request the code-change skill takes is opened by its paste opening, not a turn.
            if host.skillOwnsPaste(item) {
                Trace.line("paste: no turn kind=\(item.kind.rawValue) reason=a skill's paste opening owns it")
                return
            }
            if host.holdsPasteTurn(item, boardID: boardID) {
                Trace.line("paste: turn held kind=\(item.kind.rawValue) reason=the link is being read")
                return
            }
            Task { await host.sendUserTurn(Self.turnText(for: item), context: item.text) }
        }
    }

    /// Written to a Canvas-owned file so the board's agent has a path to open.
    public func addImage(_ image: PastedImageBytes, boardID: UUID) {
        guard let host else { return }
        let pasteID = UUID()
        let fileID = pasteID.uuidString.lowercased()
        Trace.line("image import: board=\(String(boardID.uuidString.prefix(8))) paste=\(fileID) "
                   + "bytes=\(image.data.count)")
        let ext = (image.filename as NSString).pathExtension.isEmpty
            ? "png" : (image.filename as NSString).pathExtension
        guard let saved = Self.saveImageFile(image.data, ext: ext, islandID: fileID, boardID: boardID) else {
            Trace.line("image import: save failed board=\(String(boardID.uuidString.prefix(8))) paste=\(fileID)")
            host.showRefusal("Couldn’t save that image.")
            return
        }
        let item = PasteClassifier.image(savedAt: saved.path, id: pasteID, title: image.filename)
        let talking = host.isTalking(boardID: boardID)
        host.updatePastedItem(item, for: boardID)
        Trace.line("paste: kind=image board=\(String(boardID.uuidString.prefix(8))) "
                   + "path=\(saved.lastPathComponent) talk=\(talking ? "on" : "off")")
        host.showPasteBanner(item, talkIsOn: talking, boardID: boardID)
        guard talking else {
            // With Talk off the turn is written here, as the aggregator would, with no reply.
            host.keepImageTurn(Self.turnText(for: item), context: item.text, boardID: boardID)
            return
        }
        Task { await host.sendUserTurn(Self.turnText(for: item), context: item.text) }
    }

    public func addDocument(_ item: PastedItem, boardID: UUID) {
        guard let host else { return }
        let talking = host.isTalking(boardID: boardID)
        host.updatePastedItem(item, for: boardID)
        Trace.line("paste: kind=document board=\(String(boardID.uuidString.prefix(8))) chars=\(item.text.count)"
                   + " talk=\(talking ? "on" : "off")")
        host.showPasteBanner(item, talkIsOn: talking, boardID: boardID)
        guard talking else { return }
        Task { await host.sendUserTurn(Self.turnText(for: item), context: item.text) }
    }

    /// Outside the board's folder: a headless board has none, and screenshots must not land in a repository.
    public static func saveImageFile(_ data: Data, ext: String, islandID: String, boardID: UUID) -> URL? {
        let directory = DocumentImageFiles.boardFolder(boardID)
        let file = directory.appendingPathComponent("\(islandID).\(ext)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomicWhereSupported)
            return file
        } catch {
            return nil
        }
    }

    /// Short: the whole paste is already on the turn's `context`.
    public static func turnText(for item: PastedItem) -> String {
        switch item.kind {
        case .link: return "[pasted] \(item.text)"
        case .text: return "[pasted] text, \(item.wordCount) words"
        case .image: return TurnAttachment.pastedImageTurn
        }
    }
}
