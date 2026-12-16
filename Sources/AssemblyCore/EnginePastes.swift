import Foundation
import Synchronization
import Base
import RuntimeCore
import Stage
import KnowledgeBase

/// Read off the main actor by the turn's context closure, so it locks.
public final class EnginePastes: Sendable {
    public static let promptLimit = 5

    private struct State {
        var items: [UUID: [PastedItem]] = [:]
        var reading: [UUID: Set<UUID>] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public func items(board: UUID) -> [PastedItem] {
        state.withLock { Array(($0.items[board] ?? []).suffix(Self.promptLimit)) }
    }

    public func isReading(board: UUID) -> Bool {
        state.withLock { !($0.reading[board] ?? []).isEmpty }
    }

    func add(_ item: PastedItem, board: UUID, reading: Bool) {
        state.withLock { state in
            state.items[board, default: []].append(item)
            if reading { state.reading[board, default: []].insert(item.id) }
        }
    }

    func finished(_ item: PastedItem, board: UUID) {
        _ = state.withLock { $0.reading[board]?.remove(item.id) }
    }
}

/// The web renders exactly these keys: `url`, `text`, `title`, `state`, `characters`, `reason`.
enum PasteCard {
    static let excerpt = 1_200

    static func document(item: PastedItem, url: String? = nil, text: String = "", title: String? = nil,
                         state: String? = nil, characters: Int? = nil, reason: String? = nil) -> IslandDocument {
        IslandDocument(kind: NativeIslandCatalog.pastedText.type,
                       text: json(url: url, text: text, title: title, state: state, characters: characters,
                                  reason: reason),
                       status: state == "reading" ? .streaming : .complete,
                       source: .authored(jobID: item.id, model: "paste"))
    }

    /// `IslandDocument` has fixed fields, so the card rides in its `text` as JSON.
    static func json(url: String?, text: String, title: String?, state: String?, characters: Int?,
                     reason: String?) -> String {
        var object: [String: Any] = [:]
        if let url { object["url"] = url }
        if !text.isEmpty { object["text"] = text }
        if let title { object["title"] = title }
        if let state { object["state"] = state }
        if let characters { object["characters"] = characters }
        if let reason { object["reason"] = reason }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func fields(_ document: IslandDocument?) -> [String: Any] {
        guard let data = document?.text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

enum SourceReadOutcome: Sendable {
    case reply(SourceReadReply)
    case failed(String)
}

struct SourceReadReply: Decodable, Sendable {
    var status: String
    var kind: String?
    var title: String?
    var text: String?
    var final_url: String?
    var characters: Int?
    var truncated: Bool?
    var reason: String?
}

extension BicycleEngine {
    /// The host adds the bearer and rewrites the origin.
    nonisolated static var sourcesReadURL: String { BicycleGateway.baseURL + "/v1/sources/read" }
    nonisolated static let notDocumentCharacters = 2_000

    /// Returns at once; the read's task is returned for tests.
    @discardableResult
    func paste(boardID: UUID, kind rawKind: String, text raw: String) async -> Task<Void, Never>? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = PastedItem.Kind(rawValue: rawKind), !text.isEmpty else {
            Trace.line("paste: dropped kind=\(rawKind) chars=\(text.count)")
            return nil
        }
        // A link to a pull request the host already supplied is that PR's paste, not a page to
        // read.
        if kind == .link, let ref = PullRequestRef.first(in: text),
           let supplied = suppliedPullRequests.pullRequest(for: ref) {
            Trace.line("paste: link names a supplied pull request \(ref.shortName): its paste branch")
            await pullRequest(boardID: boardID, pr: supplied)
            return nil
        }
        guard mayChange(boardID) else { return nil }
        await ensureBoard(boardID)
        openBoard(boardID)
        let url = kind == .link ? URL(string: text).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil } : nil
        let item = PastedItem(kind: kind, text: text,
                              pullRequestNumber: kind == .link ? CurrentState.pullRequestNumber(in: text) : nil)
        let reading = url != nil
        pastes.add(item, board: boardID, reading: reading)
        let card: IslandDocument
        switch kind {
        case .link:
            card = PasteCard.document(item: item, url: text, state: reading ? "reading" : "unreadable",
                                      reason: reading ? nil : "not a web address")
        case .text:
            card = PasteCard.document(item: item, text: text)
        case .image:
            card = PasteCard.document(item: item, url: text)
        }
        surfaces.coordinator(for: boardID)?.mintIsland(id: item.islandID, type: NativeIslandCatalog.pastedText.type,
                                                       title: item.chipLabel, document: card, parentIslandID: nil,
                                                       cause: "paste")
        Trace.line("paste: board=\(boardID.uuidString.prefix(8)) kind=\(kind.rawValue) island=\(item.islandID)"
                   + " chars=\(text.count) reading=\(reading)")
        guard let url else { return nil }
        let store = PastedContentStore.shared
        store.expect(.host, islandID: item.islandID)
        let http = capabilities.http
        return Task { @MainActor [weak self] in
            let outcome = await Self.readSource(url.absoluteString, http: http)
            self?.sourceRead(outcome, item: item, boardID: boardID)
        }
    }

    nonisolated static func readSource(_ url: String, http: any HTTPClient) async -> SourceReadOutcome {
        guard let endpoint = URL(string: sourcesReadURL) else { return .failed("no reader address") }
        var request = HTTPRequest(url: endpoint, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.body = try? JSONSerialization.data(withJSONObject: ["url": url])
        do {
            let response = try await http.send(request)
            guard (200..<300).contains(response.status) else { return .failed("the reader answered \(response.status)") }
            return .reply(try JSONDecoder().decode(SourceReadReply.self, from: response.body))
        } catch {
            return .failed("the reader could not be reached")
        }
    }

    func sourceRead(_ outcome: SourceReadOutcome, item: PastedItem, boardID: UUID) {
        let store = PastedContentStore.shared
        let ref = item.text
        var card = PasteCard.document(item: item, url: ref)
        switch outcome {
        case let .reply(reply) where reply.status == "document" && !(reply.text ?? "").isEmpty:
            let kept = DocumentText.kept(reply.text ?? "")
            let title = reply.title.flatMap { $0.isEmpty ? nil : $0 }
            let passOne = DocumentText.passOne(title: title, text: kept)
            let (record, ms) = DocumentText.record(ref: ref, title: title, text: kept, textPath: nil, passOne: passOne)
            DocumentSourceStore.shared.set(DocumentSource(ref: ref, kind: reply.kind == "pdf" ? "paper" : "article",
                                                          title: title, passOne: passOne, characters: kept.count),
                                           board: boardID)
            SourceRecordStore.shared.set(record, board: boardID)
            store.finish(.host, islandID: item.islandID,
                         .read(title: title ?? "", text: passOne, via: PastedContent.documentVia(characters: kept.count)))
            setReadSubject(ref: ref, boardID: boardID)
            let total = max(reply.characters ?? kept.count, kept.count)
            let partial = reply.truncated == true || total > kept.count
            card = PasteCard.document(item: item, url: ref, text: String(kept.prefix(PasteCard.excerpt)), title: title,
                                      state: partial ? "partial" : "read", characters: kept.count)
            Trace.line("paste: document read island=\(item.islandID) kept=\(kept.count) pass1=\(passOne.count)"
                       + " record=\(record.id) ms=\(ms) partial=\(partial)")
        case let .reply(reply) where reply.status == "not_document" || reply.status == "document":
            let text = String((reply.text ?? "").prefix(Self.notDocumentCharacters))
            store.finish(.host, islandID: item.islandID, .read(title: reply.title ?? "", text: text, via: "the page"))
            card = PasteCard.document(item: item, url: ref, text: String(text.prefix(PasteCard.excerpt)),
                                      title: reply.title, state: "not_document", characters: text.count)
            Trace.line("paste: not a document island=\(item.islandID) chars=\(text.count)")
        case let .reply(reply):
            let reason = reply.reason.flatMap { $0.isEmpty ? nil : $0 } ?? "the page could not be read"
            store.finish(.host, islandID: item.islandID, .unreadable(reason))
            card = PasteCard.document(item: item, url: ref, title: reply.title, state: "unreadable", reason: reason)
            Trace.line("paste: unreadable island=\(item.islandID) reason=\(reason)")
        case let .failed(reason):
            store.finish(.host, islandID: item.islandID, .unreadable(reason))
            card = PasteCard.document(item: item, url: ref, state: "unreadable", reason: reason)
            Trace.line("paste: read failed island=\(item.islandID) reason=\(reason)")
        }
        pastes.finished(item, board: boardID)
        surfaces.coordinator(for: boardID)?.updateDocument(islandID: item.islandID, journal: true,
                                                           title: PasteCard.fields(card)["title"] as? String) {
            $0.text = card.text
            $0.status = card.status
        }
    }

    /// As the Mac's `AppModel.setReadSubject` does.
    private func setReadSubject(ref: String, boardID: UUID) {
        let skills = PresentationSkillRegistry.shared
        guard let skill = skills.skill(forSubject: PresentationSkill.documentSubject) else {
            Trace.line("paste: no subject reason=no skill for a document")
            return
        }
        let context = skills.boardContext(boardID)
        if context == nil { skills.setBoardContext(skill, plan: nil, board: boardID) }
        if context == nil || context?.skill.id == skill.id {
            skills.setSubject(PresentationSkill.subjectKey(document: ref), board: boardID)
        }
    }

    /// Waits at most `pasteTurnWait`, then the turn goes ahead with what arrived.
    func waitForPasteReads(boardID: UUID) async {
        guard pastes.isReading(board: boardID) else { return }
        let deadline = ContinuousClock.now + pasteTurnWait
        while pastes.isReading(board: boardID), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        Trace.line("paste: turn waited for a read board=\(boardID.uuidString.prefix(8))"
                   + " released=\(pastes.isReading(board: boardID) ? "timeout" : "read")")
    }
}
