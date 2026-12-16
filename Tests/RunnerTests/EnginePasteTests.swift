import Foundation
import Testing
import Base
import RuntimeCore
@testable import AssemblyCore

/// url-paste plan, phase 3: `CoreEvent.paste` in the web core.
@Suite("Engine: pasted links and text")
@MainActor
struct EnginePasteTests {
    static let article: String = {
        var text = "Attention Is All You Need\n\nAbstract\nThe dominant sequence transduction models are recurrent."
        text += "\n\n1 Introduction\n" + String(repeating: "Transformers replace recurrence with attention. ", count: 60)
        text += "\n\n7 Conclusion\nWe presented the Transformer, based solely on attention."
        return text
    }()

    /// Answers `/v1/sources/read` with `reply` (a JSON body, or a status with no body), once `release` is
    /// called when `gated`.
    final class ReaderHTTP: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [HTTPRequest] = []
        private var released = false
        let status: Int
        let body: [String: Any]
        let gated: Bool
        init(status: Int = 200, body: [String: Any] = [:], gated: Bool = false) {
            self.status = status; self.body = body; self.gated = gated
        }
        var requests: [HTTPRequest] { lock.withLock { _requests } }
        func release() { lock.withLock { released = true } }
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            lock.withLock { _requests.append(request) }
            guard request.url.path == "/v1/sources/read" else {
                Issue.record("unexpected HTTP call to \(request.url)")
                return HTTPResponse(status: 599)
            }
            while gated, !lock.withLock({ released }) { try? await Task.sleep(for: .milliseconds(5)) }
            return HTTPResponse(status: status, body: try JSONSerialization.data(withJSONObject: body))
        }
    }

    static func engine(http: ReaderHTTP, models: CoreParityTests.CannedModels) -> BicycleEngine {
        CoreParityTests.useTemporarySupport()
        return CoreAssembler.make(capabilities: CoreParityTests.capabilities(models: models, http: http))
    }

    /// The card's fields, from its last `board` mint or update.
    static func card(_ commands: [CoreCommand], islandID: String) -> [String: Any] {
        var text: String?
        for command in commands {
            guard case let .board(board) = command else { continue }
            switch board {
            case let .mintIsland(_, id, type, _, document, _, _, _) where id == islandID:
                #expect(type == "pasted-text")
                text = document?.text
            case let .updateDocument(_, id, _, document) where id == islandID:
                text = document.text
            default: break
            }
        }
        guard let data = text?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// Pastes `url`, waits for its read, and returns the paste and the commands so far.
    static func pasteLink(_ engine: BicycleEngine, board: UUID, url: String) async -> (PastedItem, [CoreCommand]) {
        let task = await engine.paste(boardID: board, kind: "link", text: url)
        await task?.value
        let item = engine.pastes.items(board: board).last!
        let commands = await CoreParityTests.collect(engine, seconds: 0.3, done: { _ in false })
        return (item, commands)
    }

    @Test("a document: pass 1 is the paste's content, the card is read, the source record is held, the turn's prompt has pass 1")
    func document() async throws {
        let board = UUID()
        let url = "https://example.com/attention-\(board.uuidString.prefix(6))"
        let http = ReaderHTTP(body: ["status": "document", "kind": "article", "title": "Attention Is All You Need",
                                     "text": Self.article, "final_url": url, "characters": Self.article.count,
                                     "truncated": false])
        let models = CoreParityTests.CannedModels(reply: "It introduces the Transformer.")
        let engine = Self.engine(http: http, models: models)
        await engine.handle(.start(StartConfig()))
        let (item, commands) = await Self.pasteLink(engine, board: board, url: url)

        let request = try #require(http.requests.first)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString.hasSuffix("/v1/sources/read"))
        let sent = try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: String]
        #expect(sent == ["url": url])

        let passOne = DocumentText.passOne(title: "Attention Is All You Need", text: Self.article)
        guard case let .read(title, text, via)? = PastedContentStore.shared.content(islandID: item.islandID) else {
            Issue.record("the paste was not read"); return
        }
        #expect(title == "Attention Is All You Need")
        #expect(text == passOne)
        #expect(via == PastedContent.documentVia(characters: Self.article.count))
        #expect(SourceRecordStore.shared.record(board: board) != nil)
        #expect(DocumentSourceStore.shared.document(board: board)?.passOne == passOne)

        let card = Self.card(commands, islandID: item.islandID)
        #expect(card["state"] as? String == "read")
        #expect(card["url"] as? String == url)
        #expect(card["title"] as? String == "Attention Is All You Need")
        #expect(card["characters"] as? Int == Self.article.count)

        await engine.handle(.userText(text: "What is this paper about?", boardID: board))
        _ = await CoreParityTests.collect(engine, done: CoreParityTests.turnOver)
        await engine.finish()
        let body = models.replyCalls.first.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(body.contains("The user pasted a link: https:"), "the link line (its slashes are JSON-escaped in the body)")
        #expect(body.contains("Opening (the abstract or the first page)"), "the prompt carries pass 1")
        #expect(body.contains("We presented the Transformer"), "pass 1's conclusion")
    }

    @Test("a truncated document's card is partial")
    func partialDocument() async throws {
        let board = UUID()
        let http = ReaderHTTP(body: ["status": "document", "kind": "pdf", "title": "Long", "text": Self.article,
                                     "characters": Self.article.count * 10, "truncated": true])
        let engine = Self.engine(http: http, models: CoreParityTests.CannedModels(reply: "ok"))
        let (item, commands) = await Self.pasteLink(engine, board: board, url: "https://example.com/long.pdf")
        await engine.finish()
        #expect(Self.card(commands, islandID: item.islandID)["state"] as? String == "partial")
    }

    @Test("not a document: the page's first 2,000 characters, via the page")
    func notDocument() async throws {
        let board = UUID()
        let page = String(repeating: "Sign up for our app. ", count: 200)
        let http = ReaderHTTP(body: ["status": "not_document", "title": "Landing", "text": page])
        let engine = Self.engine(http: http, models: CoreParityTests.CannedModels(reply: "ok"))
        let (item, commands) = await Self.pasteLink(engine, board: board, url: "https://example.com/landing")
        await engine.finish()
        #expect(PastedContentStore.shared.content(islandID: item.islandID)
                == .read(title: "Landing", text: String(page.prefix(2_000)), via: "the page"))
        let card = Self.card(commands, islandID: item.islandID)
        #expect(card["state"] as? String == "not_document")
        #expect(SourceRecordStore.shared.record(board: board) == nil)
    }

    @Test("unreadable, and an HTTP failure: the paste is unreadable with the reason")
    func unreadable() async throws {
        let board = UUID()
        let http = ReaderHTTP(body: ["status": "unreadable", "reason": "no text layer"])
        let engine = Self.engine(http: http, models: CoreParityTests.CannedModels(reply: "ok"))
        let (item, commands) = await Self.pasteLink(engine, board: board, url: "https://example.com/scan.pdf")
        #expect(PastedContentStore.shared.content(islandID: item.islandID) == .unreadable("no text layer"))
        let card = Self.card(commands, islandID: item.islandID)
        #expect(card["state"] as? String == "unreadable")
        #expect(card["reason"] as? String == "no text layer")
        await engine.finish()

        let failing = ReaderHTTP(status: 502)
        let other = Self.engine(http: failing, models: CoreParityTests.CannedModels(reply: "ok"))
        let (failed, failedCommands) = await Self.pasteLink(other, board: UUID(), url: "https://example.com/down")
        await other.finish()
        #expect(PastedContentStore.shared.content(islandID: failed.islandID) == .unreadable("the reader answered 502"))
        #expect(Self.card(failedCommands, islandID: failed.islandID)["state"] as? String == "unreadable")
    }

    @Test("a text paste: no fetch, the card shows the text, the prompt carries it")
    func text() async throws {
        let board = UUID()
        let http = ReaderHTTP()
        let models = CoreParityTests.CannedModels(reply: "ok")
        let engine = Self.engine(http: http, models: models)
        await engine.handle(.start(StartConfig()))
        await engine.handle(.paste(boardID: board, kind: "text", text: "  heaps keep the smallest on top  "))
        let item = try #require(engine.pastes.items(board: board).first)
        await engine.handle(.userText(text: "Explain this.", boardID: board))
        let commands = await CoreParityTests.collect(engine, done: CoreParityTests.turnOver)
        await engine.finish()
        #expect(http.requests.isEmpty)
        #expect(Self.card(commands, islandID: item.islandID)["text"] as? String == "heaps keep the smallest on top")
        let body = models.replyCalls.first.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(body.contains("The user pasted this text:"))
    }

    @Test("a turn waits for a link still being read: released by the reply")
    func holdReleasedByReply() async throws {
        let board = UUID()
        let http = ReaderHTTP(body: ["status": "not_document", "title": "Page", "text": "Short page."], gated: true)
        let engine = Self.engine(http: http, models: CoreParityTests.CannedModels(reply: "ok"))
        engine.pasteTurnWait = .seconds(3)
        _ = await engine.paste(boardID: board, kind: "link", text: "https://example.com/slow")
        #expect(engine.pastes.isReading(board: board))
        Task { try? await Task.sleep(for: .milliseconds(200)); http.release() }
        let started = ContinuousClock.now
        await engine.waitForPasteReads(boardID: board)
        let waited = ContinuousClock.now - started
        #expect(!engine.pastes.isReading(board: board))
        #expect(waited >= .milliseconds(150) && waited < .seconds(2), "released by the reply, waited \(waited)")
        await engine.finish()
    }

    @Test("a turn waits for a link still being read: released by the timeout")
    func holdReleasedByTimeout() async throws {
        let board = UUID()
        let http = ReaderHTTP(body: ["status": "not_document", "text": "x"], gated: true)
        let engine = Self.engine(http: http, models: CoreParityTests.CannedModels(reply: "ok"))
        engine.pasteTurnWait = .milliseconds(300)
        _ = await engine.paste(boardID: board, kind: "link", text: "https://example.com/never")
        let started = ContinuousClock.now
        await engine.waitForPasteReads(boardID: board)
        let waited = ContinuousClock.now - started
        #expect(engine.pastes.isReading(board: board), "still reading after the timeout")
        #expect(waited >= .milliseconds(280) && waited < .seconds(2), "released by the timeout, waited \(waited)")
        http.release()
        await engine.finish()
    }
}
