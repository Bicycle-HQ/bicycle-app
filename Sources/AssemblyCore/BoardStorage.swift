import Foundation
import Base

// Keys: boards/index.json, boards/<UUID>/snapshot.json, boards/<UUID>/ledger.jsonl (one `JournalEvent` per line, oldest first).

public struct BoardSnapshot: Codable, Equatable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var boardID: UUID
    public var title: String
    /// The person renamed it: the core never names it again.
    public var titledByPerson: Bool
    public var revision: Int
    public var updatedAt: String
    public var objects: [CanvasObject]
    /// `If-Match` for the next `PUT`; `nil`: never stored in the cloud.
    public var cloudRevision: Int?
    public var cloudLedgerSeq: Int64
    /// Text hash per spoken row `seq`: a revised spoken row is sent again as a `spokenUserTurn`.
    public var cloudSpokenSent: [String: String]
    /// Opaque.
    public var cloudLedgerCursor: String?

    public init(boardID: UUID, title: String = "", titledByPerson: Bool = false, revision: Int = 0,
                updatedAt: String, objects: [CanvasObject] = [], cloudRevision: Int? = nil,
                cloudLedgerSeq: Int64 = 0, cloudSpokenSent: [String: String] = [:], cloudLedgerCursor: String? = nil) {
        format = Self.currentFormat
        self.boardID = boardID
        self.title = title
        self.titledByPerson = titledByPerson
        self.revision = revision
        self.updatedAt = updatedAt
        self.objects = objects
        self.cloudRevision = cloudRevision
        self.cloudLedgerSeq = cloudLedgerSeq
        self.cloudSpokenSent = cloudSpokenSent
        self.cloudLedgerCursor = cloudLedgerCursor
    }

    private enum CodingKeys: String, CodingKey {
        case format, boardID, title, titledByPerson, revision, updatedAt, objects, cloudRevision
        case cloudLedgerSeq, cloudSpokenSent, cloudLedgerCursor
        /// Legacy, read only: rows 1…n before rows were numbered.
        case cloudLedgerCount
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(format, forKey: .format)
        try c.encode(boardID, forKey: .boardID)
        try c.encode(title, forKey: .title)
        try c.encode(titledByPerson, forKey: .titledByPerson)
        try c.encode(revision, forKey: .revision)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(objects, forKey: .objects)
        try c.encodeIfPresent(cloudRevision, forKey: .cloudRevision)
        try c.encode(cloudLedgerSeq, forKey: .cloudLedgerSeq)
        if !cloudSpokenSent.isEmpty { try c.encode(cloudSpokenSent, forKey: .cloudSpokenSent) }
        try c.encodeIfPresent(cloudLedgerCursor, forKey: .cloudLedgerCursor)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? Self.currentFormat
        boardID = try c.decode(UUID.self, forKey: .boardID)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        titledByPerson = try c.decodeIfPresent(Bool.self, forKey: .titledByPerson) ?? false
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        objects = try c.decodeIfPresent([CanvasObject].self, forKey: .objects) ?? []
        cloudRevision = try c.decodeIfPresent(Int.self, forKey: .cloudRevision)
        let legacyCount = try c.decodeIfPresent(Int64.self, forKey: .cloudLedgerCount) ?? 0
        cloudLedgerSeq = try c.decodeIfPresent(Int64.self, forKey: .cloudLedgerSeq) ?? legacyCount
        cloudSpokenSent = try c.decodeIfPresent([String: String].self, forKey: .cloudSpokenSent) ?? [:]
        cloudLedgerCursor = try c.decodeIfPresent(String.self, forKey: .cloudLedgerCursor)
    }

    /// Excludes the islands on every board (the sketch, the activity feed).
    public var islandCount: Int {
        let defaults = Set(NativeIslandCatalog.defaultMinted.map(\.type))
        return objects.filter { object in
            guard object.kind == .island, let island = object.island else { return false }
            return !defaults.contains(island.islandType)
        }.count
    }

    public func journal(sessionID: String) -> [JournalEvent] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return objects.compactMap { object in
            guard let data = try? encoder.encode(object) else { return nil }
            let payload = CanvasEventPayload(objectID: object.id, objectJSON: String(decoding: data, as: UTF8.self),
                                             revision: object.revision, author: object.author.rawValue)
            return JournalEvent(sessionID: sessionID, boardID: boardID, kind: .canvasObjectCreated(payload))
        }
    }

    public var listing: BoardListing {
        BoardListing(boardID: boardID, title: title, updatedAt: updatedAt, islandCount: islandCount)
    }
}

public struct BoardIndexEntry: Codable, Equatable, Sendable {
    public var boardID: UUID
    public var title: String
    public var updatedAt: String
    public var islandCount: Int
    public var revision: Int
    public var cloudRevision: Int?
    public var folder: String?

    public init(_ snapshot: BoardSnapshot) {
        boardID = snapshot.boardID
        title = snapshot.title
        updatedAt = snapshot.updatedAt
        islandCount = snapshot.islandCount
        revision = snapshot.revision
        cloudRevision = snapshot.cloudRevision
    }

    public var listing: BoardListing {
        BoardListing(boardID: boardID, title: title, updatedAt: updatedAt, islandCount: islandCount, folder: folder)
    }
}

/// Written with milliseconds in UTC; read in any ISO-8601 form, including Python's `isoformat()`.
public enum BoardTime {
    public static func string(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func date(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        if let date = whole.date(from: text) { return date }
        guard let dot = text.firstIndex(of: ".") else { return nil }
        let digits = text[text.index(after: dot)...].prefix { $0.isNumber }
        guard digits.count > 3 else { return nil }
        let rest = text[text.index(after: dot)...].dropFirst(digits.count)
        return fractional.date(from: String(text[..<dot]) + "." + digits.prefix(3) + rest)
    }

    public static func normalised(_ text: String) -> String {
        date(text).map(string) ?? text
    }

    /// Text that does not parse is oldest.
    public static func isLater(_ a: String, than b: String) -> Bool {
        (date(a) ?? .distantPast) > (date(b) ?? .distantPast)
    }
}

/// Where the engine keeps boards: blobs on the web, the person's real boards on the Mac.
public protocol BoardStorage: Sendable {
    func readIndex() async throws -> [BoardIndexEntry]
    func writeIndex(_ entries: [BoardIndexEntry]) async throws
    func readSnapshot(_ id: UUID) async throws -> BoardSnapshot?
    func writeSnapshot(_ snapshot: BoardSnapshot) async throws
    func readLedger(_ id: UUID) async throws -> [JournalEvent]
    func writeLedger(_ events: [JournalEvent], boardID: UUID) async throws
    func delete(_ id: UUID) async throws
}

public struct BlobBoardStorage: BoardStorage {
    public let blobs: any BlobStore

    public init(blobs: any BlobStore) { self.blobs = blobs }

    public static let indexKey = "boards/index.json"
    public static func snapshotKey(_ id: UUID) -> String { "boards/\(id.uuidString)/snapshot.json" }
    public static func ledgerKey(_ id: UUID) -> String { "boards/\(id.uuidString)/ledger.jsonl" }

    static func snapshotEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func ledgerEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    static func ledgerDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    public func readIndex() async throws -> [BoardIndexEntry] {
        guard let data = try await blobs.read(Self.indexKey) else { return [] }
        return try JSONDecoder().decode([BoardIndexEntry].self, from: data)
    }

    public func writeIndex(_ entries: [BoardIndexEntry]) async throws {
        try await blobs.write(try Self.snapshotEncoder().encode(entries), key: Self.indexKey)
    }

    public func readSnapshot(_ id: UUID) async throws -> BoardSnapshot? {
        guard let data = try await blobs.read(Self.snapshotKey(id)) else { return nil }
        return try JSONDecoder().decode(BoardSnapshot.self, from: data)
    }

    public func writeSnapshot(_ snapshot: BoardSnapshot) async throws {
        try await blobs.write(try Self.snapshotEncoder().encode(snapshot), key: Self.snapshotKey(snapshot.boardID))
    }

    public func readLedger(_ id: UUID) async throws -> [JournalEvent] {
        guard let data = try await blobs.read(Self.ledgerKey(id)) else { return [] }
        return Self.decodeLines(data)
    }

    public func writeLedger(_ events: [JournalEvent], boardID: UUID) async throws {
        try await blobs.write(try Self.encodeLines(events), key: Self.ledgerKey(boardID))
    }

    public func delete(_ id: UUID) async throws {
        try await blobs.delete(Self.snapshotKey(id))
        try await blobs.delete(Self.ledgerKey(id))
    }

    public static func encodeLines(_ events: [JournalEvent]) throws -> Data {
        let encoder = ledgerEncoder()
        var data = Data()
        for event in events {
            data.append(try encoder.encode(event))
            data.append(0x0A)
        }
        return data
    }

    /// A line that does not decode is skipped and traced.
    public static func decodeLines(_ data: Data) -> [JournalEvent] {
        let decoder = ledgerDecoder()
        return data.split(separator: 0x0A).compactMap { line in
            do {
                return try decoder.decode(JournalEvent.self, from: Data(line))
            } catch {
                Trace.line("boards: a ledger line does not decode: \(error)")
                return nil
            }
        }
    }

    // MARK: Ledger rows ↔ journal rows

    /// A spoken message is a `spokenUserTurn`, so a later revision folds into it on read.
    public static func journalRow(_ row: MemoryConversationLedger.Row) -> JournalEvent {
        let kind: JournalEvent.Kind = if let spokenID = row.spokenID {
            .spokenUserTurn(id: spokenID, text: row.text)
        } else {
            .turn(speaker: row.speaker, text: row.text, islands: row.islandIDs.isEmpty ? nil : row.islandIDs)
        }
        return JournalEvent(id: row.seq > 0 ? row.seq : nil, at: row.at, sessionID: row.scope.sessionID,
                            boardID: row.scope.boardID, kind: kind)
    }

    /// A row with no saved number (an older ledger, another client's) is numbered after the one before it.
    public static func rows(_ events: [JournalEvent], boardID: UUID) -> [MemoryConversationLedger.Row] {
        let scope = ConversationScope.board(id: boardID, sessionID: BicycleEngine.sessionID(for: boardID))
        var rows: [MemoryConversationLedger.Row] = []
        var last: Int64 = 0
        func next(_ id: Int64?) -> Int64 {
            last = (id.map { $0 > last ? $0 : nil } ?? nil) ?? last + 1
            return last
        }
        for event in events {
            switch event.kind {
            case let .turn(speaker, text, islands):
                rows.append(.init(scope: scope, speaker: speaker, text: text, islandIDs: islands ?? [],
                                  seq: next(event.id), at: event.at))
            case let .spokenUserTurn(id, text):
                if let index = rows.lastIndex(where: { $0.spokenID == id }) {
                    rows[index].text = text
                } else {
                    rows.append(.init(scope: scope, speaker: .user, text: text, spokenID: id,
                                      seq: next(event.id), at: event.at))
                }
            default:
                continue
            }
        }
        return rows
    }

    /// FNV-1a, 64 bits.
    public static func textHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }

    public static func history(_ rows: [MemoryConversationLedger.Row], count: Int = 50) -> [HistoryTurn] {
        rows.compactMap { row -> HistoryTurn? in
            switch row.speaker {
            case .user: HistoryTurn(role: HistoryTurn.user, text: row.text)
            case .canvas: HistoryTurn(role: HistoryTurn.assistant, text: row.text)
            case .agent: nil
            }
        }.suffix(count).map { $0 }
    }
}
