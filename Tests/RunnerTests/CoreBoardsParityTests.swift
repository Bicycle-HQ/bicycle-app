import Foundation
import Synchronization
import Testing
import Base
import RuntimeCore
import AssemblyCore

/// Phase 7: boards that persist, conversation history and resume, settings and cloud board sync, in the
/// shared engine. Runs on the Mac and, symlinked into PortableTests, under wasmtime.
@Suite("Core parity: boards, history and settings", .serialized)
@MainActor
struct CoreBoardsParityTests {
    typealias P = CoreParityTests

    static let boardA = UUID(uuidString: "7A000000-0000-4000-8000-0000000000A1")!
    static let boardB = UUID(uuidString: "7B000000-0000-4000-8000-0000000000B2")!
    static let remoteBoard = UUID(uuidString: "7C000000-0000-4000-8000-0000000000C3")!
    /// Ten words: worth naming the board after (`BoardNaming`).
    static let question = "How does a heap keep its smallest item on top?"
    static let followUp = "And how do you add an item?"
    nonisolated static let boardName = "Heap basics"
    /// How long a test waits for an exchange: under wasmtime, beside the other suites, timers fire many
    /// seconds late (as `CoreVoiceParityTests` found); on the Mac each wait ends in milliseconds.
    static let exchange: Double = 600
    /// `CoreParityTests.reply`, readable off the main actor.
    nonisolated static let reply = "A heap is a tree where every parent is smaller than its children, so the smallest item is always on top."

    /// The router's answers as the parity suite gives them; the namer's call answered with `boardName`; every
    /// other call with the reply.
    final class BoardModels: ModelCalling, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [ModelCall] = []
        let route: String
        init(route: String) { self.route = route }
        var calls: [ModelCall] { lock.withLock { _calls } }
        var replyCalls: [ModelCall] {
            calls.filter { !P.CannedModels.isRouterCall($0) && !P.CannedModels.isNamerCall($0) }
        }
        var namerCalls: [ModelCall] { calls.filter(P.CannedModels.isNamerCall) }
        func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
            lock.withLock { _calls.append(call) }
            if P.CannedModels.isRouterCall(call) { return .success(ModelReply(text: route, stopReason: "stop")) }
            if P.CannedModels.isNamerCall(call) {
                return .success(ModelReply(text: #"{"name": "\#(CoreBoardsParityTests.boardName)"}"#, stopReason: "stop"))
            }
            return .success(ModelReply(text: CoreBoardsParityTests.reply, stopReason: "stop"))
        }
    }

    static func body(_ call: ModelCall?) -> String {
        call.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
    }

    static func engine(models: any ModelCalling, http: any HTTPClient = P.NoNetwork(), blobs: any BlobStore,
                       flags: CapabilityFlags = .webV1) -> BicycleEngine {
        #if !os(WASI)
        if ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" { Trace.install(StderrTracer()) }
        #endif
        let engine = CoreAssembler.make(capabilities: CapabilitySet(models: models, http: http, blobs: blobs,
                                                                    sessions: NoSessions(), hostFlags: flags))
        // Saves come quickly in a test; the debounce itself is not what is checked.
        engine.boards.debounce = .milliseconds(20)
        // The shared registry is not touched by these tests.
        engine.skillPackLoader = { _ in }
        return engine
    }

    static func turnOver(_ received: [CoreCommand]) -> Bool {
        guard received.contains(where: { if case .caption = $0 { true } else { false } }) else { return false }
        return received.contains { if case .turnState(.off) = $0 { true } else { false } }
    }

    static func islandTurnOver(_ received: [CoreCommand]) -> Bool {
        P.answerIsland(received) != nil && turnOver(received)
    }

    static func lastBoards(_ received: [CoreCommand]) -> [BoardListing]? {
        received.reversed().lazy.compactMap { command -> [BoardListing]? in
            if case let .boards(list, _) = command { return list }
            return nil
        }.first
    }

    static func opened(_ received: [CoreCommand]) -> (boardID: UUID, title: String, history: [HistoryTurn])? {
        received.lazy.compactMap { command -> (UUID, String, [HistoryTurn])? in
            if case let .boardOpened(boardID, title, history, _, _) = command { return (boardID, title, history) }
            return nil
        }.first
    }

    static func settingsValues(_ received: [CoreCommand]) -> [[String: JSONValue]] {
        received.compactMap { command in
            if case let .settings(settings) = command { return settings.values }
            return nil
        }
    }

    /// Waits up to `seconds` for `condition`.
    static func wait(seconds: Double = exchange, _ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !(await condition()), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: - Persist, list, open, resume

    @Test("a turn on board A persists; a fresh engine lists A, opens it with its islands and history, and resumes it")
    func persistOpenResume() async throws {
        P.useTemporarySupport()
        let blobs = MemoryBlobStore()

        // The first session: one question that wants an island.
        let first = BoardModels(route: P.islandOnlyRoute)
        let engine = Self.engine(models: first, http: P.AuthorHTTP(), blobs: blobs)
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: Self.question, boardID: Self.boardA))
        let turn = await P.collect(engine, seconds: Self.exchange, done: Self.islandTurnOver)
        let island = try #require(P.answerIsland(turn))
        let mintFrame = turn.compactMap { command -> CoreRect? in
            if case let .board(.mintIsland(_, islandID, _, _, _, _, _, frame)) = command, islandID == island { return frame }
            return nil
        }.first
        // The board is named after its first substantive turn (the Mac's rules).
        await Self.wait { await engine.boards.list().first?.title == Self.boardName }
        await engine.finish()

        let keys = try await blobs.list(prefix: "boards/")
        #expect(keys.contains("boards/index.json"))
        #expect(keys.contains(BlobBoardStorage.snapshotKey(Self.boardA)))
        #expect(keys.contains(BlobBoardStorage.ledgerKey(Self.boardA)))
        #expect(first.namerCalls.count == 1, "the board was named once")
        let index = await Self.storedIndex(blobs)
        #expect(index.first?.title == Self.boardName)

        // A fresh engine over the same store.
        let second = BoardModels(route: P.voiceAloneRoute)
        let resumed = Self.engine(models: second, blobs: blobs)
        await resumed.handle(.start(StartConfig()))
        await resumed.handle(.listBoards)
        let listed = await P.collect(resumed, seconds: Self.exchange) { Self.lastBoards($0) != nil }
        let boards = try #require(Self.lastBoards(listed))
        #expect(boards.map(\.boardID) == [Self.boardA])
        #expect(boards.first?.title == Self.boardName)
        #expect((boards.first?.islandCount ?? 0) >= 1, "the answer island counts")
        #expect(BoardTime.date(boards.first?.updatedAt ?? "") != nil, "updatedAt is ISO-8601")

        await resumed.handle(.openBoard(boardID: Self.boardA))
        let replay = await P.collect(resumed, seconds: Self.exchange) { Self.opened($0) != nil }
        let mints = replay.compactMap { command -> (String, CoreRect?)? in
            if case let .board(.mintIsland(boardID, islandID, _, _, _, _, _, frame)) = command, boardID == Self.boardA {
                return (islandID, frame)
            }
            return nil
        }
        #expect(mints.contains { $0.0 == island }, "the answer island is replayed: \(mints.map(\.0))")
        #expect(mints.first { $0.0 == island }?.1 == mintFrame, "at the frame it had")
        #expect(mints.contains { $0.0 == "island-main" }, "the sketch is replayed")
        let replayedDocument = replay.contains { command in
            if case let .board(.mintIsland(_, islandID, _, _, document, _, _, _)) = command, islandID == island {
                return document?.text.contains("CardHeader") == true
            }
            return false
        }
        #expect(replayedDocument, "with its document")
        let openedIndex = replay.firstIndex { if case .boardOpened = $0 { true } else { false } }
        let lastMint = replay.lastIndex { if case .board(.mintIsland) = $0 { true } else { false } }
        #expect((lastMint ?? 0) < (openedIndex ?? 0), "the islands come before boardOpened")
        let opened = try #require(Self.opened(replay))
        #expect(opened.boardID == Self.boardA)
        #expect(opened.title == Self.boardName)
        #expect(opened.history.map(\.role) == ["user", "assistant"])
        #expect(opened.history.first?.text == Self.question)
        #expect(opened.history.last?.text.trimmingCharacters(in: .whitespaces) == P.reply)

        // A follow-up carries the earlier exchange into the model's context.
        await resumed.handle(.userText(text: Self.followUp, boardID: Self.boardA))
        _ = await P.collect(resumed, seconds: Self.exchange, done: Self.turnOver)
        await resumed.finish()
        let request = Self.body(second.replyCalls.last)
        #expect(request.contains(Self.followUp))
        #expect(request.contains("smallest item on top"), "the earlier question is in the request")
        #expect(request.contains("every parent is smaller"), "the earlier reply is in the request")
        #expect(resumed.ledger.rows(boardID: Self.boardA).map(\.speaker) == [.user, .canvas, .user, .canvas])
    }

    @Test("a page's message names its board: the same island id on two boards goes to the board named")
    func islandActionRoutesByBoard() async throws {
        P.useTemporarySupport()
        let engine = Self.engine(models: BoardModels(route: P.islandOnlyRoute), http: P.AuthorHTTP(), blobs: MemoryBlobStore())
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: Self.question, boardID: Self.boardA))
        let turnA = await P.collect(engine, seconds: 30, done: Self.islandTurnOver)
        let answer = try #require(P.answerIsland(turnA), "turn on A: \(turnA.map(\.type))")
        await engine.handle(.userText(text: Self.question, boardID: Self.boardB))
        _ = await P.collect(engine, seconds: 30, done: Self.turnOver)

        // Every board has the sketch as `island-main`.
        let surfaces = engine.surfaces
        #expect(surfaces.board(holding: "island-main") == Self.boardA)
        #expect(surfaces.board(holding: "island-main", on: Self.boardB) == Self.boardB)
        #expect(surfaces.board(holding: answer, on: Self.boardB) == nil, "the answer island is on A only")

        // A page's ready naming board B for an island only A holds is dropped; naming A, it reaches A's
        // island, which pushes its document.
        await engine.handle(.islandAction(islandID: answer, action: ["type": "ready"], boardID: Self.boardB))
        await engine.handle(.islandAction(islandID: answer, action: ["type": "ready"], boardID: Self.boardA))
        let pushed = await P.collect(engine, seconds: 30) { received in
            received.contains { if case .board(.islandMessage(Self.boardA, answer, _)) = $0 { return true }; return false }
        }
        await engine.finish()
        let rest = await P.collect(engine, seconds: 5) { _ in false }
        let documents = (pushed + rest).filter { command in
            if case let .board(.islandMessage(_, id, .object(message))) = command, id == answer {
                return message["type"] == "setDocument"
            }
            return false
        }
        #expect(documents.count == 1, "one setDocument, for the page that named A: \(documents.count)")
    }

    @Test("a replayed answer island's page says ready: the core pushes its rendered document (setDocument)")
    func replayedIslandGetsItsDocument() async throws {
        P.useTemporarySupport()
        let blobs = MemoryBlobStore()
        let first = Self.engine(models: BoardModels(route: P.islandOnlyRoute), http: P.AuthorHTTP(), blobs: blobs)
        await first.handle(.start(StartConfig()))
        await first.handle(.userText(text: Self.question, boardID: Self.boardA))
        let turn = await P.collect(first, seconds: Self.exchange, done: Self.islandTurnOver)
        let island = try #require(P.answerIsland(turn))
        await first.finish()

        let resumed = Self.engine(models: BoardModels(route: P.voiceAloneRoute), blobs: blobs)
        await resumed.handle(.start(StartConfig()))
        await resumed.handle(.openBoard(boardID: Self.boardA))
        _ = await P.collect(resumed, seconds: Self.exchange) { Self.opened($0) != nil }
        await resumed.handle(.islandAction(islandID: island, action: ["type": "ready"]))
        let pushed = await P.collect(resumed, seconds: Self.exchange) { received in
            received.contains { command in
                if case let .board(.islandMessage(_, id, .object(message))) = command, id == island {
                    return message["type"] == "setDocument"
                }
                return false
            }
        }
        // The page is dropped and the board opened again (already open in the core: sent whole again); the
        // remounted page says ready.
        await resumed.handle(.openBoard(boardID: Self.boardA))
        _ = await P.collect(resumed, seconds: Self.exchange) { Self.opened($0) != nil }
        await resumed.handle(.islandAction(islandID: island, action: ["type": "ready"]))
        let again = await P.collect(resumed, seconds: Self.exchange) { received in
            received.contains { command in
                if case let .board(.islandMessage(_, id, .object(message))) = command, id == island {
                    return message["type"] == "setDocument"
                }
                return false
            }
        }
        #expect(again.contains { command in
            if case let .board(.islandMessage(_, id, .object(message))) = command, id == island {
                return message["type"] == "setDocument"
            }
            return false
        }, "a remounted page gets its document again")
        await resumed.finish()
        let text = pushed.compactMap { command -> String? in
            if case let .board(.islandMessage(_, id, .object(message))) = command, id == island,
               message["type"] == "setDocument", case let .string(text)? = message["text"] { return text }
            return nil
        }.last
        #expect(text?.contains("CardHeader") == true, "the rendered document: \(text ?? "none")")
    }

    static func storedIndex(_ blobs: any BlobStore) async -> [BoardIndexEntry] {
        (try? await BlobBoardStorage(blobs: blobs).readIndex()) ?? []
    }

    // MARK: - New, rename, delete

    @Test("newBoard opens an empty board; rename and delete are answered by the board list")
    func newRenameDelete() async throws {
        P.useTemporarySupport()
        let blobs = MemoryBlobStore()
        let engine = Self.engine(models: BoardModels(route: P.voiceAloneRoute), blobs: blobs)
        await engine.handle(.start(StartConfig()))

        await engine.handle(.newBoard)
        let fresh = await P.collect(engine, seconds: Self.exchange) { Self.opened($0) != nil }
        let opened = try #require(Self.opened(fresh))
        #expect(opened.title == "")
        #expect(opened.history.isEmpty)
        #expect(opened.boardID != Self.boardB)

        await engine.handle(.userText(text: P.question, boardID: Self.boardB))
        _ = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        await engine.boards.flush()
        // The list is asked for, not read off whichever collect caught the `boards` the first save sends unasked.
        await engine.handle(.listBoards)
        let saved = await P.collect(engine, seconds: Self.exchange) { Self.lastBoards($0)?.isEmpty == false }
        #expect(try #require(Self.lastBoards(saved)).map(\.boardID) == [Self.boardB])

        await engine.handle(.renameBoard(boardID: Self.boardB, title: "  My heap  "))
        let renamed = await P.collect(engine, seconds: Self.exchange) { Self.lastBoards($0)?.first?.title == "My heap" }
        let list = try #require(Self.lastBoards(renamed))
        #expect(list.map(\.boardID) == [Self.boardB], "only a board that changed is stored: \(list)")
        #expect(list.first?.title == "My heap")

        await engine.handle(.deleteBoard(boardID: Self.boardB))
        let deleted = await P.collect(engine, seconds: Self.exchange) { Self.lastBoards($0)?.isEmpty == true }
        #expect(try #require(Self.lastBoards(deleted)).isEmpty)
        #expect(try await blobs.read(BlobBoardStorage.snapshotKey(Self.boardB)) == nil)
        #expect(try await blobs.read(BlobBoardStorage.ledgerKey(Self.boardB)) == nil)
        #expect(engine.surfaces.coordinator(for: Self.boardB) == nil, "the deleted board is closed")
        #expect(engine.ledger.rows(boardID: Self.boardB).isEmpty)
        await engine.finish()
        #expect(try await blobs.read(BlobBoardStorage.snapshotKey(Self.boardB)) == nil, "nothing saved it back")
    }

    // MARK: - Settings

    @Test("settings: sent after start and every settingsChanged; depth and skill packs apply on the next turn")
    func settingsApply() async throws {
        P.useTemporarySupport()
        let models = BoardModels(route: P.voiceAloneRoute)
        let engine = Self.engine(models: models, blobs: MemoryBlobStore())
        final class Loads { var files: [[String]] = [] }
        let recorded = Loads()
        engine.skillPackLoader = { files in recorded.files.append(files.keys.sorted()) }

        await engine.handle(.start(StartConfig(
            settings: CoreSettings(["teachingDepth": "deep", "theme": "dark"]), skillPacks: ["learn"],
            skillFiles: ["learn/SKILL.md": "# Learn\n", "general/SKILL.md": "# General\n", "_layers/code.md": "Code.\n"])))
        let started = await P.collect(engine, seconds: Self.exchange) { !Self.settingsValues($0).isEmpty }
        let initial = try #require(Self.settingsValues(started).first)
        #expect(initial["teachingDepth"] == "deep")
        #expect(initial["skillPacks"] == ["learn"])
        #expect(initial["captions"] == true)
        #expect(initial["ttsVoice"] == .string(BicycleCloudVoice.defaultID))
        #expect(initial["speakTypedReplies"] == false)
        #expect(initial["voiceModel"] == .string(FastMode.modelID))
        #expect(initial["theme"] == "dark", "the person's other keys are kept")
        #expect(recorded.files.isEmpty, "the packs start sent are already loaded")

        await engine.handle(.userText(text: P.question, boardID: Self.boardB))
        _ = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        #expect(Self.body(models.replyCalls.last).contains("full depth"), "the depth reached the voice context")

        await engine.handle(.settingsChanged(CoreSettings(["teachingDepth": "quick", "skillPacks": ["general"],
                                                           "captions": false])))
        let changed = await P.collect(engine, seconds: Self.exchange) { !Self.settingsValues($0).isEmpty }
        let after = try #require(Self.settingsValues(changed).last)
        #expect(after["teachingDepth"] == "quick")
        #expect(after["skillPacks"] == ["general"])
        #expect(after["captions"] == false)
        #expect(after["theme"] == "dark")
        #expect(recorded.files == [["_layers/code.md", "general/SKILL.md"]], "the general pack (and the shared layers) loaded")

        await engine.handle(.userText(text: "What is a stack?", boardID: Self.boardB))
        _ = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        await engine.finish()
        let request = Self.body(models.replyCalls.last)
        #expect(request.contains("quick answers"), "the new depth applied on the next turn")
        #expect(!request.contains("full depth"))
    }

    // MARK: - Cloud sync

    /// Bicycle Cloud's `/v1/boards` in memory, as `board_store.MemoryBoardStore` keeps it, answering a
    /// revision conflict with 412.
    final class FakeCloud: HTTPClient, @unchecked Sendable {
        struct Stored { var title: String; var revision: Int; var updatedAt: String; var snapshot: JSONValue }
        private let lock = NSLock()
        var boards: [String: Stored] = [:]
        var ledgers: [String: [JSONValue]] = [:]
        /// Another device stores this board (revision 3, an older time) just before the core's first PUT of it.
        var raceBeforeFirstPut: [String: Stored] = [:]
        /// Answers given instead of the real one, first match first, once each.
        struct Refusal {
            var method: String
            var status: Int
            var body: JSONValue
            var retryAfter: String? = nil
        }
        var refusals: [Refusal] = []
        /// Board claims (one device per board), by board id: the holder's device id and name.
        var claims: [String: (device: String, name: String)] = [:]
        /// Shared boards: link slug → board id.
        var publicSlugs: [String: String] = [:]
        /// Boards of another account: readable by link only.
        var othersBoards: Set<String> = []
        /// Copies of shared boards: board id → the link's slug.
        var copiedFrom: [String: String] = [:]
        private(set) var log: [(method: String, path: String, ifMatch: String?, body: String)] = []

        var requests: [(method: String, path: String, ifMatch: String?, body: String)] { lock.withLock { log } }

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            let path = request.url.path
            let body = String(decoding: request.body ?? Data(), as: UTF8.self)
            let ifMatch = request.headers.first { $0.key.lowercased() == "if-match" }?.value
            let device = request.headers.first { $0.key.lowercased() == "x-board-device" }?.value
            return lock.withLock {
                log.append((request.method, path, ifMatch, body))
                if let index = refusals.firstIndex(where: { $0.method == request.method }) {
                    let refusal = refusals.remove(at: index)
                    var response = json(refusal.status, refusal.body)
                    if let retryAfter = refusal.retryAfter { response.headers["Retry-After"] = retryAfter }
                    return response
                }
                if let claimed = claim(request.method, path, device: device, body: request.body ?? Data()) {
                    return claimed
                }
                return answer(request.method, path, query: request.url.query ?? "", ifMatch: ifMatch,
                              body: request.body ?? Data())
            }
        }

        /// The claim routes, and the 423 a write gets while another device holds the board; `nil` for
        /// everything else.
        private func claim(_ method: String, _ path: String, device: String?, body: Data) -> HTTPResponse? {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count >= 3, parts[0] == "v1", parts[1] == "boards" else { return nil }
            let id = parts[2]
            if parts.count == 4, parts[3] == "claim" {
                if method == "DELETE" {
                    if claims[id]?.device == device { claims[id] = nil }
                    return HTTPResponse(status: 204, headers: [:], body: Data())
                }
                guard case let .object(fields)? = try? JSONDecoder().decode(JSONValue.self, from: body),
                      case let .string(who)? = fields["device"] else { return json(400, ["detail": "bad claim"]) }
                let name: String = if case let .string(n)? = fields["name"] { n } else { "" }
                let takeOver = fields["takeOver"] == .bool(true)
                let revision: JSONValue = boards[id].map { .number(Double($0.revision)) } ?? .null
                if let held = claims[id], held.device != who, !takeOver {
                    return json(409, ["detail": "board is open on another device", "device": .string(held.device),
                                      "name": .string(held.name), "expiresAt": 0])
                }
                claims[id] = (who, name)
                return json(200, ["device": .string(who), "name": .string(name), "expiresAt": 0, "revision": revision])
            }
            let isWrite = (parts.count == 3 && method == "PUT") || (parts.count == 4 && parts[3] == "ledger" && method == "POST")
            guard isWrite else { return nil }
            if let held = claims[id], held.device != device {
                return json(423, ["detail": "board is open on another device", "device": .string(held.device),
                                  "name": .string(held.name), "expiresAt": 0])
            }
            if let device, claims[id] == nil { claims[id] = (device, "") }
            return nil
        }

        private func json(_ status: Int, _ value: JSONValue) -> HTTPResponse {
            HTTPResponse(status: status, headers: ["Content-Type": "application/json"],
                         body: (try? JSONEncoder().encode(value)) ?? Data())
        }

        private func answer(_ method: String, _ path: String, query: String, ifMatch: String?, body: Data) -> HTTPResponse {
            let parts = path.split(separator: "/").map(String.init)  // v1, boards, id?, ledger?
            if parts.count >= 3, parts[0] == "v1", parts[1] == "public" { return shared(method, slug: parts[2], copy: parts.count == 4, body: body) }
            guard parts.count >= 2, parts[0] == "v1", parts[1] == "boards" else { return json(404, ["detail": "no"]) }
            if parts.count == 2, method == "GET" {
                let metas = boards.filter { !othersBoards.contains($0.key) }.sorted { $0.value.updatedAt > $1.value.updatedAt }.map { id, board -> JSONValue in
                    var meta: [String: JSONValue] = ["id": .string(id), "title": .string(board.title),
                                                     "revision": .number(Double(board.revision)), "updated_at": .string(board.updatedAt)]
                    meta["public_slug"] = publicSlugs.first { $0.value == id }.map { .string($0.key) } ?? .null
                    meta["copied_from"] = copiedFrom[id].map(JSONValue.string) ?? .null
                    return .object(meta)
                }
                return json(200, ["boards": .array(metas)])
            }
            let id = parts[2]
            if parts.count == 4, parts[3] == "ledger" {
                if method == "POST" {
                    let rows = String(decoding: body, as: UTF8.self).split(separator: "\n").compactMap {
                        try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
                    }
                    ledgers[id, default: []].append(contentsOf: rows)
                    // The cloud's per-board sequence, as text.
                    return json(200, ["appended": .number(Double(rows.count)),
                                      "cursor": .string(String(ledgers[id, default: []].count))])
                }
                let rows = (ledgers[id] ?? []).enumerated().map { index, row -> JSONValue in
                    ["cursor": .string(String(index + 1)), "row": row]
                }
                return json(200, ["rows": .array(rows), "next_cursor": .null])
            }
            switch method {
            case "GET":
                guard let board = boards[id] else { return json(404, ["detail": "board not found"]) }
                return json(200, ["id": .string(id), "title": .string(board.title),
                                  "revision": .number(Double(board.revision)), "updated_at": .string(board.updatedAt),
                                  "snapshot": board.snapshot])
            case "PUT":
                if let raced = raceBeforeFirstPut.removeValue(forKey: id) { boards[id] = raced }
                let expected = ifMatch.flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "\""))) }
                let current = boards[id]?.revision
                guard expected == current else {
                    return json(412, ["detail": "revision conflict",
                                      "revision": current.map { .number(Double($0)) } ?? .null])
                }
                guard case let .object(document)? = try? JSONDecoder().decode(JSONValue.self, from: body),
                      let snapshot = document["snapshot"] else { return json(400, ["detail": "bad body"]) }
                let title: String = if case let .string(t)? = document["title"] { t } else { "" }
                let revision = (current ?? 0) + 1
                let updatedAt = "2026-11-18T12:00:0\(revision).000000+00:00"
                boards[id] = Stored(title: title, revision: revision, updatedAt: updatedAt, snapshot: snapshot)
                return json(current == nil ? 201 : 200, ["id": .string(id), "title": .string(title),
                                                         "revision": .number(Double(revision)),
                                                         "updated_at": .string(updatedAt)])
            default:
                return json(405, ["detail": "no"])
            }
        }
    }

    static func journalJSON(_ events: [JournalEvent]) throws -> [JSONValue] {
        try BlobBoardStorage.encodeLines(events).split(separator: 0x0A).map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0))
        }
    }

    @Test("cloud sync: a saved board is PUT with If-Match; a 412 reopens it from the cloud's copy without writing over it; cloud boards list and open")
    func cloudSync() async throws {
        P.useTemporarySupport()
        let cloud = FakeCloud()
        // Another device stores board A (revision 3, an older time) while this one is saving it.
        cloud.raceBeforeFirstPut[Self.boardA.uuidString] = .init(
            title: "Old", revision: 3, updatedAt: "2020-01-01T00:00:00.000000+00:00",
            snapshot: ["boardID": .string(Self.boardA.uuidString), "title": "Old",
                       "updatedAt": "2020-01-01T00:00:00.000Z", "objects": []])
        // And a board only the cloud holds, with its conversation.
        let remoteScope = "remote"
        cloud.boards[Self.remoteBoard.uuidString] = .init(
            title: "Remote board", revision: 1, updatedAt: "2026-11-18T09:00:00.000000+00:00",
            snapshot: ["boardID": .string(Self.remoteBoard.uuidString), "title": "Remote board",
                       "updatedAt": "2026-11-18T09:00:00.000Z", "objects": []])
        cloud.ledgers[Self.remoteBoard.uuidString] = try Self.journalJSON([
            JournalEvent(sessionID: remoteScope, boardID: Self.remoteBoard, kind: .turn(speaker: .user, text: "What is TCP?")),
            JournalEvent(sessionID: remoteScope, boardID: Self.remoteBoard,
                         kind: .turn(speaker: .canvas, text: "A reliable stream between two hosts.")),
        ])

        let blobs = MemoryBlobStore()
        let models = BoardModels(route: P.voiceAloneRoute)
        let engine = Self.engine(models: models, http: cloud, blobs: blobs, flags: CapabilityFlags(boardSync: true))
        // One save, when flushed: the request sequence below is exact.
        engine.boards.autosave = false
        await engine.handle(.start(StartConfig(capabilities: CapabilityFlags(boardSync: true))))
        await engine.handle(.userText(text: P.question, boardID: Self.boardA))
        let turn = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        try #require(Self.turnOver(turn), "the reply was written before the board is saved")
        await engine.boards.flush()

        let path = "/v1/boards/\(Self.boardA.uuidString)"
        let calls = cloud.requests.filter { $0.path.hasPrefix(path) }
        #expect(calls.map { "\($0.method) \($0.path.dropFirst(path.count))" } == ["PUT ", "GET ", "GET /ledger"],
                "PUT → 412: the cloud's copy is newer, so the board reopens from it; nothing is written over it")
        #expect(calls.first?.ifMatch == nil, "the first PUT believes it creates the board")
        #expect(cloud.boards[Self.boardA.uuidString]?.revision == 3, "the cloud's copy stays")
        #expect(cloud.ledgers[Self.boardA.uuidString] == nil, "work that never reached the cloud is not kept")
        let snapshot = try #require(try await BlobBoardStorage(blobs: blobs).readSnapshot(Self.boardA))
        #expect(snapshot.cloudRevision == 3)
        #expect(snapshot.title == "Old", "the local copy is now the cloud's")

        // The list merges the cloud's boards; a cloud-only board opens from the cloud.
        await engine.handle(.listBoards)
        let listed = await P.collect(engine, seconds: Self.exchange) { Self.lastBoards($0) != nil }
        let list = try #require(Self.lastBoards(listed))
        #expect(Set(list.map(\.boardID)) == [Self.boardA, Self.remoteBoard])
        #expect(list.first { $0.boardID == Self.remoteBoard }?.title == "Remote board")
        #expect(list.first { $0.boardID == Self.remoteBoard }?.updatedAt == "2026-11-18T09:00:00.000Z",
                "the cloud's time, written the core's way")

        await engine.handle(.openBoard(boardID: Self.remoteBoard))
        let remoteOpened = { (received: [CoreCommand]) in
            received.compactMap { command -> (String, [HistoryTurn])? in
                if case let .boardOpened(id, title, history, _, _) = command, id == Self.remoteBoard { return (title, history) }
                return nil
            }.first
        }
        let opened = await P.collect(engine, seconds: Self.exchange) { remoteOpened($0) != nil }
        let board = try #require(remoteOpened(opened))
        #expect(board.0 == "Remote board")
        #expect(board.1 == [HistoryTurn(role: "user", text: "What is TCP?"),
                            HistoryTurn(role: "assistant", text: "A reliable stream between two hosts.")])
        #expect(try await blobs.read(BlobBoardStorage.snapshotKey(Self.remoteBoard)) != nil, "kept locally once opened")
        await engine.finish()
    }

    @Test("one device per board: a board the Mac holds opens read-only here, a turn on it is refused, take over opens the cloud's copy")
    func takeOverBoard() async throws {
        P.useTemporarySupport()
        let cloud = FakeCloud()
        cloud.boards[Self.remoteBoard.uuidString] = .init(
            title: "Remote board", revision: 2, updatedAt: "2026-11-18T09:00:00.000000+00:00",
            snapshot: ["boardID": .string(Self.remoteBoard.uuidString), "title": "Remote board",
                       "updatedAt": "2026-11-18T09:00:00.000Z", "objects": []])
        cloud.claims[Self.remoteBoard.uuidString] = ("mac-1", "Mac")
        let models = BoardModels(route: P.voiceAloneRoute)
        let engine = Self.engine(models: models, http: cloud, blobs: MemoryBlobStore(),
                                 flags: CapabilityFlags(boardSync: true))
        await engine.handle(.start(StartConfig(capabilities: CapabilityFlags(boardSync: true),
                                               device: BoardDevice(id: "web-1", name: "Chrome on Mac"))))
        let sync = { (commands: [CoreCommand]) -> (BoardSyncState, String?)? in
            for command in commands.reversed() {
                if case let .boardSync(id, state, holder) = command, id == Self.remoteBoard { return (state, holder) }
            }
            return nil
        }

        await engine.handle(.openBoard(boardID: Self.remoteBoard))
        let opened = await P.collect(engine, seconds: Self.exchange) { sync($0) != nil }
        #expect(sync(opened)?.0 == .heldElsewhere)
        #expect(sync(opened)?.1 == "Mac")

        let callsBefore = models.calls.count
        await engine.handle(.userText(text: P.question, boardID: Self.remoteBoard))
        let refused = await P.collect(engine, seconds: 2) { sync($0) != nil }
        #expect(sync(refused)?.0 == .heldElsewhere, "the page is told again who holds it")
        #expect(models.calls.count == callsBefore, "no model was asked: the turn never started")

        await engine.handle(.takeOverBoard(boardID: Self.remoteBoard))
        let taken = await P.collect(engine, seconds: Self.exchange) { Self.opened($0) != nil && sync($0) != nil }
        #expect(sync(taken)?.0 == .editing)
        #expect(Self.opened(taken)?.title == "Remote board")
        #expect(cloud.claims[Self.remoteBoard.uuidString]?.device == "web-1")
        await engine.finish()
    }

    @Test("B7: renaming a board only the cloud holds loads it, renames it, PUTs the title and answers with the list")
    func renameCloudOnly() async throws {
        P.useTemporarySupport()
        let cloud = FakeCloud()
        cloud.boards[Self.remoteBoard.uuidString] = .init(
            title: "Remote board", revision: 1, updatedAt: "2026-11-18T09:00:00.000000+00:00",
            snapshot: ["boardID": .string(Self.remoteBoard.uuidString), "title": "Remote board",
                       "updatedAt": "2026-11-18T09:00:00.000Z", "objects": []])
        let engine = Self.engine(models: BoardModels(route: P.voiceAloneRoute), http: cloud, blobs: MemoryBlobStore(),
                                 flags: CapabilityFlags(boardSync: true))
        await engine.handle(.start(StartConfig(capabilities: CapabilityFlags(boardSync: true))))
        await engine.handle(.renameBoard(boardID: Self.remoteBoard, title: "Renamed"))
        let received = await P.collect(engine, seconds: Self.exchange) { Self.lastBoards($0) != nil }
        await engine.boards.flush()
        let list = try #require(Self.lastBoards(received))
        #expect(list.first { $0.boardID == Self.remoteBoard }?.title == "Renamed", "\(list)")
        #expect(cloud.boards[Self.remoteBoard.uuidString]?.title == "Renamed")
        await engine.finish()
    }

    @Test("B8: a board no longer in use lets its turns go once saved, and reads them back when used again")
    func evictAndReload() async throws {
        P.useTemporarySupport()
        let blobs = MemoryBlobStore()
        let models = BoardModels(route: P.voiceAloneRoute)
        let engine = Self.engine(models: models, blobs: blobs)
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: P.question, boardID: Self.boardA))
        _ = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        await engine.handle(.userText(text: "What is a stack?", boardID: Self.boardB))
        _ = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        await engine.boards.flush()
        #expect(engine.ledger.rows(boardID: Self.boardA).isEmpty, "board A is saved and not in use: let go")
        #expect(engine.ledger.rows(boardID: Self.boardB).count == 2, "board B is the page's: kept")

        await engine.handle(.openBoard(boardID: Self.boardA))
        let opened = await P.collect(engine, seconds: Self.exchange) { Self.opened($0) != nil }
        #expect(Self.opened(opened)?.history.map(\.role) == ["user", "assistant"], "read back for the page")
        await engine.handle(.userText(text: Self.followUp, boardID: Self.boardA))
        _ = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        await engine.finish()
        #expect(Self.body(models.replyCalls.last).contains(P.question), "the model sees the earlier turn")
        let stored = try await BlobBoardStorage(blobs: blobs).readLedger(Self.boardA)
        #expect(BlobBoardStorage.rows(stored, boardID: Self.boardA).map(\.seq) == [1, 2, 3, 4], "nothing lost or renumbered")
    }

    @Test("B3: speakTypedReplies and voiceModel apply from the next typed turn, with no restart")
    func settingsLive() async throws {
        P.useTemporarySupport()
        let models = BoardModels(route: P.voiceAloneRoute)
        let engine = Self.engine(models: models, blobs: MemoryBlobStore())
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: P.question, boardID: Self.boardB))
        let first = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        #expect(!first.contains { if case .speak = $0 { true } else { false } }, "typed replies are not spoken by default")

        await engine.handle(.settingsChanged(CoreSettings(["speakTypedReplies": true, "voiceModel": "saral-test-model"])))
        _ = await P.collect(engine, seconds: Self.exchange) { !Self.settingsValues($0).isEmpty }
        await engine.handle(.userText(text: "What is a stack?", boardID: Self.boardB))
        let second = await P.collect(engine, seconds: Self.exchange, answer: { command in
            guard case let .speak(id, _, _, _, _) = command else { return }
            await engine.handle(.speechStarted(id: id))
            await engine.handle(.speechEnded(id: id, heard: Heard(playbacks: [])))
        }, done: Self.turnOver)
        await engine.finish()
        #expect(second.contains { if case .speak = $0 { true } else { false } }, "spoken now")
        #expect(Self.body(models.replyCalls.last).contains("saral-test-model"), "the new voice model answers")
        #expect(Self.body(models.replyCalls.last).contains(P.question), "the conversation carried over")
    }

    @Test("cloud failures are traced and never break a turn")
    func cloudDown() async throws {
        P.useTemporarySupport()
        struct Down: HTTPClient {
            func send(_ request: HTTPRequest) async throws -> HTTPResponse { HTTPResponse(status: 502) }
        }
        let engine = Self.engine(models: BoardModels(route: P.voiceAloneRoute), http: Down(), blobs: MemoryBlobStore(),
                                 flags: CapabilityFlags(boardSync: true))
        await engine.handle(.start(StartConfig(capabilities: CapabilityFlags(boardSync: true))))
        await engine.handle(.userText(text: P.question, boardID: Self.boardB))
        let turn = await P.collect(engine, seconds: Self.exchange, done: Self.turnOver)
        await engine.boards.flush()
        #expect(Self.turnOver(turn), "the turn finished")
        await engine.handle(.listBoards)
        let listed = await P.collect(engine, seconds: Self.exchange) { Self.lastBoards($0) != nil }
        #expect(Self.lastBoards(listed)?.map(\.boardID) == [Self.boardB], "the local board is still listed")
        await engine.finish()
    }
}

extension CoreBoardsParityTests.FakeCloud {
    /// `/v1/public/{slug}` and its `/copy`, as `routers/boards.py` answers them.
    func shared(_ method: String, slug: String, copy: Bool, body: Data) -> HTTPResponse {
        guard let id = publicSlugs[slug], let board = boards[id] else { return reply(404, ["detail": "not shared"]) }
        guard copy else {
            let rows = (ledgers[id] ?? []).enumerated().map { index, row -> JSONValue in
                ["cursor": .string(String(index + 1)), "row": row]
            }
            return reply(200, ["title": .string(board.title), "revision": .number(Double(board.revision)),
                               "snapshot": board.snapshot, "rows": .array(rows), "next_cursor": .null,
                               "shared_by": "Ada Lovelace"])
        }
        if let existing = copiedFrom.first(where: { $0.value == slug })?.key {
            return reply(409, ["reason": "already_copied", "board_id": .string(existing)])
        }
        guard case let .object(fields)? = try? JSONDecoder().decode(JSONValue.self, from: body),
              case let .string(newID)? = fields["board_id"], let snapshot = fields["snapshot"],
              case let .array(rows)? = fields["ledger"] else { return reply(400, ["detail": "bad body"]) }
        let title: String = if case let .string(t)? = fields["title"] { t } else { "" }
        boards[newID] = Stored(title: title, revision: 1, updatedAt: "2026-12-09T00:00:00.000000+00:00", snapshot: snapshot)
        ledgers[newID] = rows
        copiedFrom[newID] = slug
        return reply(201, ["id": .string(newID), "title": .string(title), "revision": 1])
    }

    private func reply(_ status: Int, _ value: JSONValue) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "application/json"],
                     body: (try? JSONEncoder().encode(value)) ?? Data())
    }
}

/// A shared board's link: a preview that is never saved, copied once on the first question.
@Suite("Core parity: shared boards", .serialized)
@MainActor
struct PublicBoardTests {
    typealias B = CoreBoardsParityTests
    typealias P = CoreParityTests

    static let source = UUID(uuidString: "5B000000-0000-4000-8000-0000000000D4")!
    static let slug = "heap-basics-abc123"

    static func sharedCloud() throws -> B.FakeCloud {
        let cloud = B.FakeCloud()
        cloud.boards[source.uuidString] = .init(
            title: "Heap basics", revision: 4, updatedAt: "2026-12-08T09:00:00.000000+00:00",
            snapshot: ["boardID": .string(source.uuidString), "title": "Heap basics",
                       "updatedAt": "2026-12-08T09:00:00.000Z", "objects": []])
        cloud.ledgers[source.uuidString] = try B.journalJSON([
            JournalEvent(sessionID: "s", boardID: source, kind: .turn(speaker: .user, text: "What is a heap?")),
            JournalEvent(sessionID: "s", boardID: source, kind: .turn(speaker: .canvas, text: "A tree with the smallest on top.")),
        ])
        cloud.publicSlugs[slug] = source.uuidString
        cloud.othersBoards = [source.uuidString]
        return cloud
    }

    static func openedBoards(_ received: [CoreCommand]) -> [(id: UUID, preview: String?)] {
        received.compactMap { if case let .boardOpened(id, _, _, preview, _) = $0 { return (id, preview) } else { return nil } }
    }

    static func started(_ cloud: B.FakeCloud) async -> (BicycleEngine, B.BoardModels) {
        P.useTemporarySupport()
        let models = B.BoardModels(route: P.voiceAloneRoute)
        let engine = B.engine(models: models, http: cloud, blobs: MemoryBlobStore(), flags: CapabilityFlags(boardSync: true))
        await engine.handle(.start(StartConfig(capabilities: CapabilityFlags(boardSync: true))))
        await engine.handle(.openPublicBoard(slug: slug))
        return (engine, models)
    }

    @Test("a shared link opens a read-only preview with its conversation; nothing is saved or claimed")
    func previewReplays() async throws {
        let cloud = try Self.sharedCloud()
        let (engine, _) = await Self.started(cloud)
        let received = await P.collect(engine, seconds: B.exchange) { !Self.openedBoards($0).isEmpty }
        #expect(Self.openedBoards(received).map(\.id) == [Self.source])
        #expect(Self.openedBoards(received).first?.preview == Self.slug)
        let history = received.compactMap { if case let .boardOpened(_, _, history, _, _) = $0 { history } else { nil } }.first
        let sharedBy = received.compactMap { if case let .boardOpened(_, _, _, _, by) = $0 { by } else { nil } }.first
        #expect(sharedBy == "Ada Lovelace")
        #expect(history == [HistoryTurn(role: "user", text: "What is a heap?"),
                            HistoryTurn(role: "assistant", text: "A tree with the smallest on top.")])
        await engine.boards.flush()
        #expect(!cloud.requests.contains { $0.method != "GET" }, "a preview writes nothing")
        await engine.finish()
    }

    @Test("the first question copies the board once, opens the copy and answers there")
    func firstTurnCopiesOnce() async throws {
        let cloud = try Self.sharedCloud()
        let (engine, models) = await Self.started(cloud)
        _ = await P.collect(engine, seconds: B.exchange) { !Self.openedBoards($0).isEmpty }
        await engine.handle(.userText(text: B.question, boardID: Self.source))
        let received = await P.collect(engine, seconds: B.exchange, done: B.turnOver)
        let copies = cloud.requests.filter { $0.method == "POST" && $0.path.hasSuffix("/copy") }
        #expect(copies.count == 1)
        let copy = try #require(Self.openedBoards(received).last)
        #expect(copy.id != Self.source && copy.preview == nil, "the person's own copy opens")
        #expect(cloud.copiedFrom[copy.id.uuidString] == Self.slug)
        #expect(B.turnOver(received) && !models.replyCalls.isEmpty, "the question is answered on the copy")

        await engine.handle(.userText(text: B.followUp, boardID: copy.id))
        _ = await P.collect(engine, seconds: B.exchange, done: B.turnOver)
        #expect(cloud.requests.filter { $0.path.hasSuffix("/copy") }.count == 1, "a later turn does not copy again")
        #expect(cloud.boards[Self.source.uuidString]?.revision == 4, "the shared board is unchanged")
        await engine.finish()
    }

    @Test("a 409 opens the copy the account already has")
    func alreadyCopiedOpensIt() async throws {
        let cloud = try Self.sharedCloud()
        let (engine, _) = await Self.started(cloud)
        _ = await P.collect(engine, seconds: B.exchange) { !Self.openedBoards($0).isEmpty }
        // Another tab copied it meanwhile.
        let existing = UUID()
        cloud.boards[existing.uuidString] = .init(
            title: "Heap basics", revision: 1, updatedAt: "2026-12-09T00:00:00.000000+00:00",
            snapshot: ["boardID": .string(existing.uuidString), "title": "Heap basics",
                       "updatedAt": "2026-12-09T00:00:00.000Z", "objects": []])
        cloud.copiedFrom[existing.uuidString] = Self.slug
        await engine.handle(.userText(text: B.question, boardID: Self.source))
        let received = await P.collect(engine, seconds: B.exchange, done: B.turnOver)
        #expect(Self.openedBoards(received).last?.id == existing)
        #expect(cloud.boards.count == 2, "no second copy")
        await engine.finish()
    }

    @Test("a refused copy runs no turn and says why")
    func failedCopyKeepsTheTurn() async throws {
        let cloud = try Self.sharedCloud()
        let (engine, models) = await Self.started(cloud)
        _ = await P.collect(engine, seconds: B.exchange) { !Self.openedBoards($0).isEmpty }
        cloud.refusals = [.init(method: "POST", status: 403, body: ["detail": "board limit"])]
        await engine.handle(.userText(text: B.question, boardID: Self.source))
        let received = await P.collect(engine, seconds: 2) { $0.contains { if case .notice = $0 { true } else { false } } }
        #expect(received.contains { if case .notice = $0 { true } else { false } })
        #expect(Self.openedBoards(received).isEmpty, "the preview stays open")
        #expect(models.replyCalls.isEmpty, "no turn ran")
        await engine.finish()
    }

    @Test("a link that is not shared gives a notice")
    func notSharedNotice() async throws {
        let cloud = B.FakeCloud()
        let (engine, _) = await Self.started(cloud)
        let received = await P.collect(engine, seconds: 2) { $0.contains { if case .notice = $0 { true } else { false } } }
        #expect(received.contains(.notice("This board isn't shared")))
        await engine.finish()
    }
}

extension PublicBoardTests {
    @Test("the cloud's own rows (a spoken question, fractional times) reach the preview's history")
    func previewHistoryFromCloudRows() async throws {
        let cloud = try Self.sharedCloud()
        cloud.ledgers[Self.source.uuidString] = [
            ["at": 1796532872877.2832, "id": 8221, "boardID": .string(Self.source.uuidString), "sessionID": "6e48",
             "kind": ["spokenUserTurn": ["id": "6278582F-5E2A-4974-B4AD-F9EBB4A55FFD", "text": "Can you explain bubbles after me?"]]],
            ["at": 1796532878588.856, "id": 8222, "boardID": .string(Self.source.uuidString), "sessionID": "6e48",
             "kind": ["turn": ["text": "Let's walk through it.", "speaker": "canvas"]]],
        ]
        let (engine, _) = await Self.started(cloud)
        let received = await P.collect(engine, seconds: B.exchange) { !Self.openedBoards($0).isEmpty }
        let history = received.compactMap { if case let .boardOpened(_, _, history, _, _) = $0 { history } else { nil } }.first
        #expect(history == [HistoryTurn(role: "user", text: "Can you explain bubbles after me?"),
                            HistoryTurn(role: "assistant", text: "Let's walk through it.")])
        await engine.finish()
    }
}
