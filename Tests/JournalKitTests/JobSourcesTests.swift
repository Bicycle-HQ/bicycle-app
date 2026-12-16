import AppKit
import CoreText
import Foundation
import Testing
import Base
import KnowledgeBase
import Work
import GRDB
@testable import JournalKit

// After a job, every cited or fetched source is saved in full under the board and indexed as `source`, with no model call. The fetcher is a fake.

final class FakeSourceFetcher: @unchecked Sendable {
    private let lock = NSLock()
    private let pages: [String: Result<FetchedSource, Error>]
    private var asked: [String] = []
    init(_ pages: [String: Result<FetchedSource, Error>]) { self.pages = pages }
    var requested: [String] { lock.lock(); defer { lock.unlock() }; return asked }

    struct Refused: Error, LocalizedError {
        let status: Int
        var errorDescription: String? { "HTTP \(status)" }
    }

    private func record(_ url: URL) {
        lock.lock(); asked.append(url.absoluteString); lock.unlock()
    }

    func fetch(_ url: URL) async throws -> FetchedSource {
        record(url)
        guard let page = pages[url.absoluteString] else { throw Refused(status: 404) }
        return try page.get()
    }
}

struct JobSourcesTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-00000000500C")!
    static let finished = Date(timeIntervalSince1970: 1_790_000_000)

    static let longArticle = (1...400).map { "Paragraph \($0) explains how the echo canceller adapts its filter." }
        .joined(separator: "\n\n")

    static func html(title: String, body: String) -> FetchedSource {
        let page = """
        <!doctype html><html><head><title>\(title)</title>
        <style>body { color: red; }</style><script>var tracking = "do not keep";</script></head>
        <body><nav>Menu</nav><h1>\(title)</h1><p>\(body.replacingOccurrences(of: "\n\n", with: "</p><p>"))</p>
        <p>Fish &amp; chips &lt;3 &#8212; done&nbsp;now.</p></body></html>
        """
        return FetchedSource(data: Data(page.utf8), mimeType: "text/html")
    }

    /// A lookup transcript with one WebFetch call and its result.
    static func transcript(url: String, result: String, in directory: URL) throws -> String {
        let use: [String: Any] = [
            "type": "assistant", "uuid": "a1", "parentUuid": "u0",
            "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "toolu_1", "name": "WebFetch",
                 "input": ["url": url, "prompt": "Summarise the paper"]],
            ]],
        ]
        let short: [String: Any] = [
            "type": "user", "uuid": "u1", "parentUuid": "a1",
            "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "toolu_1", "content": "Short summary."],
            ]],
        ]
        let use2: [String: Any] = [
            "type": "assistant", "uuid": "a2", "parentUuid": "u1",
            "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "toolu_2", "name": "WebFetch", "input": ["url": url, "prompt": "Everything"]],
            ]],
        ]
        let long: [String: Any] = [
            "type": "user", "uuid": "u2", "parentUuid": "a2",
            "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "toolu_2", "content": [["type": "text", "text": result]]],
            ]],
        ]
        let lines = try [use, short, use2, long].map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("session.jsonl")
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    struct Rig {
        let journal: Journal
        let index: BoardRetrievalIndex
        let runner: FakeArchivistRunner
        let fetcher: FakeSourceFetcher
        let archivist: Archivist
        let directory: URL
    }

    static func rig(answers: [String] = [], repoPath: String?, transcript: String? = nil,
                    pages: [String: Result<FetchedSource, Error>]) throws -> Rig {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        let runner = FakeArchivistRunner(answers: answers)
        let fetcher = FakeSourceFetcher(pages)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sources-\(UUID().uuidString)", isDirectory: true)
        let archivist = Archivist(
            enabled: { true },
            plan: { _ in ArchivistPlan(harness: .claude, model: "m", repoPath: repoPath) },
            documents: journal, index: index,
            transcriptPath: { _, _ in transcript },
            runner: { runner.run($0) }, directory: directory,
            fetchSource: { try await fetcher.fetch($0) },
            trace: { _ in })
        return Rig(journal: journal, index: index, runner: runner, fetcher: fetcher, archivist: archivist,
                   directory: directory)
    }

    static func lookup(_ id: String, memories: [BoardMemory], repoPath: String?) -> BackgroundJobResult {
        BackgroundJobResult(boardID: board, jobID: id, brief: "Research the echo canceller", sessionID: "s1",
                            repoPath: repoPath, finishedAt: finished,
                            content: .lookup(LookupAnswer(spoken: "Done.", detail: "Found it.",
                                                                 memories: memories)))
    }

    /// Takes the directory, not the rig: reflecting the rig in a failed expectation overflows the stack.
    static func saved(_ directory: URL, _ reference: String) -> String? {
        let file = directory.appendingPathComponent(Self.board.uuidString)
            .appendingPathComponent("sources")
            .appendingPathComponent(SourceKeeper.fileName(for: reference))
        return try? String(contentsOf: file, encoding: .utf8)
    }

    // MARK: - Parsing

    @Test("WebFetch calls are read from a transcript with their results")
    func toolCallsFromTranscript() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.transcript(url: "https://example.org/paper", result: "The whole paper.", in: directory)
        let calls = TrajectoryToolCalls.parse(jsonl: try String(contentsOfFile: path, encoding: .utf8))
        #expect(calls.map(\.name) == ["WebFetch", "WebFetch"])
        #expect(calls.map(\.url) == ["https://example.org/paper", "https://example.org/paper"])
        #expect(calls.map(\.result) == ["Short summary.", "The whole paper."])
    }

    @Test("HTML becomes readable text: title kept, scripts and styles gone, entities decoded")
    func htmlToText() throws {
        let page = Self.html(title: "Echo cancellation notes", body: "The filter adapts.")
        let readable = try #require(SourceText.readable(page.data, mimeType: page.mimeType,
                                                        url: URL(string: "https://example.com/aec")))
        #expect(readable.title == "Echo cancellation notes")
        #expect(readable.text.contains("The filter adapts."))
        #expect(readable.text.contains("Fish & chips <3 \u{2014} done now."))
        #expect(!readable.text.contains("tracking"))
        #expect(!readable.text.contains("color: red"))
        #expect(!readable.text.contains("<p>"))
    }

    @Test("a PDF goes through PDFKit")
    func pdfToText() throws {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "The ring buffer holds four seconds.",
            attributes: [.font: NSFont.systemFont(ofSize: 14)]))
        context.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(line, context)
        context.endPDFPage()
        context.closePDF()
        let readable = try #require(SourceText.readable(data as Data, mimeType: "application/pdf",
                                                        url: URL(string: "https://example.com/paper.pdf")))
        #expect(readable.text.contains("ring buffer holds four seconds"))
    }

    // MARK: - Keeping sources

    @Test("a board with no project folder still saves its sources in full; the fetch failure falls back to the trajectory")
    func noFolderSavesSourcesWithFallback() async throws {
        let transcriptDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("tr-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: transcriptDirectory) }
        let blocked = "https://blocked.example.org/paper"
        let trajectoryText = "Full text as the agent read it. " + String(repeating: "More of the paper. ", count: 200)
        let transcript = try Self.transcript(url: blocked, result: trajectoryText, in: transcriptDirectory)
        let rig = try Self.rig(repoPath: nil, transcript: transcript, pages: [
            "https://example.com/aec": .success(Self.html(title: "Echo cancellation notes", body: Self.longArticle)),
            blocked: .failure(FakeSourceFetcher.Refused(status: 403)),
        ])
        defer { try? FileManager.default.removeItem(at: rig.directory) }

        rig.archivist.submit(Self.lookup("job-1", memories: [
            BoardMemory(source: "https://example.com/aec", title: "AEC notes", text: "It adapts."),
        ], repoPath: nil))
        #expect(rig.archivist.drain(timeout: 10))
        await rig.index.drain()
        let saves = rig.directory
        let sourceIDs = try rig.journal.boardSourceIDs(boardID: Self.board, kind: .source)
        let runs = rig.runner.requests.count

        #expect(runs == 0, "no archivist run without a project folder")
        let fetched = try #require(Self.saved(saves, "https://example.com/aec"))
        #expect(fetched.hasPrefix("# Echo cancellation notes\n"))
        #expect(fetched.contains("URL: https://example.com/aec"))
        #expect(fetched.contains("Fetched: "))
        #expect(fetched.contains("Paragraph 1 explains") && fetched.contains("Paragraph 400 explains"),
                "the page is saved in full")

        let fallback = try #require(Self.saved(saves, blocked))
        #expect(fallback.contains("URL: \(blocked)"))
        #expect(fallback.contains("HTTP 403"), "the header says why the fetch failed")
        #expect(fallback.contains("longest tool result"))
        #expect(fallback.contains(trajectoryText.trimmingCharacters(in: .whitespaces)))
        #expect(!fallback.contains("Short summary."))

        #expect(sourceIDs == ["source:\(blocked)", "source:https://example.com/aec"].sorted())
    }

    @Test("a URL the record cites is saved; a local file outside the project is saved, one inside is not")
    func citationsAndLocalFiles() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let paper = outside.appendingPathComponent("paper.md")
        try "# Paper\n\nThe echo canceller paper.".write(to: paper, atomically: true, encoding: .utf8)
        let answer = ArchivistTests.answer(jobIDs: ["job-2"]).replacingOccurrences(
            of: #"{"marker": 2, "reference": "git log -- docs/design.md: 4f2a1c0 Move AEC first"}"#,
            with: #"{"marker": 2, "reference": "https://cited.example.net/notes (section 2)"}"#)
        let rig = try Self.rig(answers: [answer], repoPath: "/tmp/repo", pages: [
            "https://cited.example.net/notes": .success(Self.html(title: "Cited notes", body: Self.longArticle)),
        ])
        defer { try? FileManager.default.removeItem(at: rig.directory) }

        rig.archivist.submit(Self.lookup("job-2", memories: [
            BoardMemory(source: paper.path, title: "Paper", text: "The paper."),
            BoardMemory(source: "/tmp/repo/docs/design.md", title: "Design", text: "Inside the project."),
        ], repoPath: "/tmp/repo"))
        #expect(rig.archivist.drain(timeout: 10))
        await rig.index.drain()
        let saves = rig.directory
        let sourceIDs = try rig.journal.boardSourceIDs(boardID: Self.board, kind: .source)
        let requested = rig.fetcher.requested

        #expect(requested == ["https://cited.example.net/notes"])
        #expect(Self.saved(saves, "https://cited.example.net/notes")?.contains("Paragraph 400") == true)
        let local = try #require(Self.saved(saves, paper.path))
        #expect(local.contains("File: \(paper.path)"))
        #expect(local.contains("The echo canceller paper."))
        #expect(Self.saved(saves, "/tmp/repo/docs/design.md") == nil)
        #expect(sourceIDs == ["source:\(paper.path)", "source:https://cited.example.net/notes"].sorted())
    }

    @Test("a page over 5 MB is not kept from the fetch")
    func oversizedPageFallsBack() async throws {
        let huge = FetchedSource(data: Data(repeating: UInt8(ascii: "a"), count: 5 * 1_024 * 1_024 + 1),
                                 mimeType: "text/plain")
        let rig = try Self.rig(repoPath: nil, pages: ["https://example.com/huge": .success(huge)])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.lookup("job-3", memories: [
            BoardMemory(source: "https://example.com/huge", title: "Huge", text: "Big."),
        ], repoPath: nil))
        #expect(rig.archivist.drain(timeout: 10))
        await rig.index.drain()
        let saves = rig.directory
        #expect(Self.saved(saves, "https://example.com/huge") == nil, "no trajectory text to fall back to")
    }

    @Test("the file name is the SHA-256 of the reference")
    func fileName() {
        let name = SourceKeeper.fileName(for: "https://example.com/aec")
        #expect(name.hasSuffix(".md"))
        #expect(name.count == 64 + 3)
        #expect(name != SourceKeeper.fileName(for: "https://example.com/aed"))
    }
}
