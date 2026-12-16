import Foundation
import Testing
import Base
import RuntimeCore
import AssemblyCore

/// `EngineBoards` alone (review findings B1, B2, B4, B5 and the cloud's refusals): saves that race a rename,
/// a delete or `flush`, the cloud ledger's bookkeeping, and 403 / 404 / 429 from Bicycle Cloud. Runs on the
/// Mac and, symlinked into PortableTests, under wasmtime.
@Suite("EngineBoards: races, ledger sync and cloud refusals", .serialized)
@MainActor
struct EngineBoardsTests {
    typealias Cloud = CoreBoardsParityTests.FakeCloud

    static let board = UUID(uuidString: "E1000000-0000-4000-8000-0000000000E1")!
    static var scope: ConversationScope { .board(id: board, sessionID: BicycleEngine.sessionID(for: board)) }

    /// A `MemoryBlobStore` that can hold the next snapshot write until the test releases it, and counts
    /// snapshot writes.
    final class GatedBlobStore: BlobStore, @unchecked Sendable {
        let inner = MemoryBlobStore()
        private let lock = NSLock()
        private var armed = false
        private var held: CheckedContinuation<Void, Never>?
        private var writes = 0

        var snapshotWrites: Int { lock.withLock { writes } }
        var isHolding: Bool { lock.withLock { held != nil } }
        func holdNextSnapshotWrite() { lock.withLock { armed = true } }
        func release() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { held = nil }
                return held
            }
            waiting?.resume()
        }

        func read(_ key: String) async throws -> Data? { try await inner.read(key) }
        func delete(_ key: String) async throws { try await inner.delete(key) }
        func list(prefix: String) async throws -> [String] { try await inner.list(prefix: prefix) }
        func write(_ data: Data, key: String) async throws {
            if key.hasSuffix("snapshot.json") {
                let hold = lock.withLock { () -> Bool in
                    writes += 1
                    defer { armed = false }
                    return armed
                }
                if hold { await withCheckedContinuation { continuation in lock.withLock { held = continuation } } }
            }
            try await inner.write(data, key: key)
        }
    }

    static let device = BoardDevice(id: "web-1", name: "Chrome on Mac")

    static func make(_ store: any BlobStore, ledger: MemoryConversationLedger = MemoryConversationLedger(),
                     cloud: (any HTTPClient)? = nil, device: BoardDevice? = nil) -> EngineBoards {
        let boards = EngineBoards(storage: BlobBoardStorage(blobs: store), ledger: ledger, document: { _ in [] })
        boards.debounce = .milliseconds(20)
        if let cloud { boards.cloud = CloudBoardStore(http: cloud, base: { "https://cloud.test" }, device: device) }
        return boards
    }

    static func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    }


    @Test("B1: a rename while a save is writing is kept: the title is written, not the save's stale copy")
    func renameDuringSave() async throws {
        let store = GatedBlobStore()
        let boards = Self.make(store)
        store.holdNextSnapshotWrite()
        let first = Task { await boards.save(Self.board) }
        await Self.until { store.isHolding }
        await boards.rename(Self.board, title: "Mine")
        store.release()
        await first.value
        await boards.flush()
        let snapshot = try #require(try await BlobBoardStorage(blobs: store).readSnapshot(Self.board))
        #expect(snapshot.title == "Mine")
        #expect(snapshot.titledByPerson)
        #expect(try await BlobBoardStorage(blobs: store).readIndex().first?.title == "Mine")
        #expect(boards.title(Self.board) == "Mine")
    }

    @Test("B2: a board deleted while its save is writing stays deleted: no files, no index row")
    func deleteDuringSave() async throws {
        let store = GatedBlobStore()
        let boards = Self.make(store)
        store.holdNextSnapshotWrite()
        let first = Task { await boards.save(Self.board) }
        await Self.until { store.isHolding }
        await boards.delete(Self.board)
        store.release()
        await first.value
        boards.changed(Self.board)
        await boards.flush()
        #expect(try await store.read(BlobBoardStorage.snapshotKey(Self.board)) == nil)
        #expect(try await store.read(BlobBoardStorage.ledgerKey(Self.board)) == nil)
        #expect(try await BlobBoardStorage(blobs: store).readIndex().isEmpty)
        #expect(await boards.list().isEmpty)
    }

    @Test("B4: flush waits for the save in flight and the re-save it owes; nothing writes after it returns")
    func flushWaitsForResave() async throws {
        let store = GatedBlobStore()
        let boards = Self.make(store)
        store.holdNextSnapshotWrite()
        let first = Task { await boards.save(Self.board) }
        await Self.until { store.isHolding }
        // A change during the save: it owes one more.
        await boards.save(Self.board)
        let flushed = Task { await boards.flush() }
        try? await Task.sleep(for: .milliseconds(10))
        store.release()
        await flushed.value
        let atFlush = store.snapshotWrites
        #expect(atFlush == 2, "the save and its re-save, both before flush returned")
        await first.value
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.snapshotWrites == atFlush, "nothing was left scheduled")
        #expect(try await BlobBoardStorage(blobs: store).readSnapshot(Self.board)?.revision == 2)
    }

    // MARK: - The cloud ledger

    @Test("B5: the cloud gets each row once by its number, a revised spoken row again (folded on read), rows keep their times, the cursor is the cloud's")
    func ledgerRowsByNumber() async throws {
        let cloud = Cloud()
        let store = MemoryBlobStore()
        let ledger = MemoryConversationLedger()
        let boards = Self.make(store, ledger: ledger, cloud: cloud)
        let spoken = UUID()
        try ledger.recordSpokenUserTurn(Self.scope, id: spoken, text: "What is")
        try ledger.recordReply(Self.scope, text: "Something.", islandIDs: [])
        try ledger.recordTurn(Self.scope, speaker: .agent, text: "A note.")
        await boards.save(Self.board)
        let firstTimes = ledger.rows(boardID: Self.board).map(\.at)
        #expect(cloud.ledgers[Self.board.uuidString]?.count == 3)

        try ledger.recordSpokenUserTurn(Self.scope, id: spoken, text: "What is a heap")
        try ledger.recordTurn(Self.scope, speaker: .user, text: "And a stack?")
        try? await Task.sleep(for: .milliseconds(5))
        await boards.save(Self.board)
        await boards.save(Self.board)

        let sent = try #require(cloud.ledgers[Self.board.uuidString])
        #expect(sent.count == 5, "three rows, the revised spoken row, the new row; a save with nothing new sends none")
        let events = try BlobBoardStorage.decodeLines(sent.map { try JSONEncoder().encode($0) + Data([0x0A]) }
            .reduce(Data(), +))
        let folded = BlobBoardStorage.rows(events, boardID: Self.board)
        #expect(folded.map(\.text) == ["What is a heap", "Something.", "A note.", "And a stack?"])
        #expect(folded.map(\.seq) == [1, 2, 3, 4])
        let ms = { (dates: [Date]) in dates.map { ($0.timeIntervalSince1970 * 1000).rounded() } }
        #expect(ms(Array(folded.prefix(3).map(\.at))) == ms(firstTimes), "rows keep the time they were written")
        let snapshot = try #require(try await BlobBoardStorage(blobs: store).readSnapshot(Self.board))
        #expect(snapshot.cloudLedgerSeq == 4)
        #expect(snapshot.cloudLedgerCursor == "5", "the cloud's own cursor after its last row")
    }

    // MARK: - Cloud refusals

    @Test("403 (a cloud quota) stops syncing that board for the session, traced once, never retried in a loop")
    func quotaStops() async throws {
        let cloud = Cloud()
        cloud.refusals = [.init(method: "PUT", status: 403, body: ["detail": "board limit reached"])]
        let boards = Self.make(MemoryBlobStore(), cloud: cloud)
        await boards.save(Self.board)
        let afterFirst = cloud.requests.count
        #expect(afterFirst == 1, "one PUT, refused")
        await boards.save(Self.board)
        await boards.save(Self.board)
        #expect(cloud.requests.count == afterFirst, "not asked again this session")
    }

    @Test("404 on a ledger append: the board is PUT (creating it), then the append is tried once more")
    func appendToMissingBoard() async throws {
        let cloud = Cloud()
        let ledger = MemoryConversationLedger()
        try ledger.recordTurn(Self.scope, speaker: .user, text: "Hello there, how are you?")
        cloud.refusals = [.init(method: "POST", status: 404, body: ["detail": "board not found"])]
        let boards = Self.make(MemoryBlobStore(), ledger: ledger, cloud: cloud)
        await boards.save(Self.board)
        let calls = cloud.requests.map { "\($0.method) \($0.ifMatch ?? "-")" }
        #expect(calls == ["PUT -", "POST -", "PUT -", "POST -"], "\(calls)")
        #expect(cloud.ledgers[Self.board.uuidString]?.count == 1)
    }

    @Test("429 with Retry-After: the write is tried once more after it; a second 429 is left for the next save")
    func busyRetriesOnce() async throws {
        let cloud = Cloud()
        cloud.refusals = [.init(method: "PUT", status: 429, body: ["detail": "busy"], retryAfter: "0")]
        let boards = Self.make(MemoryBlobStore(), cloud: cloud)
        await boards.save(Self.board)
        #expect(cloud.requests.map(\.method) == ["PUT", "PUT"])
        #expect(cloud.boards[Self.board.uuidString] != nil, "stored on the retry")

        let busy = Cloud()
        busy.refusals = [.init(method: "PUT", status: 429, body: [:], retryAfter: "0"),
                         .init(method: "PUT", status: 429, body: [:], retryAfter: "0")]
        let other = Self.make(MemoryBlobStore(), cloud: busy)
        await other.save(Self.board)
        #expect(busy.requests.map(\.method) == ["PUT", "PUT"], "two tries, then left")
        await other.save(Self.board)
        #expect(busy.boards[Self.board.uuidString] != nil, "the next save stores it")
    }

    @Test("the ledger cursor is sent back percent-escaped")
    func cursorEscaped() async throws {
        final class Paged: HTTPClient, @unchecked Sendable {
            private let lock = NSLock()
            private var _queries: [String] = []
            var queries: [String] { lock.withLock { _queries } }
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                let query = request.url.query(percentEncoded: true) ?? ""
                let first = lock.withLock { () -> Bool in
                    _queries.append(query)
                    return _queries.count == 1
                }
                let body: JSONValue = first
                    ? ["rows": .array([]), "next_cursor": "a b&c=d"]
                    : ["rows": .array([]), "next_cursor": .null]
                return HTTPResponse(status: 200, body: try JSONEncoder().encode(body))
            }
        }
        let http = Paged()
        _ = try await CloudBoardStore(http: http, base: { "https://cloud.test" }).ledger(Self.board)
        #expect(http.queries.last?.contains("after=a%20b%26c%3Dd") == true, "\(http.queries)")
    }

    // MARK: - One device per board

    @Test("claims: this device holds a free board; a board another device holds is read-only and never synced")
    func claimsAndReadOnly() async throws {
        let cloud = Cloud()
        let boards = Self.make(MemoryBlobStore(), cloud: cloud, device: Self.device)
        var told: [(BoardSyncState, String?)] = []
        boards.onSyncState = { _, state, holder in told.append((state, holder)) }

        #expect(await boards.claim(Self.board) == .editing(cloudNewer: false))
        #expect(cloud.claims[Self.board.uuidString]?.device == "web-1")
        await boards.save(Self.board)
        #expect(cloud.boards[Self.board.uuidString]?.revision == 1, "the holder's save is synced")

        let other = UUID(uuidString: "E2000000-0000-4000-8000-0000000000E2")!
        cloud.claims[other.uuidString] = ("mac-1", "Mac")
        #expect(await boards.claim(other) == .heldElsewhere(holder: "Mac"))
        #expect(boards.isReadOnly(other))
        let before = cloud.requests.count
        await boards.save(other)
        #expect(cloud.requests.count == before, "nothing of a board another device holds is sent")
        #expect(told.map(\.0) == [.editing, .heldElsewhere])
        #expect(told.last?.1 == "Mac")
    }

    @Test("a write refused with 423 makes the board read-only and names the holder; take over makes it editable again")
    func refusedWriteThenTakeOver() async throws {
        let cloud = Cloud()
        let boards = Self.make(MemoryBlobStore(), cloud: cloud, device: Self.device)
        #expect(await boards.claim(Self.board) == .editing(cloudNewer: false))
        await boards.save(Self.board)
        // The Mac takes the board over.
        cloud.claims[Self.board.uuidString] = ("mac-1", "Mac")
        await boards.save(Self.board)
        #expect(boards.isReadOnly(Self.board))
        #expect(boards.state(Self.board)?.holder == "Mac")
        #expect(cloud.boards[Self.board.uuidString]?.revision == 1, "the refused write changed nothing")

        // This device takes it back; the cloud is not newer than what it synced.
        #expect(await boards.claim(Self.board, takeOver: true) == .editing(cloudNewer: false))
        #expect(!boards.isReadOnly(Self.board))
        await boards.save(Self.board)
        #expect(cloud.boards[Self.board.uuidString]?.revision == 2)
    }

    @Test("a claim reports a cloud copy newer than the one this device last synced")
    func claimSeesNewerCloud() async throws {
        let cloud = Cloud()
        let store = MemoryBlobStore()
        let boards = Self.make(store, cloud: cloud, device: Self.device)
        _ = await boards.claim(Self.board)
        await boards.save(Self.board)
        await boards.release(Self.board)
        #expect(cloud.claims[Self.board.uuidString] == nil, "released")
        // Another device saves it twice meanwhile.
        cloud.boards[Self.board.uuidString]?.revision = 3
        #expect(await boards.claim(Self.board) == .editing(cloudNewer: true))
    }

    @Test("413 (too large) stops syncing that board for the session and says so")
    func tooLargeStops() async throws {
        let cloud = Cloud()
        cloud.refusals = [.init(method: "PUT", status: 413, body: ["detail": "body larger than 5242880 bytes",
                                                                   "reason": "too_large"])]
        let boards = Self.make(MemoryBlobStore(), cloud: cloud, device: Self.device)
        var told: [BoardSyncState] = []
        boards.onSyncState = { _, state, _ in told.append(state) }
        await boards.save(Self.board)
        let afterFirst = cloud.requests.count
        await boards.save(Self.board)
        #expect(cloud.requests.count == afterFirst, "not sent again this session")
        #expect(told == [.tooLarge])
    }

    @Test("a save that does not reach the cloud says so; the next one that does says editing again")
    func uploadFailedThenRecovers() async throws {
        let cloud = Cloud()
        cloud.refusals = [.init(method: "PUT", status: 502, body: ["detail": "board store unavailable"])]
        let boards = Self.make(MemoryBlobStore(), cloud: cloud, device: Self.device)
        var told: [BoardSyncState] = []
        boards.onSyncState = { _, state, _ in told.append(state) }
        await boards.save(Self.board)
        await boards.save(Self.board)
        #expect(told == [.uploadFailed, .editing])
        #expect(cloud.boards[Self.board.uuidString] != nil)
    }
}
