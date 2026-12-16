import Crypto
import Foundation

// Search finds chunks; the voice model gets whole files, kept in play across turns until Jev says the conversation moved on.

public struct BoardFile: Sendable, Equatable {
    public let sourceID: String
    public let path: String
    public let title: String
    public let kind: BoardSourceKind
    /// The model decides what is newer.
    public var date: Date
    /// Over `BoardFilesInPlay.wholeFileTokens`, only headings and matching sections with neighbours.
    public var text: String
    public var whole: Bool
    /// So a reload cuts the same sections. Empty for a whole file.
    public var sections: [Int]
    public var contentHash: String

    public init(sourceID: String, path: String, title: String, kind: BoardSourceKind, date: Date, text: String,
                whole: Bool, sections: [Int] = []) {
        self.sourceID = sourceID
        self.path = path
        self.title = title
        self.kind = kind
        self.date = date
        self.text = text
        self.whole = whole
        self.sections = sections
        self.contentHash = Self.hash(text)
    }

    /// Four characters per token, a rough English measure.
    public var tokens: Int { (text.count + 3) / 4 }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Jev scores each file after a turn: ≥0.6 stays, 0.3–0.6 twice in a row drops, <0.3 drops; no
/// answer drops nothing. Over budget the lowest goes first; a file that just joined never goes.
public struct BoardFilesInPlay: Sendable, Equatable {
    public static let maxFiles = 4
    public static let wholeFileTokens = 8_000
    public static let budgetTokens = 16_000
    public static let keepAtLeast = 0.6
    public static let dropBelow = 0.3

    public struct Entry: Sendable, Equatable {
        public var file: BoardFile
        public var probability: Double?
        public var unsure: Int
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public var files: [BoardFile] { entries.map(\.file) }
    public var totalTokens: Int { entries.reduce(0) { $0 + $1.file.tokens } }

    /// An existing file takes the found version, which may be newer.
    public mutating func admit(_ found: [BoardFile]) {
        var joined: Set<String> = []
        for file in found {
            if let at = entries.firstIndex(where: { $0.file.sourceID == file.sourceID }) {
                entries[at].file = file
                continue
            }
            guard entries.count < Self.maxFiles || evictOne(sparing: joined),
                  fits(file) || makeRoom(for: file, sparing: joined) else { continue }
            entries.append(Entry(file: file, probability: nil, unsure: 0))
            joined.insert(file.sourceID)
        }
    }

    /// A changed file is sent at its new version; a missing one leaves.
    public mutating func refresh(_ reloaded: [String: BoardFile?]) {
        entries = entries.compactMap { entry in
            guard let fresh = reloaded[entry.file.sourceID] else { return entry }
            guard let fresh else { return nil }
            var updated = entry
            updated.file = fresh
            return updated
        }
    }

    public mutating func apply(probabilities: [String: Double], thresholds: JevThresholds = .shipped) {
        entries = entries.compactMap { entry in
            guard let probability = probabilities[entry.file.sourceID] else { return entry }
            var updated = entry
            updated.probability = probability
            if probability >= thresholds.fileKeepAtLeast {
                updated.unsure = 0
                return updated
            }
            if probability < thresholds.fileDropBelow { return nil }
            updated.unsure += 1
            return updated.unsure >= 2 ? nil : updated
        }
    }

    private func fits(_ file: BoardFile) -> Bool {
        totalTokens + file.tokens <= Self.budgetTokens
    }

    private mutating func makeRoom(for file: BoardFile, sparing: Set<String>) -> Bool {
        guard file.tokens <= Self.budgetTokens else { return false }
        while !fits(file) {
            guard evictOne(sparing: sparing) else { return false }
        }
        return true
    }

    private mutating func evictOne(sparing: Set<String>) -> Bool {
        let candidates = entries.indices.filter { !sparing.contains(entries[$0].file.sourceID) }
        guard let victim = candidates.min(by: {
            (entries[$0].probability ?? 1) < (entries[$1].probability ?? 1)
        }) else { return false }
        entries.remove(at: victim)
        return true
    }
}

// MARK: - Loading files

/// Reads whole text from disk when the source is a local file; otherwise stitches it from chunks.
public struct BoardFileLoader: Sendable {
    public let store: any BoardChunkStore
    public let boardID: UUID
    /// Bytes.
    public static let maximumReadBytes = 4 << 20

    public init(store: any BoardChunkStore, boardID: UUID) {
        self.store = store
        self.boardID = boardID
    }

    public func files(for passages: [BoardPassage]) -> [BoardFile] {
        var order: [String] = []
        var matched: [String: (chunk: BoardChunk, ordinals: Set<Int>)] = [:]
        for passage in passages {
            let id = passage.chunk.sourceID
            if matched[id] == nil {
                order.append(id)
                matched[id] = (passage.chunk, [])
            }
            matched[id]?.ordinals.insert(passage.chunk.ordinal)
        }
        return order.compactMap { id in
            guard let match = matched[id] else { return nil }
            return load(head: match.chunk, sections: match.ordinals.sorted())
        }
    }

    public func reload(_ file: BoardFile) -> BoardFile? {
        guard let head = ((try? store.boardChunks(boardID: boardID, sourceID: file.sourceID)) ?? []).first
        else { return nil }
        return load(head: head, sections: file.sections)
    }

    private func load(head: BoardChunk, sections wanted: [Int]) -> BoardFile? {
        let chunks = ((try? store.boardChunks(boardID: boardID, sourceID: head.sourceID)) ?? [])
            .sorted { $0.ordinal < $1.ordinal }
        let first = chunks.first ?? head
        let text = Self.readFile(first.provenance) ?? Self.stitch(chunks.isEmpty ? [head] : chunks)
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        let path = first.locator.isEmpty ? first.provenance : first.locator
        if (text.count + 3) / 4 <= BoardFilesInPlay.wholeFileTokens {
            return BoardFile(sourceID: first.sourceID, path: path, title: first.title, kind: first.kind,
                             date: first.recordedAt, text: text, whole: true)
        }
        let sectioned = Self.sections(of: chunks, around: wanted, headings: Self.headings(in: text))
        return BoardFile(sourceID: first.sourceID, path: path, title: first.title, kind: first.kind,
                         date: first.recordedAt, text: sectioned, whole: false, sections: wanted)
    }

    static func readFile(_ provenance: String) -> String? {
        guard provenance.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: provenance)
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maximumReadBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Chunks overlap; each is joined without the repeated text.
    static func stitch(_ chunks: [BoardChunk]) -> String {
        var text = ""
        for chunk in chunks {
            let next = chunk.text
            guard !text.isEmpty else { text = next; continue }
            var overlap = min(next.count, text.count, 400)
            while overlap > 0, !text.hasSuffix(String(next.prefix(overlap))) { overlap -= 1 }
            text += (overlap > 20 ? "" : "\n\n") + String(next.dropFirst(overlap > 20 ? overlap : 0))
        }
        return text
    }

    static func headings(in text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("#") }
    }

    static func sections(of chunks: [BoardChunk], around wanted: [Int], headings: [String]) -> String {
        var ordinals: Set<Int> = []
        for ordinal in wanted { ordinals.formUnion([ordinal - 1, ordinal, ordinal + 1]) }
        let picked = chunks.filter { ordinals.contains($0.ordinal) }
        var parts: [String] = []
        if !headings.isEmpty { parts.append("Headings of the whole file:\n" + headings.joined(separator: "\n")) }
        var run: [BoardChunk] = []
        for chunk in picked {
            if let last = run.last, chunk.ordinal != last.ordinal + 1 {
                parts.append("[…]\n" + stitch(run))
                run = []
            }
            run.append(chunk)
        }
        if !run.isEmpty { parts.append("[…]\n" + stitch(run)) }
        return String(parts.joined(separator: "\n\n").prefix(BoardFilesInPlay.wholeFileTokens * 4))
    }
}
