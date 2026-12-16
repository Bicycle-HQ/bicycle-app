import Foundation

// Messages between the web UI and the Swift core. Envelope: {"v": 1, "type": "<case>", "body": {...}}.
// TypeScript mirrors these by hand in `packages/core-protocol`; both test against `Tests/Fixtures/core-protocol/`.
// An unknown `type`, or a newer `v`, decodes to `.unknown`; missing `v` reads as 1.

public enum CoreProtocol {
    public static let version = 1

    /// Missing `v` reads as 1; a newer one is traced and read as `.unknown`.
    static func readable(_ v: Int?, type: String) -> Bool {
        let v = v ?? 1
        guard v > version else { return true }
        Trace.line("core-protocol: \(type) is v\(v), newer than this reader's v\(version); skipped")
        return false
    }

    /// Sorted keys; dates as milliseconds since 1970, which is what a JavaScript `Date` is made from.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

// MARK: - JSONValue

/// Any JSON the core passes through without reading.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let value = try? c.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? c.decode(Double.self) {
            self = .number(value)
        } else if let value = try? c.decode(String.self) {
            self = .string(value)
        } else if let value = try? c.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case let .bool(value): try c.encode(value)
        case let .number(value): try c.encode(value)
        case let .string(value): try c.encode(value)
        case let .array(value): try c.encode(value)
        case let .object(value): try c.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Bodies

/// The UI owns the settings schema; the core reads the keys it knows, so a new setting needs no protocol change.
public struct CoreSettings: Codable, Equatable, Sendable {
    public var values: [String: JSONValue]

    public init(_ values: [String: JSONValue] = [:]) { self.values = values }

    public init(from decoder: any Decoder) throws {
        values = try decoder.singleValueContainer().decode([String: JSONValue].self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }
}

/// This device, for board claims (one device per board at a time): a random per-install id and a short label.
public struct BoardDevice: Codable, Equatable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum AgentRunState: String, Codable, Equatable, Sendable {
    case queued, running, done, failed, cancelled
}

public enum BoardSyncState: String, Codable, Equatable, Sendable {
    case editing
    /// Read-only here until the person takes over (`CoreEvent.takeOverBoard`).
    case heldElsewhere
    /// Over the cloud's size limit: not synced again this session.
    case tooLarge
    /// The next save tries again.
    case uploadFailed
}

/// Sent once, before anything else.
public struct StartConfig: Codable, Equatable, Sendable {
    public var userID: String?
    public var settings: CoreSettings
    public var skillPacks: [String]
    /// Skill pack files as UTF-8 text keyed by path relative to the packs root. Omitted from JSON when empty.
    public var skillFiles: [String: String]
    /// The OpenUI system prompt generated by `web/openui-island`. `nil`: the author has the house rules alone.
    public var openUIPrompt: String?
    public var capabilities: CapabilityFlags
    /// `nil`: writes carry no device, so they are refused while another device holds the board.
    public var device: BoardDevice?

    public init(userID: String? = nil, settings: CoreSettings = CoreSettings(), skillPacks: [String] = [],
                skillFiles: [String: String] = [:], openUIPrompt: String? = nil,
                capabilities: CapabilityFlags = .webV1, device: BoardDevice? = nil) {
        self.userID = userID
        self.settings = settings
        self.skillPacks = skillPacks
        self.skillFiles = skillFiles
        self.openUIPrompt = openUIPrompt
        self.capabilities = capabilities
        self.device = device
    }

    private enum CodingKeys: String, CodingKey {
        case userID, settings, skillPacks, skillFiles, openUIPrompt, capabilities, device
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userID = try c.decodeIfPresent(String.self, forKey: .userID)
        // Lenient like the TypeScript reader: a missing key is its default.
        settings = try c.decodeIfPresent(CoreSettings.self, forKey: .settings) ?? CoreSettings()
        skillPacks = try c.decodeIfPresent([String].self, forKey: .skillPacks) ?? []
        skillFiles = try c.decodeIfPresent([String: String].self, forKey: .skillFiles) ?? [:]
        openUIPrompt = try c.decodeIfPresent(String.self, forKey: .openUIPrompt).flatMap { $0.isEmpty ? nil : $0 }
        capabilities = try c.decodeIfPresent(CapabilityFlags.self, forKey: .capabilities) ?? CapabilityFlags()
        device = try c.decodeIfPresent(BoardDevice.self, forKey: .device)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(userID, forKey: .userID)
        try c.encode(settings, forKey: .settings)
        try c.encode(skillPacks, forKey: .skillPacks)
        if !skillFiles.isEmpty { try c.encode(skillFiles, forKey: .skillFiles) }
        if let openUIPrompt, !openUIPrompt.isEmpty { try c.encode(openUIPrompt, forKey: .openUIPrompt) }
        try c.encode(capabilities, forKey: .capabilities)
        try c.encodeIfPresent(device, forKey: .device)
    }

    /// Packs named in `skillPacks` plus the shared `_layers` and `_research`, as `PresentationSkillRegistry.load(packs:)` takes them.
    public var skillPackFiles: [String: Data] {
        let on = Set(skillPacks)
        var files: [String: Data] = [:]
        for (path, text) in skillFiles {
            guard let folder = path.split(separator: "/").first.map(String.init) else { continue }
            guard on.contains(folder) || folder.hasPrefix("_") else { continue }
            files[path] = Data(text.utf8)
        }
        return files
    }
}

public struct CoreRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Geometry is `Double` on both hosts, so nothing is rounded.
    public init(_ rect: BoardRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }

    public var boardRect: BoardRect { BoardRect(x: x, y: y, width: width, height: height) }
}

public struct CoreSize: Codable, Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// One flat shape for every kind because the TypeScript side builds these from pointer events.
public struct BoardEventDTO: Codable, Equatable, Sendable {
    /// Not a closed enum, so a newer UI's kind reaches an older core as an ignored kind, not a decode failure.
    public struct Kind: RawRepresentable, Hashable, Codable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let select = Kind(rawValue: "select")
        public static let move = Kind(rawValue: "move")
        public static let resize = Kind(rawValue: "resize")
        public static let close = Kind(rawValue: "close")
        public static let minimize = Kind(rawValue: "minimize")
        public static let markup = Kind(rawValue: "markup")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(rawValue)
        }
    }

    public var kind: Kind
    public var boardID: UUID
    /// The new selection for `select`; one island for the rest.
    public var islandIDs: [String]
    /// For `move` and `resize`.
    public var frame: CoreRect?
    public var minimized: Bool?
    /// For `markup`, as the page sent it.
    public var markup: JSONValue?

    public init(kind: Kind, boardID: UUID, islandIDs: [String] = [], frame: CoreRect? = nil,
                minimized: Bool? = nil, markup: JSONValue? = nil) {
        self.kind = kind
        self.boardID = boardID
        self.islandIDs = islandIDs
        self.frame = frame
        self.minimized = minimized
        self.markup = markup
    }
}

public enum HostResult: Equatable, Sendable {
    case ok(JSONValue)
    case error(String)
}

/// A diff to one board's islands for the UI's mirror; the document stays in Swift.
public enum BoardCommand: Equatable, Sendable {
    /// The UI places the island at `frame` and never computes layout.
    case mintIsland(boardID: UUID, islandID: String, type: String, title: String, document: IslandDocument?,
                    parentIslandID: String?, size: CoreSize?, frame: CoreRect?)
    /// `title` nil keeps the current title.
    case updateDocument(boardID: UUID, islandID: String, title: String?, document: IslandDocument)
    case removeIsland(boardID: UUID, islandID: String)
    case setMinimized(boardID: UUID, islandID: String, minimized: Bool)
    case setFrame(boardID: UUID, islandID: String, frame: CoreRect)
    case addEdge(boardID: UUID, from: String, to: String, label: String)
    /// The edge between the two islands was removed.
    case removeEdge(boardID: UUID, from: String, to: String)
    /// `IslandOutbound` JSON for one island page; held in the core until the page posts `ready`, then flushed in order.
    case islandMessage(boardID: UUID, islandID: String, message: JSONValue)
    case show(boardID: UUID, address: Address, takeCamera: Bool)
    case unknown(op: String)
}

/// The same `DrawOperation`s the Mac's whiteboard runs.
public struct WhiteboardCommand: Codable, Equatable, Sendable {
    public var boardID: UUID
    public var operations: [DrawOperation]
    /// Post-layout frame by element id for everything this batch touched; the UI never lays out. `nil` when nothing moved.
    public var frames: [String: CoreRect]?

    public init(boardID: UUID, operations: [DrawOperation], frames: [String: CoreRect]? = nil) {
        self.boardID = boardID
        self.operations = operations
        self.frames = frames?.isEmpty == true ? nil : frames
    }
}

// MARK: - Boards and history

public struct BoardListing: Codable, Equatable, Sendable {
    public var boardID: UUID
    /// `""` until the core or the person names it.
    public var title: String
    /// ISO-8601.
    public var updatedAt: String
    /// Excludes the islands every board has (sketch, activity feed).
    public var islandCount: Int
    /// The board's folder on a host that has folders (the Mac); nil for none.
    public var folder: String?
    /// Set while anyone with the link `/b/<publicSlug>` may view it.
    public var publicSlug: String?

    public init(boardID: UUID, title: String, updatedAt: String, islandCount: Int, folder: String? = nil,
                publicSlug: String? = nil) {
        self.boardID = boardID
        self.title = title
        self.updatedAt = updatedAt
        self.islandCount = islandCount
        self.folder = folder
        self.publicSlug = publicSlug
    }
}

/// One folder of the board list, in the host's order; `folder` `""` is "No folder".
public struct BoardSection: Codable, Equatable, Sendable {
    public var folder: String
    public var name: String
    public var boardIDs: [UUID]

    public init(folder: String, name: String, boardIDs: [UUID]) {
        self.folder = folder
        self.name = name
        self.boardIDs = boardIDs
    }
}

public struct HistoryTurn: Codable, Equatable, Sendable {
    public var role: String
    public var text: String

    public init(role: String, text: String) {
        self.role = role
        self.text = text
    }

    public static let user = "user"
    public static let assistant = "assistant"
}

// MARK: - CoreEvent (UI → core)

/// Flux turn event names from `/v1/audio/transcription/ws`, first letter lowered. An `Update` carries none.
public enum TranscriptEvent: String, Codable, Sendable, CaseIterable {
    case startOfTurn
    case eagerEndOfTurn
    case turnResumed
    case endOfTurn
}

public enum CoreEvent: Equatable, Sendable {
    case start(StartConfig)
    case userText(text: String, boardID: UUID)
    /// `kind` is "link" (one http(s) line), "text" or "image"; `text` is the link, text or image address.
    case paste(boardID: UUID, kind: String, text: String)
    /// A pull request the host read from the person's GitHub session, for `boardID`.
    case pullRequest(boardID: UUID, pr: SuppliedPullRequest)
    /// A partial replaces the last partial; `turnEnd` closes the turn.
    case transcript(partial: String?, final: String?, turnEnd: Bool, event: TranscriptEvent? = nil,
                    turnIndex: Int? = nil)
    /// The page opened a transcription socket; Flux numbers each socket's turns from 0.
    case transcriptConnected
    /// From the page's VAD. `level` is 0…1. Evidence for barge-in, never a barge-in on its own.
    case voiceActivity(speaking: Bool, level: Double? = nil)
    /// `boardID` defaults to the last typed board. Answered by `listen`.
    case voiceToggle(on: Bool, boardID: UUID? = nil)
    case speechStarted(id: String)
    /// Played out or cut, with what was heard.
    case speechEnded(id: String, heard: Heard)
    /// An island page's own JSON (`IslandInbound`). Send `boardID`: islands on two boards can share an id.
    case islandAction(islandID: String, action: JSONValue, boardID: UUID? = nil)
    case boardEvent(BoardEventDTO)
    case settingsChanged(CoreSettings)
    /// Answered by `boards`.
    case listBoards
    /// Replays its islands as `board` commands, then sends `boardOpened`.
    case openBoard(boardID: UUID)
    /// Answered by `boardOpened` with a new id.
    case newBoard
    /// Answered by `boards`.
    case renameBoard(boardID: UUID, title: String)
    /// Answered by `boards`.
    case deleteBoard(boardID: UUID)
    /// Claim the board, open the cloud's copy. Answered by `boardSync` (and `boardOpened` if the copy changed).
    case takeOverBoard(boardID: UUID)
    /// Opens the person's copy of a shared board, or else a read-only preview. Answered by `boardOpened` or a `notice`.
    case openPublicBoard(slug: String)
    /// Answered by `boards`, which carries the board's `publicSlug`.
    case setBoardPublic(boardID: UUID, public: Bool)
    /// A remote device on this host holds the board (`holder` is its id); `nil` gives it back to this host.
    case holdBoard(boardID: UUID, holder: String?)
    case hostReply(callID: Int, result: HostResult)
    case hostChunk(streamID: Int, data: String)
    case hostEnd(streamID: Int, error: String?)
    case unknown(type: String)

    public var type: String {
        switch self {
        case .start: "start"
        case .userText: "userText"
        case .paste: "paste"
        case .pullRequest: "pullRequest"
        case .transcript: "transcript"
        case .transcriptConnected: "transcriptConnected"
        case .voiceActivity: "voiceActivity"
        case .voiceToggle: "voiceToggle"
        case .speechStarted: "speechStarted"
        case .speechEnded: "speechEnded"
        case .islandAction: "islandAction"
        case .boardEvent: "boardEvent"
        case .settingsChanged: "settingsChanged"
        case .listBoards: "listBoards"
        case .openBoard: "openBoard"
        case .newBoard: "newBoard"
        case .renameBoard: "renameBoard"
        case .deleteBoard: "deleteBoard"
        case .takeOverBoard: "takeOverBoard"
        case .openPublicBoard: "openPublicBoard"
        case .setBoardPublic: "setBoardPublic"
        case .holdBoard: "holdBoard"
        case .hostReply: "hostReply"
        case .hostChunk: "hostChunk"
        case .hostEnd: "hostEnd"
        case let .unknown(type): type
        }
    }
}

extension CoreEvent: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        let type: String = try c.req("type")
        guard CoreProtocol.readable(try c.opt("v"), type: type) else {
            self = .unknown(type: type)
            return
        }
        func body() throws -> KeyedDecodingContainer<WireKey> {
            try c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
        }
        switch type {
        case "start":
            self = .start(try c.req("body"))
        case "userText":
            let b = try body()
            self = .userText(text: try b.req("text"), boardID: try b.req("boardID"))
        case "paste":
            let b = try body()
            self = .paste(boardID: try b.req("boardID"), kind: try b.req("kind"), text: try b.req("text"))
        case "pullRequest":
            let b = try body()
            self = .pullRequest(boardID: try b.req("boardID"), pr: try b.req("pr"))
        case "transcript":
            let b = try body()
            // Unknown event names read as an Update.
            let event = (try b.opt("event", as: String.self)).flatMap(TranscriptEvent.init(rawValue:))
            self = .transcript(partial: try b.opt("partial"), final: try b.opt("final"), turnEnd: try b.or("turnEnd", false),
                               event: event, turnIndex: try b.opt("turnIndex"))
        case "transcriptConnected":
            self = .transcriptConnected
        case "voiceActivity":
            let b = try body()
            self = .voiceActivity(speaking: try b.req("speaking"), level: try b.opt("level"))
        case "voiceToggle":
            let b = try body()
            self = .voiceToggle(on: try b.req("on"), boardID: try b.opt("boardID"))
        case "speechStarted":
            self = .speechStarted(id: try body().req("id"))
        case "speechEnded":
            let b = try body()
            self = .speechEnded(id: try b.req("id"), heard: try b.req("heard"))
        case "islandAction":
            let b = try body()
            self = .islandAction(islandID: try b.req("islandID"), action: try b.or("action", JSONValue.null),
                                 boardID: try b.opt("boardID"))
        case "boardEvent":
            self = .boardEvent(try c.req("body"))
        case "settingsChanged":
            self = .settingsChanged(try c.req("body"))
        case "listBoards":
            self = .listBoards
        case "openBoard":
            self = .openBoard(boardID: try body().req("boardID"))
        case "newBoard":
            self = .newBoard
        case "renameBoard":
            let b = try body()
            self = .renameBoard(boardID: try b.req("boardID"), title: try b.or("title", ""))
        case "deleteBoard":
            self = .deleteBoard(boardID: try body().req("boardID"))
        case "takeOverBoard":
            self = .takeOverBoard(boardID: try body().req("boardID"))
        case "openPublicBoard":
            self = .openPublicBoard(slug: try body().req("slug"))
        case "setBoardPublic":
            let b = try body()
            self = .setBoardPublic(boardID: try b.req("boardID"), public: try b.req("public"))
        case "holdBoard":
            let b = try body()
            self = .holdBoard(boardID: try b.req("boardID"), holder: try b.opt("holder"))
        case "hostReply":
            let b = try body()
            let result: HostResult = b.contains("error")
                ? .error(try b.req("error")) : .ok(try b.or("ok", JSONValue.null))
            self = .hostReply(callID: try b.req("callID"), result: result)
        case "hostChunk":
            let b = try body()
            self = .hostChunk(streamID: try b.req("streamID"), data: try b.req("data"))
        case "hostEnd":
            let b = try body()
            self = .hostEnd(streamID: try b.req("streamID"), error: try b.opt("error"))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try c.put(CoreProtocol.version, "v")
        try c.put(type, "type")
        switch self {
        case let .start(config):
            try c.put(config, "body")
        case let .userText(text, boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(text, "text"); try b.put(boardID, "boardID")
        case let .paste(boardID, kind, text):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(kind, "kind"); try b.put(text, "text")
        case let .pullRequest(boardID, pr):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(pr, "pr")
        case let .transcript(partial, final, turnEnd, event, turnIndex):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.putIf(partial, "partial"); try b.putIf(final, "final"); try b.put(turnEnd, "turnEnd")
            try b.putIf(event?.rawValue, "event"); try b.putIf(turnIndex, "turnIndex")
        case let .voiceActivity(speaking, level):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(speaking, "speaking"); try b.putIf(level, "level")
        case let .voiceToggle(on, boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(on, "on"); try b.putIf(boardID, "boardID")
        case let .speechStarted(id):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(id, "id")
        case let .speechEnded(id, heard):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(id, "id"); try b.put(heard, "heard")
        case let .islandAction(islandID, action, boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(islandID, "islandID"); try b.put(action, "action"); try b.putIf(boardID, "boardID")
        case let .boardEvent(event):
            try c.put(event, "body")
        case let .settingsChanged(settings):
            try c.put(settings, "body")
        case .listBoards, .newBoard:
            _ = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
        case let .openBoard(boardID), let .deleteBoard(boardID), let .takeOverBoard(boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID")
        case let .holdBoard(boardID, holder):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.putIf(holder, "holder")
        case let .openPublicBoard(slug):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(slug, "slug")
        case let .setBoardPublic(boardID, isPublic):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(isPublic, "public")
        case let .renameBoard(boardID, title):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(title, "title")
        case let .hostReply(callID, result):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(callID, "callID")
            switch result {
            case let .ok(payload): try b.put(payload, "ok")
            case let .error(message): try b.put(message, "error")
            }
        case let .hostChunk(streamID, data):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(streamID, "streamID"); try b.put(data, "data")
        case let .hostEnd(streamID, error):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(streamID, "streamID"); try b.putIf(error, "error")
        case .transcriptConnected:
            _ = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
        case .unknown:
            _ = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
        }
    }
}

// MARK: - CoreCommand (core → UI)

public enum CoreCommand: Equatable, Sendable {
    case board(BoardCommand)
    case whiteboard(WhiteboardCommand)
    /// Answer with `speechStarted` and `speechEnded` for `id`. `kind` is the `SpeechKind` raw name; `owner` is for `cancelSpeech`.
    /// `boardID`: the voice session's board, whose holder plays it; `nil` before any board.
    case speak(id: String, text: String, kind: String, owner: String, boardID: UUID? = nil)
    /// Stops only `owner`'s speech, queued or playing.
    case cancelSpeech(owner: String, boardID: UUID? = nil)
    /// The page streams the mic to the transcriber only while listening.
    case listen(on: Bool, boardID: UUID? = nil)
    case caption(String)
    case turnState(ConversationState)
    /// Answered by `CoreEvent.hostReply`.
    case hostCall(callID: Int, op: String, payload: JSONValue)
    /// Answered by `hostChunk`s and a `hostEnd`.
    case hostStream(streamID: Int, op: String, payload: JSONValue)
    case trace([String])
    case analytics(event: String, props: JSONValue)
    /// Newest first. Answers `listBoards`, `renameBoard`, `deleteBoard`; resent when the core names a board.
    /// `sections`: the list grouped by folder, on a host with folders.
    case boards([BoardListing], sections: [BoardSection]? = nil)
    /// Sent after the board's islands are replayed. History is oldest first. `preview`: the slug of a
    /// shared board shown read-only, copied into the account on the first question; `sharedBy`: who shared it.
    case boardOpened(boardID: UUID, title: String, history: [HistoryTurn], preview: String? = nil, sharedBy: String? = nil)
    /// A line the page shows the person, such as why a shared board did not open.
    case notice(String)
    /// Defaults merged with the person's; sent after `start` and every `settingsChanged`.
    case settings(CoreSettings)
    /// `holder` names the other device when `state` is `heldElsewhere`.
    case boardSync(boardID: UUID, state: BoardSyncState, holder: String? = nil)
    /// Visual work still pending for the newest input; `text` nil clears it. Outlives the spoken reply.
    case generationStatus(boardID: UUID, text: String?)
    /// A background run's transition; `step` names the tool a running agent just used, or a failure's reason.
    case agentProgress(boardID: UUID, runID: UUID, state: AgentRunState, step: String? = nil)
    /// A `type` this UI does not know.
    case unknown(type: String)

    public var type: String {
        switch self {
        case .board: "board"
        case .whiteboard: "whiteboard"
        case .speak: "speak"
        case .cancelSpeech: "cancelSpeech"
        case .listen: "listen"
        case .caption: "caption"
        case .turnState: "turnState"
        case .hostCall: "hostCall"
        case .hostStream: "hostStream"
        case .trace: "trace"
        case .analytics: "analytics"
        case .boards: "boards"
        case .boardOpened: "boardOpened"
        case .notice: "notice"
        case .settings: "settings"
        case .boardSync: "boardSync"
        case .generationStatus: "generationStatus"
        case .agentProgress: "agentProgress"
        case let .unknown(type): type
        }
    }
}

extension CoreCommand: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        let type: String = try c.req("type")
        guard CoreProtocol.readable(try c.opt("v"), type: type) else {
            self = .unknown(type: type)
            return
        }
        func body() throws -> KeyedDecodingContainer<WireKey> {
            try c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
        }
        switch type {
        case "board":
            self = .board(try c.req("body"))
        case "whiteboard":
            self = .whiteboard(try c.req("body"))
        case "speak":
            let b = try body()
            self = .speak(id: try b.req("id"), text: try b.req("text"), kind: try b.req("kind"), owner: try b.req("owner"),
                          boardID: try b.opt("boardID"))
        case "cancelSpeech":
            let b = try body()
            self = .cancelSpeech(owner: try b.req("owner"), boardID: try b.opt("boardID"))
        case "listen":
            let b = try body()
            self = .listen(on: try b.req("on"), boardID: try b.opt("boardID"))
        case "caption":
            self = .caption(try body().req("text"))
        case "turnState":
            self = .turnState(try c.req("body"))
        case "hostCall":
            let b = try body()
            self = .hostCall(callID: try b.req("callID"), op: try b.req("op"), payload: try b.or("payload", JSONValue.null))
        case "hostStream":
            let b = try body()
            self = .hostStream(streamID: try b.req("streamID"), op: try b.req("op"),
                               payload: try b.or("payload", JSONValue.null))
        case "trace":
            self = .trace(try body().req("lines"))
        case "analytics":
            let b = try body()
            self = .analytics(event: try b.req("event"), props: try b.or("props", JSONValue.null))
        case "boards":
            let b = try body()
            self = .boards(try b.or("boards", []), sections: try b.opt("sections"))
        case "boardOpened":
            let b = try body()
            self = .boardOpened(boardID: try b.req("boardID"), title: try b.or("title", ""),
                                history: try b.or("history", []), preview: try b.opt("preview"),
                                sharedBy: try b.opt("sharedBy"))
        case "notice":
            self = .notice(try body().req("text"))
        case "settings":
            self = .settings(try body().or("values", CoreSettings()))
        case "boardSync":
            let b = try body()
            // Unknown states read as editing.
            let state = (try b.opt("state", as: String.self)).flatMap(BoardSyncState.init(rawValue:)) ?? .editing
            self = .boardSync(boardID: try b.req("boardID"), state: state, holder: try b.opt("holder"))
        case "generationStatus":
            let b = try body()
            self = .generationStatus(boardID: try b.req("boardID"), text: try b.opt("text"))
        case "agentProgress":
            let b = try body()
            let state = (try b.opt("state", as: String.self)).flatMap(AgentRunState.init(rawValue:)) ?? .running
            self = .agentProgress(boardID: try b.req("boardID"), runID: try b.req("runID"), state: state,
                                  step: try b.opt("step"))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try c.put(CoreProtocol.version, "v")
        try c.put(type, "type")
        switch self {
        case let .board(command):
            try c.put(command, "body")
        case let .whiteboard(command):
            try c.put(command, "body")
        case let .speak(id, text, kind, owner, boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(id, "id"); try b.put(text, "text"); try b.put(kind, "kind"); try b.put(owner, "owner")
            try b.putIf(boardID, "boardID")
        case let .cancelSpeech(owner, boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(owner, "owner"); try b.putIf(boardID, "boardID")
        case let .listen(on, boardID):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(on, "on"); try b.putIf(boardID, "boardID")
        case let .caption(text):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(text, "text")
        case let .turnState(state):
            try c.put(state, "body")
        case let .hostCall(callID, op, payload):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(callID, "callID"); try b.put(op, "op"); try b.put(payload, "payload")
        case let .hostStream(streamID, op, payload):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(streamID, "streamID"); try b.put(op, "op"); try b.put(payload, "payload")
        case let .trace(lines):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(lines, "lines")
        case let .analytics(event, props):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(event, "event"); try b.put(props, "props")
        case let .boards(boards, sections):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boards, "boards"); try b.putIf(sections, "sections")
        case let .boardOpened(boardID, title, history, preview, sharedBy):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(title, "title"); try b.put(history, "history")
            try b.putIf(preview, "preview"); try b.putIf(sharedBy, "sharedBy")
        case let .notice(text):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(text, "text")
        case let .settings(values):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(values, "values")
        case let .boardSync(boardID, state, holder):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(state.rawValue, "state"); try b.putIf(holder, "holder")
        case let .generationStatus(boardID, text):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.putIf(text, "text")
        case let .agentProgress(boardID, runID, state, step):
            var b = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
            try b.put(boardID, "boardID"); try b.put(runID, "runID"); try b.put(state.rawValue, "state")
            try b.putIf(step, "step")
        case .unknown:
            _ = c.nestedContainer(keyedBy: WireKey.self, forKey: "body")
        }
    }
}

extension BoardCommand: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        let op: String = try c.req("op")
        switch op {
        case "mintIsland":
            self = .mintIsland(boardID: try c.req("boardID"), islandID: try c.req("islandID"), type: try c.req("type"),
                               title: try c.req("title"), document: try c.opt("document"),
                               parentIslandID: try c.opt("parentIslandID"), size: try c.opt("size"),
                               frame: try c.opt("frame"))
        case "updateDocument":
            self = .updateDocument(boardID: try c.req("boardID"), islandID: try c.req("islandID"),
                                   title: try c.opt("title"), document: try c.req("document"))
        case "removeIsland":
            self = .removeIsland(boardID: try c.req("boardID"), islandID: try c.req("islandID"))
        case "setMinimized":
            self = .setMinimized(boardID: try c.req("boardID"), islandID: try c.req("islandID"),
                                 minimized: try c.req("minimized"))
        case "setFrame":
            self = .setFrame(boardID: try c.req("boardID"), islandID: try c.req("islandID"), frame: try c.req("frame"))
        case "addEdge":
            self = .addEdge(boardID: try c.req("boardID"), from: try c.req("from"), to: try c.req("to"),
                            label: try c.or("label", ""))
        case "removeEdge":
            self = .removeEdge(boardID: try c.req("boardID"), from: try c.req("from"), to: try c.req("to"))
        case "islandMessage":
            self = .islandMessage(boardID: try c.req("boardID"), islandID: try c.req("islandID"),
                                  message: try c.or("message", JSONValue.null))
        case "show":
            self = .show(boardID: try c.req("boardID"), address: try c.req("address"),
                         takeCamera: try c.or("takeCamera", false))
        default:
            self = .unknown(op: op)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case let .mintIsland(boardID, islandID, type, title, document, parentIslandID, size, frame):
            try c.put("mintIsland", "op"); try c.put(boardID, "boardID"); try c.put(islandID, "islandID")
            try c.put(type, "type"); try c.put(title, "title"); try c.putIf(document, "document")
            try c.putIf(parentIslandID, "parentIslandID"); try c.putIf(size, "size"); try c.putIf(frame, "frame")
        case let .updateDocument(boardID, islandID, title, document):
            try c.put("updateDocument", "op"); try c.put(boardID, "boardID"); try c.put(islandID, "islandID")
            try c.putIf(title, "title"); try c.put(document, "document")
        case let .removeIsland(boardID, islandID):
            try c.put("removeIsland", "op"); try c.put(boardID, "boardID"); try c.put(islandID, "islandID")
        case let .setMinimized(boardID, islandID, minimized):
            try c.put("setMinimized", "op"); try c.put(boardID, "boardID"); try c.put(islandID, "islandID")
            try c.put(minimized, "minimized")
        case let .setFrame(boardID, islandID, frame):
            try c.put("setFrame", "op"); try c.put(boardID, "boardID"); try c.put(islandID, "islandID")
            try c.put(frame, "frame")
        case let .addEdge(boardID, from, to, label):
            try c.put("addEdge", "op"); try c.put(boardID, "boardID"); try c.put(from, "from"); try c.put(to, "to")
            try c.put(label, "label")
        case let .removeEdge(boardID, from, to):
            try c.put("removeEdge", "op"); try c.put(boardID, "boardID"); try c.put(from, "from"); try c.put(to, "to")
        case let .islandMessage(boardID, islandID, message):
            try c.put("islandMessage", "op"); try c.put(boardID, "boardID"); try c.put(islandID, "islandID")
            try c.put(message, "message")
        case let .show(boardID, address, takeCamera):
            try c.put("show", "op"); try c.put(boardID, "boardID"); try c.put(address, "address")
            try c.put(takeCamera, "takeCamera")
        case let .unknown(op):
            try c.put(op, "op")
        }
    }
}

// MARK: - Existing Base types on the wire

// The web carries the Mac's own `Heard` and `ConversationState` values, not look-alike DTOs.

extension Heard: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        chunks = try c.or("chunks", [])
        isEstimate = try c.or("isEstimate", false)
        playedSeconds = try c.opt("playedSeconds")
        // Re-derived so a sender cannot make the two disagree.
        text = chunks.map(\.playedText).filter { !$0.isEmpty }.joined(separator: " ")
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try c.put(chunks, "chunks"); try c.put(isEstimate, "isEstimate"); try c.putIf(playedSeconds, "playedSeconds")
        try c.put(text, "text")
    }
}

extension Heard.Chunk: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        self.init(text: try c.req("text"), playback: try c.req("playback"), playedText: try c.or("playedText", ""))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        try c.put(text, "text"); try c.put(playback, "playback"); try c.put(playedText, "playedText")
    }
}

extension Heard.Chunk.Playback: Codable {
    public init(from decoder: any Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "complete": self = .complete
        case "cut": self = .cut
        // Anything else never reached the player as far as the core can tell.
        default: self = .notPlayed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .complete: try c.encode("complete")
        case .cut: try c.encode("cut")
        case .notPlayed: try c.encode("notPlayed")
        }
    }
}

extension ConversationState: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        switch try c.req("state", as: String.self) {
        case "listening": self = .listening
        case "hearing": self = .hearing(try c.or("text", ""))
        case "thinking": self = .thinking
        case "speaking": self = .speaking
        case "confirming":
            self = .confirming(ConfirmationPrompt(brief: try c.req("brief"), understood: try c.or("understood", "")))
        default: self = .off
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case .off: try c.put("off", "state")
        case .listening: try c.put("listening", "state")
        case let .hearing(text): try c.put("hearing", "state"); try c.put(text, "text")
        case .thinking: try c.put("thinking", "state")
        case .speaking: try c.put("speaking", "state")
        case let .confirming(prompt):
            try c.put("confirming", "state"); try c.put(prompt.brief, "brief"); try c.put(prompt.understood, "understood")
        }
    }
}
