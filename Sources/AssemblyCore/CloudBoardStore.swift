import Foundation
import Base

/// One device works on a board at a time; writes carry `X-Board-Device` and get 423 while another
/// holds it. Cursors are opaque, sent back percent-escaped. The host adds the bearer.
public struct CloudBoardStore: Sendable {
    public struct Meta: Equatable, Sendable {
        public var boardID: UUID
        public var title: String
        public var revision: Int
        public var updatedAt: String
        /// Set while anyone with the link can view the board.
        public var publicSlug: String? = nil
        /// The slug of the shared board this one was copied from.
        public var copiedFrom: String? = nil
    }

    /// A shared board as anyone with its link reads it.
    public struct PublicBoard: Sendable {
        public var snapshot: BoardSnapshot
        public var ledger: [JournalEvent]
        /// The owner's name, else email; nil when the cloud does not say.
        public var sharedBy: String? = nil
    }

    public enum CopyResult: Equatable, Sendable {
        case copied
        /// The account already holds a copy of that link.
        case alreadyCopied(UUID)
    }

    public enum ClaimResult: Equatable, Sendable {
        /// `revision` `nil`: none stored yet.
        case held(revision: Int?)
        case heldElsewhere(holder: String)
    }

    public enum PutResult: Equatable, Sendable {
        case saved(Meta)
        case conflict(current: Int?)
    }

    public struct Failure: Error, Equatable, LocalizedError {
        public var what: String
        public var status: Int
        public var body: String
        public var retryAfter: Double?
        public var errorDescription: String? { "\(what): HTTP \(status) \(body.prefix(200))" }
        /// Retrying will not help: stop syncing that board this session.
        public var isQuota: Bool { status == 403 }
        public var isBusy: Bool { status == 429 }
        public var isNotFound: Bool { status == 404 }
        public var isTooLarge: Bool { status == 413 }
        public var isClaimed: Bool { status == 423 }
        /// From a 423, or a refused claim's 409.
        public var holder: String {
            struct Body: Decodable { var name: String? }
            let name = (try? JSONDecoder().decode(Body.self, from: Data(body.utf8)))?.name ?? ""
            return name.isEmpty ? "another device" : name
        }

        public init(what: String, status: Int, body: String, retryAfter: Double? = nil) {
            self.what = what
            self.status = status
            self.body = body
            self.retryAfter = retryAfter
        }
    }

    /// The cloud's caps on one ledger append.
    public static let maxRowsPerAppend = 1000
    public static let maxAppendBytes = 256 * 1024

    let http: any HTTPClient
    let base: @Sendable () -> String
    public var device: BoardDevice?
    public static let timeout: TimeInterval = 20

    /// `base` may end with or without `/v1`; read on every call.
    public init(http: any HTTPClient, base: @escaping @Sendable () -> String, device: BoardDevice? = nil) {
        self.http = http
        self.base = base
        self.device = device
    }

    var deviceHeaders: [String: String] {
        guard let device else { return [:] }
        return ["X-Board-Device": device.id]
    }

    func url(_ path: String, under prefix: String = "/v1/boards") throws -> URL {
        var origin = base().trimmingCharacters(in: .whitespacesAndNewlines)
        while origin.hasSuffix("/") { origin.removeLast() }
        if origin.hasSuffix("/v1") { origin.removeLast(3) }
        guard let url = URL(string: origin + prefix + path) else {
            throw Failure(what: "board url", status: 0, body: origin)
        }
        return url
    }

    func request(_ method: String, _ path: String, body: Data? = nil, contentType: String? = nil,
                 headers: [String: String] = [:], under prefix: String = "/v1/boards") throws -> HTTPRequest {
        var request = HTTPRequest(url: try url(path, under: prefix), method: method)
        request.timeoutInterval = Self.timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.body = body
        return request
    }

    static func path(_ id: UUID) -> String { "/" + id.uuidString }

    struct MetaWire: Decodable {
        var id: String
        var title: String?
        var revision: Int
        var updated_at: String?
        var public_slug: String?
        var copied_from: String?

        var meta: Meta? {
            guard let boardID = UUID(uuidString: id) else { return nil }
            return Meta(boardID: boardID, title: title ?? "", revision: revision, updatedAt: updated_at ?? "",
                        publicSlug: public_slug, copiedFrom: copied_from)
        }
    }

    // MARK: Calls

    public func list() async throws -> [Meta] {
        struct Body: Decodable { var boards: [MetaWire] }
        let response = try await http.send(try request("GET", ""))
        guard response.status == 200 else { throw failure("GET /v1/boards", response) }
        // A non-UUID board id is another client's.
        return try JSONDecoder().decode(Body.self, from: response.body).boards.compactMap(\.meta)
    }

    public func get(_ id: UUID) async throws -> (meta: Meta, snapshot: BoardSnapshot)? {
        struct Body: Decodable {
            var id: String
            var title: String?
            var revision: Int
            var updated_at: String?
            var public_slug: String?
            var snapshot: BoardSnapshot
        }
        let response = try await http.send(try request("GET", Self.path(id)))
        if response.status == 404 { return nil }
        guard response.status == 200 else { throw failure("GET /v1/boards/{id}", response) }
        let body = try JSONDecoder().decode(Body.self, from: response.body)
        let meta = Meta(boardID: id, title: body.title ?? body.snapshot.title, revision: body.revision,
                        updatedAt: body.updated_at ?? "", publicSlug: body.public_slug)
        return (meta, body.snapshot)
    }

    /// Shares the board by link or stops sharing; returns the link's slug, nil when private.
    public func setVisibility(_ id: UUID, public isPublic: Bool) async throws -> String? {
        struct Body: Encodable { var `public`: Bool }
        struct Answer: Decodable { var public_slug: String? }
        let response = try await http.send(try request("PUT", Self.path(id) + "/visibility",
                                                       body: try JSONEncoder().encode(Body(public: isPublic)),
                                                       contentType: "application/json"))
        guard response.status == 200 else { throw failure("PUT /v1/boards/{id}/visibility", response) }
        return try JSONDecoder().decode(Answer.self, from: response.body).public_slug
    }

    /// With no title the cloud keeps the one it holds.
    public func put(_ snapshot: BoardSnapshot, ifMatch: Int?) async throws -> PutResult {
        struct Body: Encodable {
            var title: String?
            var snapshot: BoardSnapshot
        }
        let title: String? = snapshot.title.isEmpty && !snapshot.titledByPerson ? nil : snapshot.title
        let data = try BlobBoardStorage.snapshotEncoder().encode(Body(title: title, snapshot: snapshot))
        var headers = deviceHeaders
        if let ifMatch { headers["If-Match"] = "\"\(ifMatch)\"" }
        let response = try await http.send(try request("PUT", Self.path(snapshot.boardID), body: data,
                                                       contentType: "application/json", headers: headers))
        switch response.status {
        case 200, 201:
            let wire = try JSONDecoder().decode(MetaWire.self, from: response.body)
            guard let meta = wire.meta else { throw failure("PUT /v1/boards/{id}", response) }
            return .saved(meta)
        case 409, 412:
            struct Conflict: Decodable { var revision: Int? }
            let current = (try? JSONDecoder().decode(Conflict.self, from: response.body))?.revision
                ?? response.value(forHTTPHeaderField: "ETag").flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "W/\""))) }
            return .conflict(current: current)
        default:
            throw failure("PUT /v1/boards/{id}", response)
        }
    }

    /// Split to the cloud's caps; throws on the first refusal. `sent` is told each request's rows once the cloud has them.
    @discardableResult
    public func appendLedger(_ id: UUID, rows: [JournalEvent],
                             sent: @Sendable (_ rows: ArraySlice<JournalEvent>, _ cursor: String?) async -> Void = { _, _ in })
        async throws -> String? {
        var cursor: String?
        let encoder = BlobBoardStorage.ledgerEncoder()
        var start = rows.startIndex
        while start < rows.endIndex {
            var body = Data()
            var end = start
            while end < rows.endIndex, end - start < Self.maxRowsPerAppend {
                var line = try encoder.encode(rows[end])
                line.append(0x0A)
                if end > start, body.count + line.count > Self.maxAppendBytes { break }
                body.append(line)
                end += 1
            }
            let response = try await http.send(try request("POST", Self.path(id) + "/ledger", body: body,
                                                           contentType: "application/x-ndjson", headers: deviceHeaders))
            guard (200..<300).contains(response.status) else { throw failure("POST /v1/boards/{id}/ledger", response) }
            struct Answer: Decodable { var cursor: JSONValue? }
            let answer = try? JSONDecoder().decode(Answer.self, from: response.body)
            cursor = answer?.cursor.flatMap(Self.cursorText) ?? cursor
            await sent(rows[start..<end], cursor)
            start = end
        }
        return cursor
    }

    /// `takeOver` wins even while another device holds it. Needs a `device`.
    public func claim(_ id: UUID, takeOver: Bool = false) async throws -> ClaimResult {
        guard let device else { throw Failure(what: "POST /v1/boards/{id}/claim", status: 0, body: "no device") }
        struct Body: Encodable { var device: String; var name: String; var takeOver: Bool }
        let data = try JSONEncoder().encode(Body(device: device.id, name: device.name, takeOver: takeOver))
        let response = try await http.send(try request("POST", Self.path(id) + "/claim", body: data,
                                                       contentType: "application/json"))
        switch response.status {
        case 200:
            struct Answer: Decodable { var revision: Int? }
            return .held(revision: (try? JSONDecoder().decode(Answer.self, from: response.body))?.revision)
        case 409:
            return .heldElsewhere(holder: failure("claim", response).holder)
        default:
            throw failure("POST /v1/boards/{id}/claim", response)
        }
    }

    public func release(_ id: UUID) async throws {
        guard device != nil else { return }
        let response = try await http.send(try request("DELETE", Self.path(id) + "/claim", headers: deviceHeaders))
        guard (200..<300).contains(response.status) else { throw failure("DELETE /v1/boards/{id}/claim", response) }
    }

    /// The cloud writes it as a string or a number.
    static func cursorText(_ value: JSONValue) -> String? {
        switch value {
        case let .string(text): return text
        case let .number(number): return number.rounded() == number ? String(Int64(number)) : String(number)
        default: return nil
        }
    }

    /// Rows that are not journal rows are skipped.
    public func ledger(_ id: UUID, pageLimit: Int = 1000) async throws -> (events: [JournalEvent], cursor: String?) {
        let read = try await pages("GET /v1/boards/{id}/ledger") { after in
            try request("GET", Self.path(id) + "/ledger?limit=\(pageLimit)" + (after.map { "&after=" + Self.escapeQueryValue($0) } ?? ""))
        }
        guard let read else { throw Failure(what: "GET /v1/boards/{id}/ledger", status: 404, body: "") }
        return (read.events, read.cursor)
    }

    /// No sign-in needed; `nil` when the link is not shared.
    public func publicBoard(_ slug: String) async throws -> PublicBoard? {
        struct First: Decodable { var title: String?; var snapshot: BoardSnapshot; var shared_by: String? }
        var first: First?
        let read = try await pages("GET /v1/public/{slug}", first: { first = try JSONDecoder().decode(First.self, from: $0) }) { after in
            try request("GET", "/" + Self.escapeQueryValue(slug) + (after.map { "?after=" + Self.escapeQueryValue($0) } ?? ""),
                        under: "/v1/public")
        }
        guard let read, var snapshot = first?.snapshot else { return nil }
        if let title = first?.title, !title.isEmpty { snapshot.title = title }
        return PublicBoard(snapshot: snapshot, ledger: read.events, sharedBy: first?.shared_by)
    }

    /// One request: the cloud keeps the board and its conversation together, or neither.
    public func copyPublicBoard(_ slug: String, snapshot: BoardSnapshot, ledger: [JournalEvent]) async throws -> CopyResult {
        struct Body: Encodable {
            var board_id: String
            var title: String?
            var snapshot: BoardSnapshot
            var ledger: [JSONValue]
        }
        let rows = try ledger.map { try JSONDecoder().decode(JSONValue.self, from: BlobBoardStorage.ledgerEncoder().encode($0)) }
        let data = try BlobBoardStorage.snapshotEncoder().encode(Body(
            board_id: snapshot.boardID.uuidString, title: snapshot.title.isEmpty ? nil : snapshot.title,
            snapshot: snapshot, ledger: rows))
        let response = try await http.send(try request("POST", "/" + Self.escapeQueryValue(slug) + "/copy", body: data,
                                                       contentType: "application/json", under: "/v1/public"))
        switch response.status {
        case 200, 201:
            return .copied
        case 409:
            struct Conflict: Decodable { var board_id: String? }
            if let id = (try? JSONDecoder().decode(Conflict.self, from: response.body))?.board_id.flatMap(UUID.init(uuidString:)) {
                return .alreadyCopied(id)
            }
            throw failure("POST /v1/public/{slug}/copy", response)
        default:
            throw failure("POST /v1/public/{slug}/copy", response)
        }
    }

    /// Follows `next_cursor`; `nil` when the first page is a 404. `first` reads the first page's whole body.
    private func pages(_ what: String, first: (Data) throws -> Void = { _ in },
                       _ page: (_ after: String?) throws -> HTTPRequest) async throws -> (events: [JournalEvent], cursor: String?)? {
        struct Page: Decodable {
            struct Row: Decodable { var cursor: JSONValue; var row: JSONValue }
            var rows: [Row]
            var next_cursor: JSONValue?
        }
        var events: [JournalEvent] = []
        var after: String?
        var last: String?
        let decoder = BlobBoardStorage.ledgerDecoder()
        let encoder = JSONEncoder()
        for index in 0..<1000 {
            let response = try await http.send(try page(after))
            if index == 0, response.status == 404 { return nil }
            guard response.status == 200 else { throw failure(what, response) }
            if index == 0 { try first(response.body) }
            let body = try JSONDecoder().decode(Page.self, from: response.body)
            for row in body.rows {
                last = Self.cursorText(row.cursor) ?? last
                if let data = try? encoder.encode(row.row), let event = try? decoder.decode(JournalEvent.self, from: data) {
                    events.append(event)
                }
            }
            guard let next = body.next_cursor.flatMap(Self.cursorText) else { break }
            after = next
        }
        return (events, last)
    }

    static func escapeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    func failure(_ what: String, _ response: HTTPResponse) -> Failure {
        Failure(what: what, status: response.status, body: String(decoding: response.body.prefix(300), as: UTF8.self),
                retryAfter: response.value(forHTTPHeaderField: "Retry-After")
                    .flatMap { Double($0.trimmingCharacters(in: .whitespaces)) })
    }
}
