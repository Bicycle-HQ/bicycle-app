import Foundation

/// A board. Its dispatch target is chosen at creation and changed only by an explicit board edit, never per dispatch.
public struct Board: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    /// Fixed at creation; the one edit is a board with no project taking the folder the person picks.
    public var cwd: String
    /// Written only by `SessionManager` for an explicit harness change.
    public var target: Target
    public let createdAt: Date

    /// True when the name is Canvas's guess. Anything the person types clears it, and nothing automatic renames again.
    public var autoNamed: Bool

    /// Shared key for `ConversationScope`, the cards and the Stop-event filter. Lowercase, as `--session-id` carries it.
    public var sessionID: String {
        switch target {
        case let .headless(_, pinned): pinned.uuidString.lowercased()
        }
    }

    /// The agent sessions this board's runs made, oldest first. `nil`, never empty, on a board with none.
    public var sessions: [BoardSession]?

    /// Recogniser keywords from Board settings. `nil`, never empty, so older boards encode unchanged.
    public var keywords: [String]?

    /// The person's last turn or typed rename; sidebar sort key. Read `lastActivity`.
    public var updatedAt: Date?

    public var lastActivity: Date { updatedAt ?? createdAt }

    /// The person's agent session this board started from. Kept apart from the continuation, which can move.
    public var resumedSession: ResumedSessionRef?

    /// The folder is where some harnesses file the session.
    public struct ResumedSessionRef: Codable, Sendable, Equatable {
        public let harness: HarnessID
        public let id: String
        public let cwd: String
        /// Set once its whole transcript is in the board's conversation and knowledge base.
        public var imported: Bool?

        public init(harness: HarnessID, id: String, cwd: String) {
            self.harness = harness
            self.id = id
            self.cwd = cwd
        }
    }

    /// An archived board keeps its data and moves to the Archived section.
    public var archivedAt: Date?

    public var isArchived: Bool { archivedAt != nil }

    /// Oldest first, at most `changeRunLimit`.
    public var changeRuns: [BoardChangeRun]?

    public init(id: UUID = UUID(), name: String, cwd: String, target: Target,
                createdAt: Date = Date(), autoNamed: Bool = false, sessions: [BoardSession]? = nil) {
        self.id = id
        self.name = name
        self.cwd = cwd
        self.target = target
        self.createdAt = createdAt
        self.autoNamed = autoNamed
        self.sessions = sessions
    }

    public enum CodingKeys: String, CodingKey {
        case id, name, cwd, target, createdAt, autoNamed, sessions
        case keywords, updatedAt, resumedSession, archivedAt, changeRuns
    }

    /// Read once, from boards saved before `sessions`.
    private enum LegacyKeys: String, CodingKey { case codexThreadID, lookupSessionID, continuations }

    /// Hand-written because older board files lack newer fields. `autoNamed` defaults to `false`: never overwrite a person's name.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        cwd = try c.decode(String.self, forKey: .cwd)
        target = try c.decode(Target.self, forKey: .target)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        autoNamed = try c.decodeIfPresent(Bool.self, forKey: .autoNamed) ?? false
        // Older boards lack the fields below.
        sessions = try c.decodeIfPresent([BoardSession].self, forKey: .sessions)
        if sessions == nil {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            var old = try legacy.decodeIfPresent([String: String].self, forKey: .continuations) ?? [:]
            old[HarnessID.claude.rawValue] = try legacy.decodeIfPresent(String.self, forKey: .lookupSessionID)
            old[HarnessID.codex.rawValue] = try legacy.decodeIfPresent(String.self, forKey: .codexThreadID)
            let migrated = old.sorted { $0.key < $1.key }.map {
                BoardSession(id: $0.value, harness: HarnessID(rawValue: $0.key), at: createdAt)
            }
            sessions = migrated.isEmpty ? nil : migrated
        }
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
        resumedSession = try c.decodeIfPresent(ResumedSessionRef.self, forKey: .resumedSession)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        changeRuns = try c.decodeIfPresent([BoardChangeRun].self, forKey: .changeRuns)
        // Old `workBrief`/`workBriefDeliveries` keys are left undecoded and drop out on the next save.
    }

    /// The session id is pinned before any dispatch: it is the only way to tell Canvas's Stop events from the user's.
    public static func headless(name: String, cwd: String, agent: Agent, autoNamed: Bool = false) -> Board {
        Board(name: name, cwd: cwd, target: .headless(agent: agent, sessionID: UUID()),
              autoNamed: autoNamed)
    }

    /// Encoded as the bare string (`"claude"`, `"codex"`).
    public typealias Agent = HarnessID

    public enum Target: Codable, Sendable, Equatable {
        /// Each dispatch forks the pinned session headlessly.
        case headless(agent: Agent, sessionID: UUID)

        public var lane: Lane {
            switch self {
            case let .headless(agent, sessionID): .headlessFork(agent: agent, sessionID: sessionID)
            }
        }

        private enum CaseKey: String, CodingKey { case headless, attached }
        private enum HeadlessKey: String, CodingKey { case agent, sessionID }
        private enum AttachedKey: String, CodingKey { case sessionID }

        /// Same shape as the synthesized form: `{"headless":{"agent":"claude","sessionID":"…"}}`.
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CaseKey.self)
            switch self {
            case let .headless(agent, sessionID):
                var inner = c.nestedContainer(keyedBy: HeadlessKey.self, forKey: .headless)
                try inner.encode(agent, forKey: .agent)
                try inner.encode(sessionID, forKey: .sessionID)
            }
        }

        /// Old `{"attached":{"sessionID":"…"}}` boards load as headless Claude on that id, or a fresh one if it is not a UUID.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CaseKey.self)
            if c.contains(.headless) {
                let inner = try c.nestedContainer(keyedBy: HeadlessKey.self, forKey: .headless)
                self = .headless(agent: try inner.decode(Agent.self, forKey: .agent),
                                 sessionID: try inner.decode(UUID.self, forKey: .sessionID))
            } else if c.contains(.attached) {
                let inner = try c.nestedContainer(keyedBy: AttachedKey.self, forKey: .attached)
                let old = try inner.decode(String.self, forKey: .sessionID)
                self = .headless(agent: .claude, sessionID: UUID(uuidString: old) ?? UUID())
            } else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "unknown board target"))
            }
        }
    }

    public enum Lane: Sendable, Equatable {
        case headlessFork(agent: Agent, sessionID: UUID)
    }
}

/// One agent session a board's runs made: what it worked on and which islands it produced.
public struct BoardSession: Codable, Sendable, Equatable {
    public let id: String
    public let harness: HarnessID
    /// The work task it served; nil for a session the board started from.
    public var task: UUID?
    public var runs: [UUID]
    public var islands: [String]
    public let startedAt: Date
    public var lastAt: Date
    /// The person's own session the board was made from; the board's work continues it.
    public var origin: Bool?
    /// The folder its runs work in; a session continues only there. Nil for sessions recorded without one.
    public var cwd: String?

    public init(id: String, harness: HarnessID, task: UUID? = nil, runs: [UUID] = [], islands: [String] = [],
                at: Date = Date(), origin: Bool? = nil, cwd: String? = nil) {
        self.origin = origin
        self.cwd = cwd
        self.id = id
        self.harness = harness
        self.task = task
        self.runs = runs
        self.islands = islands
        self.startedAt = at
        self.lastAt = at
    }
}

/// The one session decision.
public enum SessionChoice: Sendable, Equatable {
    case resume(sessionID: String, harness: HarnessID)
    case fork(sessionID: String, harness: HarnessID)
    case fresh
}

extension Board {
    /// The joined task's session continues; work about an island forks the session that produced it; the person's own
    /// request continues the person's session; anything else starts fresh. Same harness only.
    /// A helper job never continues a session of the person's.
    public func choose(taskRuns: [UUID], islandID: String?, harness: HarnessID,
                       personsRequest: Bool = true) -> SessionChoice {
        if personsRequest, !taskRuns.isEmpty,
           let task = sessions?.last(where: { session in
               session.harness == harness && session.runs.contains { taskRuns.contains($0) }
           }) {
            return .resume(sessionID: task.id, harness: harness)
        }
        let origin = sessions?.first { $0.origin == true && $0.harness == harness }
        if let islandID,
           let source = sessions?.last(where: { $0.harness == harness && $0.islands.contains(islandID) }),
           source.id != origin?.id {
            return .fork(sessionID: source.id, harness: harness)
        }
        guard personsRequest else { return .fresh }
        return origin.map { .resume(sessionID: $0.id, harness: harness) } ?? .fresh
    }

    public func session(ofRun runID: UUID) -> BoardSession? {
        sessions?.last { $0.runs.contains(runID) }
    }

    public func hasSession(_ id: String) -> Bool {
        sessions?.contains { $0.id.lowercased() == id.lowercased() } ?? false
    }

    /// True when this changed the list.
    @discardableResult
    public mutating func recordSession(_ id: String, harness: HarnessID, task: UUID?, run: UUID?,
                                       islands: [String] = [], at: Date = Date(), origin: Bool? = nil,
                                       cwd: String? = nil) -> Bool {
        var list = sessions ?? []
        var entry = list.first { $0.id == id }
            ?? BoardSession(id: id, harness: harness, task: task, at: at, origin: origin, cwd: cwd)
        let before = entry
        if let run, !entry.runs.contains(run) { entry.runs.append(run) }
        for island in islands where !entry.islands.contains(island) { entry.islands.append(island) }
        entry.task = entry.task ?? task
        entry.cwd = entry.cwd ?? cwd
        guard entry != before || !list.contains(where: { $0.id == id }) else { return false }
        entry.lastAt = at
        list.removeAll { $0.id == id }
        list.append(entry)
        sessions = list
        return true
    }

    /// The island a run's answer landed in belongs to the run's session.
    @discardableResult
    public mutating func recordIsland(_ islandID: String, run: UUID, at: Date = Date()) -> Bool {
        guard let session = session(ofRun: run) else { return false }
        return recordSession(session.id, harness: session.harness, task: session.task, run: run,
                             islands: [islandID], at: at)
    }
}
