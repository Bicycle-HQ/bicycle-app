import Foundation

/// A board's working memory, given to the voice agent every turn: `disk` is the big picture,
/// `cache` recent background findings. `version` is advanced only by the store on a checked save.
public struct WorkingMemory: Codable, Sendable, Equatable {

    /// Manager tokens. Enforced by the writing call's output limit and quoted in its instruction; not a user setting.
    public static let maxTokens = 50_000

    /// Characters, not tokens: the voice model's tokenizer differs and none is in the codebase.
    public static let maxRenderedCharacters = 200_000

    public struct CacheEntry: Codable, Sendable, Equatable {
        /// A capped render drops every note before an agent answer, and never drops all answers.
        public enum Kind: String, Codable, Sendable, Equatable {
            case agentAnswer
            case note
        }

        /// Kept across rewrites, so a rendered `[<id>]` is stable when the entry is.
        public var id: String
        public var text: String
        public var source: String
        public var writtenAt: Date
        /// Not rendered.
        public var kind: Kind

        public init(id: String, text: String, source: String, writtenAt: Date, kind: Kind? = nil) {
            self.id = id
            self.text = text
            self.source = source
            self.writtenAt = writtenAt
            self.kind = kind ?? Kind.of(source: source, text: text)
        }

        private enum CodingKeys: String, CodingKey { case id, text, source, writtenAt, kind }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let id = try container.decode(String.self, forKey: .id)
            let text = try container.decode(String.self, forKey: .text)
            let source = try container.decode(String.self, forKey: .source)
            let writtenAt = try container.decode(Date.self, forKey: .writtenAt)
            self.init(id: id, text: text, source: source, writtenAt: writtenAt,
                      kind: try container.decodeIfPresent(Kind.self, forKey: .kind))
        }
    }

    public var boardID: UUID
    public var repoPath: String?
    /// A missing file is version 0; each checked save writes the checked version plus one.
    public var version: Int
    public var disk: String
    public var cache: [CacheEntry]
    public var updatedAt: Date
    public var producedByJob: String?
    /// Bytes, keyed by session id. Advanced only when a save succeeds.
    public var transcriptOffsets: [String: Int]
    /// Set by `WorkingMemoryPass` on save. A job here is not run again, so a card replayed after a quit adds nothing.
    public var recordedJobIDs: [String]
    /// ASR vocabulary only, never a source for answering a project question.
    public var transcriptionKeywords: [String]

    public static let maxRecordedJobIDs = 200

    public init(
        boardID: UUID,
        repoPath: String?,
        version: Int,
        disk: String,
        cache: [CacheEntry],
        updatedAt: Date,
        producedByJob: String?,
        transcriptOffsets: [String: Int],
        recordedJobIDs: [String] = []
    ) {
        self.init(
            boardID: boardID,
            repoPath: repoPath,
            version: version,
            disk: disk,
            cache: cache,
            updatedAt: updatedAt,
            producedByJob: producedByJob,
            transcriptOffsets: transcriptOffsets,
            recordedJobIDs: recordedJobIDs,
            transcriptionKeywords: nil
        )
    }

    public init(
        boardID: UUID,
        repoPath: String?,
        version: Int,
        disk: String,
        cache: [CacheEntry],
        updatedAt: Date,
        producedByJob: String?,
        transcriptOffsets: [String: Int],
        recordedJobIDs: [String],
        transcriptionKeywords: [String]?
    ) {
        self.boardID = boardID
        self.repoPath = repoPath
        self.version = version
        self.disk = disk
        self.cache = cache
        self.updatedAt = updatedAt
        self.producedByJob = producedByJob
        self.transcriptOffsets = transcriptOffsets
        self.recordedJobIDs = recordedJobIDs
        self.transcriptionKeywords = transcriptionKeywords
            ?? VoiceTranscriptionVocabulary.memoryKeywords(disk: disk, cache: cache)
    }

    private enum CodingKeys: String, CodingKey {
        case boardID, repoPath, version, disk, cache, updatedAt, producedByJob, transcriptOffsets, recordedJobIDs, transcriptionKeywords
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        boardID = try container.decode(UUID.self, forKey: .boardID)
        repoPath = try container.decodeIfPresent(String.self, forKey: .repoPath)
        version = try container.decode(Int.self, forKey: .version)
        disk = try container.decode(String.self, forKey: .disk)
        cache = try container.decode([CacheEntry].self, forKey: .cache)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        producedByJob = try container.decodeIfPresent(String.self, forKey: .producedByJob)
        transcriptOffsets = try container.decode([String: Int].self, forKey: .transcriptOffsets)
        recordedJobIDs = try container.decodeIfPresent([String].self, forKey: .recordedJobIDs) ?? []
        transcriptionKeywords = try container.decodeIfPresent([String].self, forKey: .transcriptionKeywords)
            ?? VoiceTranscriptionVocabulary.memoryKeywords(disk: disk, cache: cache)
    }

    public mutating func recordJobIDs(_ ids: [String]) {
        recordedJobIDs.append(contentsOf: ids)
        if recordedJobIDs.count > Self.maxRecordedJobIDs {
            recordedJobIDs.removeFirst(recordedJobIDs.count - Self.maxRecordedJobIDs)
        }
    }

    /// Upserts replace by id or append; then `removals` are dropped. Unnamed entries are left alone.
    public mutating func applyCache(upserts: [CacheEntry], removals: [String]) {
        for entry in upserts {
            if let index = cache.firstIndex(where: { $0.id == entry.id }) {
                cache[index] = entry
            } else {
                cache.append(entry)
            }
        }
        if !removals.isEmpty {
            let gone = Set(removals)
            cache.removeAll { gone.contains($0.id) }
        }
        rebuildTranscriptionKeywords()
    }

    public mutating func rebuildTranscriptionKeywords() {
        transcriptionKeywords = VoiceTranscriptionVocabulary.memoryKeywords(disk: disk, cache: cache)
    }

    // MARK: - Rendering

    /// By id, so an upsert keeps its place and the provider's cached prompt prefix survives the write.
    public var orderedCache: [CacheEntry] {
        cache.sorted { $0.id < $1.id }
    }

    /// Pure and byte-stable (no clock, version or dictionary), so the memory stays inside the cached prompt prefix.
    public func render() -> String {
        let ordered = orderedCache
        return Self.render(disk: disk, cache: ordered[...])
    }

    /// Drops notes first, oldest first, never every agent answer. The disk is never shortened.
    public func renderCapped() -> (text: String, droppedEntries: Int) {
        // Each part begins with a newline or `#` and ends with a newline, so no grapheme spans two parts.
        let diskPart = Self.diskSection(disk)
        let ordered = orderedCache
        var room = Self.maxRenderedCharacters - diskPart.count - Self.recentWorkHeader.count
        if let need = Self.answerNeed(ordered), room < need { room = need }
        let kept = Self.capped(ordered, room: room)
        return (Self.render(disk: disk, cache: kept[...]), ordered.count - kept.count)
    }

    /// Recent work first, then the project section. Entries drop before the disk is cut at a
    /// paragraph, leaving the newest answer `minimumAnswerCharacters`. Pure, so an unchanged memory
    /// stays cached.
    public func renderCappedForVoice() -> (text: String, droppedEntries: Int) {
        let ordered = orderedCache
        let entriesOverhead = Self.recentWorkHeader.count + 1
        var diskPart = Self.diskSection(Self.voiceDisk(disk))
        var room = Self.maxVoiceCharacters - diskPart.count - entriesOverhead
        if let need = Self.answerNeed(ordered), room < need {
            // The newest agent answer is never dropped; the room cut from the disk is the answer's alone.
            let diskLimit = Self.maxVoiceDiskCharacters - entriesOverhead - need
            diskPart = Self.diskSection(Self.voiceDisk(disk, limit: diskLimit))
            room = need
        }
        let kept = ordered.isEmpty ? [] : Self.capped(ordered, room: room)

        var text = ""
        if !kept.isEmpty {
            text += Self.recentWorkHeader
            for entry in kept { text += Self.entryBlock(entry) }
            text += "\n"
        }
        text += diskPart
        return (text, ordered.count - kept.count)
    }

    /// About 500 tokens.
    public static let minimumAnswerCharacters = 2_000

    static func answerNeed(_ ordered: [CacheEntry]) -> Int? {
        let newest = ordered.filter { $0.kind == .agentAnswer }
            .max { a, b in a.writtenAt != b.writtenAt ? a.writtenAt < b.writtenAt : a.id > b.id }
        return newest.map { min(minimumAnswerCharacters, entryBlock($0).count) }
    }

    /// Drops other notes first, oldest first, then agent answers oldest first while more than one
    /// remains, then cuts the newest answer to fit.
    static func capped(_ ordered: [CacheEntry], room: Int) -> [CacheEntry] {
        var total = ordered.reduce(0) { $0 + entryBlock($1).count }
        guard total > room else { return ordered }
        func oldestFirst(_ a: CacheEntry, _ b: CacheEntry) -> Bool {
            a.writtenAt != b.writtenAt ? a.writtenAt < b.writtenAt : a.id > b.id
        }
        var dropped: Set<String> = []
        let notes = ordered.filter { $0.kind != .agentAnswer }.sorted(by: oldestFirst)
        for entry in notes where total > room {
            dropped.insert(entry.id)
            total -= entryBlock(entry).count
        }
        let answers = ordered.filter { $0.kind == .agentAnswer }.sorted(by: oldestFirst)
        for entry in answers.dropLast() where total > room {
            dropped.insert(entry.id)
            total -= entryBlock(entry).count
        }
        var kept = ordered.filter { !dropped.contains($0.id) }
        if total > room, let newest = answers.last, let index = kept.firstIndex(where: { $0.id == newest.id }) {
            kept[index].text = cut(newest.text, by: total - room)
        }
        return kept
    }

    static func cut(_ text: String, by excess: Int) -> String {
        let keep = max(0, text.count - excess - cutMarker.count)
        return String(text.prefix(keep)) + cutMarker
    }

    static let cutMarker = " … [cut to fit]"

    /// About 8,000 tokens at ~4 characters per token.
    public static let maxVoiceCharacters = 30_000

    public static let maxVoiceDiskCharacters = maxVoiceCharacters - diskSection("").count

    static func voiceDisk(_ disk: String, limit: Int = maxVoiceDiskCharacters) -> String {
        guard disk.count > limit else { return disk }
        let head = String(disk.prefix(max(0, limit)))
        if let boundary = head.range(of: "\n\n", options: .backwards) {
            return String(head[head.startIndex..<boundary.lowerBound])
        }
        return head
    }

    private static let recentWorkHeader = "\n# RECENT WORK\n"

    private static func diskSection(_ disk: String) -> String {
        "# PROJECT\n\(disk)\n"
    }

    private static func entryBlock(_ entry: CacheEntry) -> String {
        "\n## [\(entry.id)] source: \(entry.source)\n\(entry.text)\n"
    }

    private static func render(disk: String, cache: ArraySlice<CacheEntry>) -> String {
        var out = diskSection(disk)
        guard !cache.isEmpty else { return out }
        out += recentWorkHeader
        for entry in cache {
            out += entryBlock(entry)
        }
        return out
    }
}

extension WorkingMemory.CacheEntry.Kind {
    static func of(source: String, text: String) -> Self {
        guard source == DispatchMemoryEntry.source else { return .note }
        return text.hasPrefix(inFlightPrefix) ? .note : .agentAnswer
    }

    /// Read from `DispatchMemoryEntry.inFlight` itself so the two cannot drift.
    static let inFlightPrefix: String = {
        let line = DispatchMemoryEntry.inFlight(brief: "", sentAt: Date(timeIntervalSince1970: 0), runID: UUID())
        guard let colon = line.firstIndex(of: ":") else { return line }
        return String(line[...colon])
    }()
}
