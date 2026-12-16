import Foundation
import Synchronization

/// A pasted or dropped PDF, or a pasted article link, for the `read` pack. Read off the main actor.
/// The full text (cut at `keptLimit`) is saved for the deep run; `passOne` is what the quick answer reads.
public struct DocumentSource: Sendable, Equatable, Codable {
    /// Exactly as given.
    public var ref: String
    /// `paper` for a PDF, `article` for a link.
    public var kind: String
    public var title: String?
    /// `nil` while being read or when it could not be read.
    public var textPath: String?
    /// Title, abstract or first page, headings and conclusion, cut at `passOneLimit`.
    public var passOne: String
    public var characters: Int
    public var reading: Bool
    /// PNGs beside the text, with captions. `nil` on older records and while reading.
    public var figures: [DocumentFigure]?

    /// Characters.
    public static let keptLimit = 400_000
    /// Characters.
    public static let passOneLimit = 6_000

    public init(ref: String, kind: String, title: String? = nil, textPath: String? = nil, passOne: String = "",
                characters: Int = 0, reading: Bool = false, figures: [DocumentFigure]? = nil) {
        self.reading = reading
        self.figures = figures
        self.ref = ref
        self.kind = kind
        self.title = title
        self.textPath = textPath
        self.passOne = passOne
        self.characters = characters
    }

    public var briefLine: String {
        var line = "Source (\(kind)): \(ref)" + (title.map { ", titled \"\($0)\"" } ?? "") + "."
        if reading {
            line += " Bicycle is still extracting its text. Read the source itself with the three-pass method."
        } else if let textPath {
            line += " Bicycle extracted its full text (\(characters) characters) to `\(textPath)`, a local file. Read"
                + " that file in full with the Read tool: pass 1, then pass 2 of the three-pass method. Do not fetch"
                + " the source or its figures from the web; the text and figures given here are the source."
        } else {
            line += " Bicycle could not extract its text. Read the source itself with the three-pass method."
        }
        line += " Every claim names its location in the source: a section, a figure, a table, a page or a"
            + " short quote. A claim with no location is not written."
        if let figures = figuresLine { line += "\n" + figures }
        return line
    }

    /// Paths and captions, so the agent opens the ones a claim depends on.
    public var figuresLine: String? {
        guard let figures, !figures.isEmpty else { return nil }
        let lines = figures.map { figure in
            "- \(figure.label)" + (figure.location.isEmpty ? "" : " (\(figure.location))") + ": `\(figure.path)`"
                + (figure.caption.isEmpty ? "" : " — \(figure.caption)")
        }
        return "Bicycle saved \(figures.count) figure\(figures.count == 1 ? "" : "s") of the source as local PNG"
            + " image files. Open a figure's file with the Read tool before you explain it or a claim rests on it;"
            + " cite it by its label. Do not fetch the paper or its figures from the web.\n"
            + lines.joined(separator: "\n")
    }

    /// For the trace: the caption word matched, `figure 1`, or `first`.
    public var methodFigureReason: String {
        guard let figure = methodFigure else { return "none" }
        let caption = figure.caption.lowercased()
        if let word = Self.methodWords.first(where: { caption.contains($0) }) { return "caption names \(word)" }
        return figure.number == 1 ? "figure 1" : "first figure"
    }

    static let methodWords = ["architecture", "method", "overview", "model", "framework", "pipeline"]

    /// The first caption naming the architecture, method, overview or model, else Figure 1, else the first.
    public var methodFigure: DocumentFigure? {
        guard let figures, !figures.isEmpty else { return nil }
        let words = Self.methodWords
        if let named = figures.first(where: { figure in
            let caption = figure.caption.lowercased()
            return words.contains { caption.contains($0) }
        }) { return named }
        return figures.first(where: { $0.number == 1 }) ?? figures.first
    }
}

public struct DocumentFigure: Sendable, Equatable, Codable {
    public var number: Int?
    /// "Figure 3", or "Figure (unnumbered 2)" when the caption names none.
    public var label: String
    public var caption: String
    /// "page 4", "section 3.1 Method", or empty.
    public var location: String
    public var path: String

    /// `canvas-media://figure/<board>/<id>/<file>` (`CanvasMediaSchemeHandler`); `nil` outside
    /// a `<board>/figures/<id>/` folder.
    public var islandURL: String? {
        let file = URL(fileURLWithPath: path)
        let folder = file.deletingLastPathComponent()
        let figures = folder.deletingLastPathComponent()
        guard figures.lastPathComponent == "figures" else { return nil }
        let board = figures.deletingLastPathComponent().lastPathComponent
        guard UUID(uuidString: board) != nil else { return nil }
        return "canvas-media://figure/\(board)/\(folder.lastPathComponent)/\(file.lastPathComponent)"
    }
    public var width: Int
    public var height: Int

    public init(number: Int?, label: String, caption: String, location: String, path: String, width: Int,
                height: Int) {
        self.number = number
        self.label = label
        self.caption = caption
        self.location = location
        self.path = path
        self.width = width
        self.height = height
    }
}

extension PresentationSkill {
    public static let documentSubject = "document"

    public static func subjectKey(document ref: String) -> String {
        "doc:" + ref.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Newest wins. Saved at `<Application Support>/Canvas/documents/<board>/document.json`, removed with the board.
public final class DocumentSourceStore: Sendable {
    public static let shared = DocumentSourceStore()

    private struct State {
        var documents: [UUID: DocumentSource] = [:]
        var loaded: Set<UUID> = []
        /// With when the extraction started.
        var figuresStarted: [UUID: Date] = [:]
    }

    private let state = Mutex(State())
    private let root: URL?

    /// One folder per board; `nil` keeps records in memory only.
    public init(root: URL? = DocumentSourceStore.defaultRoot) {
        self.root = root
    }

    public static var defaultRoot: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Canvas/documents", isDirectory: true)
    }

    public func folder(board: UUID) -> URL? {
        root?.appendingPathComponent(board.uuidString, isDirectory: true)
    }

    /// Inside the board's folder, so the board's clear and delete take the figures too.
    public func figuresFolder(board: UUID, id: String) -> URL? {
        folder(board: board)?.appendingPathComponent("figures", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    public static func removeFigures(_ figures: [DocumentFigure]?) {
        guard let first = figures?.first else { return }
        let folder = URL(fileURLWithPath: first.path).deletingLastPathComponent()
        guard folder.deletingLastPathComponent().lastPathComponent == "figures" else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// The replaced text file is deleted unless `document` is still being read.
    public func set(_ document: DocumentSource, board: UUID) {
        let replaced = state.withLock { state -> DocumentSource? in
            state.loaded.insert(board)
            let old = state.documents[board]
            state.documents[board] = document
            return old
        }
        if !document.reading, let old = replaced?.textPath, old != document.textPath {
            try? FileManager.default.removeItem(atPath: old)
        }
        if !document.reading, let old = replaced?.figures, old.first?.path != document.figures?.first?.path {
            Self.removeFigures(old)
        }
        save(document, board: board)
    }

    /// Only when `ref` is still in play. Returns whether it was.
    @discardableResult
    public func finish(ref: String, board: UUID, title: String?, textPath: String?, passOne: String,
                       characters: Int) -> Bool {
        let done = state.withLock { held -> DocumentSource? in
            guard var document = held.documents[board], document.ref == ref else { return nil }
            document.title = title ?? document.title
            document.textPath = textPath
            document.passOne = passOne
            document.characters = characters
            document.reading = false
            held.documents[board] = document
            return document
        }
        guard let done else { return false }
        save(done, board: board)
        return true
    }

    /// `figuresEnded` marks the end, attached or not.
    public func figuresStarted(board: UUID) {
        state.withLock { $0.figuresStarted[board] = Date() }
    }

    public func figuresEnded(board: UUID) {
        state.withLock { _ = $0.figuresStarted.removeValue(forKey: board) }
    }

    public func figuresPending(board: UUID) -> Bool {
        state.withLock { $0.figuresStarted[board] != nil }
    }

    /// Returns whether the extraction ended in time.
    public func waitForFigures(board: UUID, atMost: TimeInterval) async -> Bool {
        let started = Date()
        while figuresPending(board: board) {
            if Date().timeIntervalSince(started) >= atMost { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Only when `ref` is still in play; the caller deletes the files when it was not.
    @discardableResult
    public func attachFigures(_ figures: [DocumentFigure], ref: String, board: UUID) -> Bool {
        let done = state.withLock { held -> DocumentSource? in
            guard var document = held.documents[board], document.ref == ref else { return nil }
            document.figures = figures
            held.documents[board] = document
            return document
        }
        guard let done else { return false }
        save(done, board: board)
        return true
    }

    /// When `ref` is still in play (a PDF whose text could not be read).
    public func restore(_ previous: DocumentSource?, replacing ref: String, board: UUID) {
        let restored = state.withLock { held -> DocumentSource?? in
            guard let failed = held.documents[board], failed.ref == ref else { return nil }
            held.documents[board] = previous
            return .some(failed)
        }
        guard let failed = restored else { return }
        if failed?.figures?.first?.path != previous?.figures?.first?.path { Self.removeFigures(failed?.figures) }
        if let previous {
            save(previous, board: board)
        } else if let file = recordFile(board: board) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    public func document(board: UUID) -> DocumentSource? {
        if let held = state.withLock({ $0.loaded.contains(board) ? Optional($0.documents[board]) : nil }) {
            return held
        }
        let loaded = load(board: board)
        return state.withLock { held in
            if !held.loaded.contains(board) {
                held.loaded.insert(board)
                held.documents[board] = loaded
            }
            return held.documents[board]
        }
    }

    public func remove(board: UUID) {
        state.withLock {
            $0.documents[board] = nil
            $0.loaded.insert(board)
        }
        if let folder = folder(board: board) { try? FileManager.default.removeItem(at: folder) }
    }

    private func recordFile(board: UUID) -> URL? {
        folder(board: board)?.appendingPathComponent("document.json")
    }

    private func save(_ document: DocumentSource, board: UUID) {
        guard let file = recordFile(board: board), let data = try? JSONEncoder().encode(document) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomicWhereSupported)
    }

    private func load(board: UUID) -> DocumentSource? {
        guard let file = recordFile(board: board), let data = try? Data(contentsOf: file),
              var document = try? JSONDecoder().decode(DocumentSource.self, from: data) else { return nil }
        // A read the app quit during never finishes.
        document.reading = false
        if let path = document.textPath, !FileManager.default.fileExists(atPath: path) { document.textPath = nil }
        document.figures = document.figures?.filter { FileManager.default.fileExists(atPath: $0.path) }
        return document
    }
}
