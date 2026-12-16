import Foundation
import Base
import Synchronization
import RuntimeCore

/// The backend never writes `WorkRun` JSON, so the run is built here from the brief. No auth header: the JS host adds the bearer.
public final class WebAgentRunner: AgentRunner, Sendable {
    /// Already a sentence for the ear.
    public struct Failure: Error, LocalizedError, Sendable, Equatable {
        public let code: String
        public let spoken: String
        public var errorDescription: String? { spoken }
    }

    let http: any HTTPClient
    private let baseSlot: Mutex<@Sendable () -> String>
    private let briefs = Mutex<[UUID: AgentBrief]>([:])
    static let reconnects = 3
    static let timeout: TimeInterval = 20

    public init(http: any HTTPClient, base: @escaping @Sendable () -> String = { FastMode.baseURL }) {
        self.http = http
        self.baseSlot = Mutex(base)
    }

    /// Read on every call: the engine points it at the voice route's origin once its settings exist.
    public func setBase(_ base: @escaping @Sendable () -> String) {
        baseSlot.withLock { $0 = base }
    }

    func url(_ path: String) throws -> URL {
        let base = baseSlot.withLock { $0 }
        var origin = base().trimmingCharacters(in: .whitespacesAndNewlines)
        while origin.hasSuffix("/") { origin.removeLast() }
        if origin.hasSuffix("/v1") { origin.removeLast(3) }
        guard let url = URL(string: origin + "/v1/agents" + path) else {
            throw Failure(code: "bad_url", spoken: "The agent service address is not valid.")
        }
        return url
    }

    func request(_ method: String, _ path: String, body: Data? = nil, accept: String = "application/json",
                 timeout: TimeInterval = WebAgentRunner.timeout) throws -> HTTPRequest {
        var request = HTTPRequest(url: try url(path), method: method)
        request.timeoutInterval = timeout
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.body = body
        return request
    }

    // MARK: - AgentRunner

    public func start(_ brief: AgentBrief) async throws -> UUID {
        var fields: [String: Any] = ["brief": brief.text]
        if let board = brief.boardID { fields["boardId"] = board.uuidString.lowercased() }
        if let model = brief.model, !model.isEmpty { fields["model"] = model }
        let body = try JSONSerialization.data(withJSONObject: fields)
        let response = try await http.send(try request("POST", "/runs", body: body, timeout: 60))
        guard (200..<300).contains(response.status) else {
            throw Self.failure(status: response.status, body: response.body)
        }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let raw = object["runId"] as? String, let id = UUID(uuidString: raw) else {
            throw Failure(code: "bad_reply", spoken: "The agent service gave an answer I could not read.")
        }
        briefs.withLock { $0[id] = brief }
        return id
    }

    public func events(_ id: UUID, after cursor: RunCursor?) -> AsyncThrowingStream<RunEventRecord, Error> {
        let (stream, output) = AsyncThrowingStream<RunEventRecord, Error>.makeStream()
        let task = Task { [self] in
            var run = workRun(id)
            var last = cursor
            var drops = 0
            while !Task.isCancelled {
                do {
                    let ended = try await read(id, after: last, run: &run) { record in
                        last = record.cursor
                        drops = 0
                        output.yield(record)
                    }
                    if ended {
                        briefs.withLock { _ = $0.removeValue(forKey: id) }
                        output.finish()
                        return
                    }
                    // No terminal event: a drop.
                    drops += 1
                    if drops > Self.reconnects {
                        output.finish(throwing: Failure(code: "dropped", spoken: "I lost touch with the agent."))
                        return
                    }
                    Trace.line("agents: run \(id.uuidString.prefix(8)) stream closed early; reconnecting")
                } catch let failure as Failure {
                    output.finish(throwing: failure)
                    return
                } catch {
                    if Task.isCancelled { break }
                    drops += 1
                    if drops > Self.reconnects {
                        output.finish(throwing: Failure(code: "dropped", spoken: "I lost touch with the agent."))
                        return
                    }
                    Trace.line("agents: run \(id.uuidString.prefix(8)) stream dropped (\(error)); reconnecting")
                }
            }
            output.finish(throwing: CancellationError())
        }
        output.onTermination = { _ in task.cancel() }
        return stream
    }

    public func cancel(_ id: UUID) async {
        do {
            let response = try await http.send(try request("POST", "/runs/\(id.uuidString.lowercased())/cancel"))
            if !(200..<300).contains(response.status) {
                Trace.line("agents: cancel \(id.uuidString.prefix(8)) answered \(response.status)")
            }
        } catch {
            Trace.line("agents: cancel \(id.uuidString.prefix(8)) failed: \(error)")
        }
    }

    // MARK: - Reading the stream

    private func read(_ id: UUID, after cursor: RunCursor?, run: inout WorkRun,
                      yield: (RunEventRecord) -> Void) async throws -> Bool {
        let after = cursor.map { "?after=\($0.rawValue)" } ?? ""
        let request = try request("GET", "/runs/\(id.uuidString.lowercased())/events\(after)",
                                  accept: "text/event-stream", timeout: 3600)
        let response = try await http.openLines(request)
        guard (200..<300).contains(response.status) else {
            var body = ""
            for try await line in response.body { body += line }
            throw Self.failure(status: response.status, body: Data(body.utf8))
        }
        for try await line in response.body {
            guard line.hasPrefix("data:") else { continue }  // `: keepalive` and blanks
            let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let record = Self.record(object, run: &run) else {
                Trace.line("agents: unreadable event \(json.prefix(120))")
                continue
            }
            if let cursor, record.cursor <= cursor { continue }
            yield(record)
            switch record.event {
            case .answered, .failed, .cancelled: return true
            default: continue
            }
        }
        return false
    }

    /// A minimal one for a run started elsewhere.
    func workRun(_ id: UUID) -> WorkRun {
        let brief = briefs.withLock { $0[id] }
        let boardID = brief?.boardID ?? UUID()
        let sessionID = BicycleEngine.sessionID(for: boardID)
        return WorkRun(id: id, brief: brief?.text ?? "", originalRequestBrief: brief?.text ?? "",
                       cwd: "~/boards/\(boardID.uuidString.lowercased())", parentSessionID: nil,
                       verb: .claude, scope: .board(id: boardID, sessionID: sessionID), startedAt: Date(),
                       state: .running, model: brief?.model, deliveredBrief: brief?.text)
    }

    static func record(_ object: [String: Any], run: inout WorkRun) -> RunEventRecord? {
        guard let rawCursor = (object["cursor"] as? NSNumber)?.intValue, let type = object["type"] as? String else {
            return nil
        }
        let cursor = RunCursor(rawCursor)
        func agent(_ kind: AgentStreamEvent.Kind) -> RunEventRecord {
            let event = AgentStreamEvent(kind: kind)
            run.events.append(event)
            return RunEventRecord(cursor: cursor, event: .agent(run, event))
        }
        switch type {
        case "started":
            run.state = .running
            return RunEventRecord(cursor: cursor, event: .started(run))
        case "text":
            return agent(.text(text: object["text"] as? String ?? ""))
        case "tool":
            let tool = object["tool"] as? String ?? "tool"
            let phase = object["phase"] as? String ?? "started"
            let id = "\(tool)-\(rawCursor)"
            if phase == "started" {
                var input: [String: String] = [:]
                if let label = object["label"] as? String { input["label"] = label }
                let json = (try? JSONSerialization.data(withJSONObject: input)).flatMap { String(data: $0, encoding: .utf8) }
                if let label = input["label"] { run.activity.append("\(tool) \(label)") }
                return agent(.toolUse(id: id, name: tool, inputJSON: json ?? "{}"))
            }
            let text = (object["error"] as? String) ?? (object["label"] as? String) ?? ""
            return agent(.toolResult(toolUseID: id, text: text, isError: phase == "failed"))
        case "answered":
            let detail = object["detail"] as? String ?? ""
            let spoken = (object["spoken"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? detail
            let cost = (object["costUSD"] as? NSNumber)?.doubleValue
            let answer = LookupAnswer(spoken: spoken, detail: detail, costUSD: cost)
            run.state = .answered(answer)
            run.finishedAt = Date()
            return RunEventRecord(cursor: cursor, event: .answered(run, answer))
        case "failed":
            let reason = (object["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? "The agent could not finish."
            run.state = .failed(reason)
            run.finishedAt = Date()
            return RunEventRecord(cursor: cursor, event: .failed(run, reason))
        case "cancelled":
            run.state = .cancelled
            run.finishedAt = Date()
            return RunEventRecord(cursor: cursor, event: .cancelled(run))
        default:
            return nil
        }
    }

    static func failure(status: Int, body: Data) -> Failure {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let code = object?["error"] as? String ?? "http_\(status)"
        return Failure(code: code, spoken: spoken(code: code))
    }

    static func spoken(code: String) -> String {
        switch code {
        case "not_connected", "auth_needed": "Reconnect Claude in Settings."
        case "no_balance": "The agent service is out of credit."
        case "limit_reached": "The agent service is at its limit right now. Try again in a moment."
        case "agent37_unavailable": "The agent service is not answering right now."
        case "not_found": "I could not find that agent run."
        default: "The agent could not be started."
        }
    }
}
