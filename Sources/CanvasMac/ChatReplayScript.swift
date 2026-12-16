import Base
import Runtime
import KnowledgeBase
import Compose
import VoiceTurn
import Work
import Foundation

struct ReplayScript: Sendable, Equatable, Codable {
    struct Step: Sendable, Equatable, Codable {
        let person: String
        let recordedAnswer: String
        let narration: String
        /// The researcher-report JSON a live look-up returns, so the author and media decision get the same material. Nil when absent or unparsable.
        var report: String?
        /// 1-based step this follows; nil is the step before it.
        var follows: Int?
        /// "typed", "screenshot" or "link".
        var inputKind: String?
        var link: String?
        var visualBecause: String?

        var replayAnswer: String { report ?? recordedAnswer }

        init(person: String, recordedAnswer: String, narration: String, report: String? = nil,
             follows: Int? = nil, inputKind: String? = nil, link: String? = nil, visualBecause: String? = nil) {
            self.person = person
            self.recordedAnswer = recordedAnswer
            self.narration = narration
            self.report = report
            self.follows = follows
            self.inputKind = inputKind
            self.link = link
            self.visualBecause = visualBecause
        }

        enum CodingKeys: String, CodingKey {
            case person
            case recordedAnswer = "recorded_answer"
            case narration
            // Not the agent's key ("report", an object): the checkpoint keeps JSON text under its own name.
            case report = "report_json"
            case follows
            case inputKind = "input_kind"
            case link
            case visualBecause = "visual_because"
        }

        /// A wrongly typed optional field is dropped rather than failing the script.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            person = try c.decode(String.self, forKey: .person)
            recordedAnswer = try c.decode(String.self, forKey: .recordedAnswer)
            narration = try c.decode(String.self, forKey: .narration)
            report = try? c.decodeIfPresent(String.self, forKey: .report)
            follows = (try? c.decodeIfPresent(Int.self, forKey: .follows))
                ?? (try? c.decodeIfPresent(String.self, forKey: .follows)).flatMap { Int($0) }
            inputKind = try? c.decodeIfPresent(String.self, forKey: .inputKind)
            link = try? c.decodeIfPresent(String.self, forKey: .link)
            visualBecause = try? c.decodeIfPresent(String.self, forKey: .visualBecause)
        }

        func parent(at index: Int) -> Int? {
            guard index > 1 else { return nil }
            if let follows, follows >= 1, follows < index { return follows }
            return index - 1
        }
    }

    let sessionID: String
    let title: String
    let pickedBecause: String
    let steps: [Step]

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case title
        case pickedBecause = "picked_because"
        case steps
    }
}

enum ChatReplayScript {
    /// At most two steps.
    static let stepRange = 1...2
    static let personLimit = 300
    static let answerLimit = 1_500
    static let narrationLimit = 300
    static let reportTarget = 1_500
    static let inputKinds: Set<String> = ["typed", "screenshot", "link"]
    /// Longer reports are dropped; the step uses its recorded prose.
    static let reportLimit = 8_000

    static var digestFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bicycle-chat-replay", isDirectory: true)
    }

    static func writeScriptBrief(for digest: ChatDigest, moment: ReplayMoment? = nil) throws -> String {
        try FileManager.default.createDirectory(at: digestFolder, withIntermediateDirectories: true)
        let file = digestFolder.appendingPathComponent("chat-\(safeID(digest.sessionID)).md")
        let text = moment.map { ChatDigests.text(of: digest, keeping: $0.turns) } ?? digest.text
        try text.write(to: file, atomically: true, encoding: .utf8)
        // The agent appends here step by step and the app reads it as it grows.
        let steps = stepsFile(sessionID: digest.sessionID)
        try? FileManager.default.removeItem(at: steps)
        FileManager.default.createFile(atPath: steps.path, contents: nil)
        Trace.line("chat replay brief written session=\(digest.sessionID) chars=\(text.count)"
                   + " steps_file=\(steps.lastPathComponent)")
        let base = brief(file: file.path, sessionID: digest.sessionID, stepsFile: steps.path)
        guard let moment else { return base }
        return base + "\n" + focus(moment)
    }

    static func focus(_ moment: ReplayMoment) -> String {
        var lines = ["Focus: in this chat, the hard part for the person was to understand this: \(moment.hardMoment)"]
        if !moment.turns.isEmpty {
            lines.append("Take the steps from these turns of the digest, in order: "
                         + moment.turns.map(String.init).joined(separator: ", ")
                         + ". Step 1 is the first of them. Skip a turn in that list that only steers the agent "
                         + "(\"continue\", \"yes\", \"ok\"). Add a turn from outside them only when a step needs it, and "
                         + "never a turn whose Agent line has no reply text.")
        }
        if !moment.visualForm.isEmpty {
            lines.append("The answer is best shown as: \(moment.visualForm). Lay out the reports in that form.")
        }
        if !moment.why.isEmpty { lines.append("Why this chat was picked, for picked_because: \(moment.why)") }
        return lines.joined(separator: "\n")
    }

    private static func safeID(_ sessionID: String) -> String {
        let safe = sessionID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return safe.isEmpty ? "digest" : safe
    }

    static func stepsFile(sessionID: String) -> URL {
        digestFolder.appendingPathComponent("steps-\(safeID(sessionID)).jsonl")
    }

    static let readableBriefTitle = ChatReplayBoards.scriptJobTitle

    static func brief(file: String, sessionID: String, stepsFile: String? = nil) -> String {
        let stepFields = "\"person\": \"≤ \(personLimit) characters\", \"recorded_answer\": \"≤ \(answerLimit) characters\", "
            + "\"narration\": \"≤ \(narrationLimit) characters\", \"follows\": 2, \"input_kind\": \"typed, screenshot or "
            + "link\", \"link\": \"the URL, only for a link\", \"visual_because\": \"one sentence, only on the "
            + "visual moment\", \"report\": {\"spoken\": \"1 or 2 sentences\", "
            + "\"detail\": \"the recorded answer\", \"mode\": \"answer or explanation\", \"units\": [{\"kind\": \"claim, "
            + "structure, sequence, steps, table, chart, term or caveat\", \"title\": \"…\", \"shape\": \"stages, parameter, "
            + "alternatives, elapsed, structure, exchange, properties or removal\", \"body\": \"claim, term, caveat\", "
            + "\"nodes\": [{\"id\": \"…\", \"label\": \"…\", \"tone\": \"warning, only where it went wrong\"}], \"edges\": [{\"from\": \"…\", \"to\": \"…\", \"carries\": "
            + "\"…\"}], \"participants\": [\"…\"], \"messages\": [{\"from\": \"…\", \"to\": \"…\", \"label\": \"…\"}], "
            + "\"items\": [\"steps, in order\"], \"columns\": [\"…\"], \"rows\": [[\"…\"]]}]}"
        // Step 1 is written right after the read so the header is not delayed; each line goes through jq to reject broken JSON.
        let streaming = stepsFile.map { path in
            """
            Write the script as you go, to the file \(path). Append each JSON object with jq, so it is checked \
            and written on one line:
            jq -c . >> \(path) <<'EOF'
            { … one object … }
            EOF
            If jq prints an error, nothing was written: fix that object and append it again. Bicycle draws \
            each step the moment its line lands, and the person is watching, so speed matters more than polish:
            1. Read the digest once, in one call (for example `cat \(file)`).
            2. In your very next tool call, append the header {"title": "short title of the chat", \
            "picked_because": "one sentence on why this chat suits a board", "steps": N} and then step 1 \
            {"n": 1, \(stepFields)}, one jq append each, in the same command. Pick step 1 from the start of \
            the chat; N is 1 or 2.
            3. Then write step 2, append it, and go on the same way: one append per step, made as soon as \
            that step is written.
            Do not plan or draft all the steps before you write. Do not read the digest again between steps \
            unless you need a quote. This file is the only file you may write.

            """
        } ?? ""
        return """
        Task: Read the chat digest in \(file). Pick 1 or 2 person messages that shaped the chat, never more. \
        At least one of them must be a moment where voice and a visual together are clearly better than the \
        text: a flow, a comparison, an architecture, or a before and after. On that step, set visual_because \
        to one sentence on why it suits a visual.
        Pick messages with content: a question, a request, a correction or new information. Skip control \
        messages, which only steer the agent: "continue", "go on", "yes", "ok", an approval of a plan or a \
        tool call, or an interruption. They did not shape the chat, even when they come at a turning point.
        Accuracy rules:
        - The person line is the person's message quoted word for word from the digest. Trim it only for \
        length (cut words from the end, add "…"); never reword, summarize or add words.
        - State nothing the chat does not state. Every claim in recorded_answer, narration and report must \
        appear in the digest's agent replies or person messages. If the chat does not say how something \
        ended, do not say how it ended.
        For each message, copy the core of your recorded answer, 150 words or fewer. Write one narration \
        line for each step, in the second person, 30 words or fewer: what they were trying to figure out, \
        then what the picture lets them see at a glance that the text hid. Talk about their topic, never the \
        drawing's parts: no router, score, pipeline, block, node or island. input_kind is the digest's "Input:" line for that turn (typed, screenshot or link); for a \
        link, put the URL in link. follows is the number of the earlier step this message follows up on; \
        leave it out when it follows the step just before it. Set it when the person went back to an \
        earlier point, for a side question.
        Keep each step's report short, about \(reportTarget) characters in all. Prefer structure over prose: \
        a structure or sequence unit for how something works or where a flow breaks, a table for categories \
        or for before and after, steps for a procedure. At most two sentences of prose in a step. Each step \
        adds only what is new: do not repeat facts an earlier step already showed.
        Pick the form that fits each answer. A process, or a path where something failed, is a structure unit: \
        its nodes are the stages, with short meaningful ids ("rerank", not "n4"), and tone "warning" on the \
        nodes where it went wrong. Each edge's carries names what travels on that arrow, in a few words (for \
        example "notes from another pull request"). A journey through stages in order is a sequence unit, one \
        stage for each hop. Put numbers, times and scores in a table unit, not in narration.
        \(streaming)When the last step is written, return one JSON object that matches this schema:
        {"session_id": "\(sessionID)", "title": "short title of the chat", \
        "picked_because": "one sentence on why this chat suits a board", "steps": [{\(stepFields)}]}
        The report is the same answer laid out for a screen, as the agent would report it in a live run: one \
        unit per thing the person should see, each with only the fields its kind needs. Use only what the chat \
        holds; leave units empty if the answer has nothing to lay out.
        Context: Bicycle's tour. Only read, except the steps file. Do not copy keys, tokens, emails, or \
        personal details.
        Done when: You return one JSON object and nothing else.
        """
    }

    struct StreamHeader: Sendable, Equatable {
        let title: String
        let pickedBecause: String
        let steps: Int
    }

    enum StreamLine: Sendable {
        case header(StreamHeader)
        case step(n: Int?, ReplayScript.Step)
    }

    /// Fields are cut to their limits rather than refused, and redacted as `validate` does.
    static func streamLine(_ line: String) -> StreamLine? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // Agents often get a bracket wrong; repair before parsing.
        let object: [String: Any]
        let data: Data
        if let raw = trimmed.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] {
            object = parsed
            data = raw
        } else if let fixed = balancedBrackets(trimmed).data(using: .utf8),
                  let parsed = (try? JSONSerialization.jsonObject(with: fixed)) as? [String: Any] {
            Trace.line("chat replay steps file line read after a bracket fix chars=\(trimmed.count)")
            object = parsed
            data = fixed
        } else {
            return nil
        }
        func clean(_ value: String, _ limit: Int) -> String {
            let text = ChatRedaction.redact(value.trimmingCharacters(in: .whitespacesAndNewlines)).text
            return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
        }
        if object["person"] == nil, let title = object["title"] as? String {
            let count = (object["steps"] as? Int) ?? Int(object["steps"] as? String ?? "") ?? 0
            return .header(StreamHeader(title: clean(title, 120),
                                        pickedBecause: clean(object["picked_because"] as? String ?? "", 300),
                                        steps: min(max(count, 0), stepRange.upperBound)))
        }
        guard let decoded = try? JSONDecoder().decode(ReplayScript.Step.self, from: data),
              !decoded.person.trimmingCharacters(in: .whitespaces).isEmpty,
              !decoded.narration.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let wrapped = (try? JSONSerialization.data(withJSONObject: ["steps": [object]])) ?? Data()
        let n = (object["n"] as? Int) ?? Int(object["n"] as? String ?? "")
        return .step(n: n, ReplayScript.Step(
            person: clean(decoded.person, personLimit), recordedAnswer: clean(decoded.recordedAnswer, answerLimit),
            narration: clean(decoded.narration, narrationLimit), report: reports(in: wrapped, count: 1)[0],
            follows: decoded.follows, inputKind: inputKinds.contains(decoded.inputKind ?? "") ? decoded.inputKind : nil,
            link: decoded.link.map { clean($0, 500) }))
    }

    /// A mismatched closer first closes the brackets above it; an unmatched one is dropped; open ones are closed at the end. Strings untouched.
    static func balancedBrackets(_ json: String) -> String {
        var out = ""
        out.reserveCapacity(json.count + 8)
        var open: [Character] = []
        var inString = false
        var escaped = false
        for c in json {
            if inString {
                out.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"":
                inString = true
                out.append(c)
            case "{", "[":
                open.append(c)
                out.append(c)
            case "}", "]":
                let opener: Character = c == "}" ? "{" : "["
                guard open.contains(opener) else { continue }
                while let last = open.popLast() {
                    if last == opener { break }
                    out.append(last == "{" ? "}" : "]")
                }
                out.append(c)
            default:
                out.append(c)
            }
        }
        while let last = open.popLast() { out.append(last == "{" ? "}" : "]") }
        return out
    }

    struct Invalid: Error { let errors: [String] }

    /// Tolerates a code fence or prose around the object; redacts every field again.
    static func validate(_ text: String) -> Result<ReplayScript, Invalid> {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
              var data = String(text[open...close]).data(using: .utf8) else {
            return .failure(Invalid(errors: ["The reply holds no JSON object."]))
        }
        // Fix a wrong bracket locally before paying for a repair call.
        if (try? JSONSerialization.jsonObject(with: data)) == nil,
           let fixed = balancedBrackets(String(text[open...close])).data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: fixed)) != nil {
            Trace.line("chat replay script read after a bracket fix")
            data = fixed
        }
        var decoded: ReplayScript
        do {
            decoded = try JSONDecoder().decode(ReplayScript.self, from: data)
        } catch {
            return .failure(Invalid(errors: ["The JSON does not match the schema: \(error.localizedDescription)"]))
        }
        var errors: [String] = []
        if decoded.steps.count > stepRange.upperBound {
            Trace.line("chat replay script steps cut from=\(decoded.steps.count) to=\(stepRange.upperBound)")
            decoded = ReplayScript(sessionID: decoded.sessionID, title: decoded.title,
                                   pickedBecause: decoded.pickedBecause,
                                   steps: Array(decoded.steps.prefix(stepRange.upperBound)))
        }
        if !stepRange.contains(decoded.steps.count) {
            errors.append("There must be 1 or 2 steps; there are \(decoded.steps.count).")
        }
        func check(_ value: String, _ name: String, _ limit: Int, _ index: Int) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { errors.append("Step \(index + 1): \(name) is empty.") }
            if trimmed.count > limit {
                errors.append("Step \(index + 1): \(name) has \(trimmed.count) characters; the limit is \(limit).")
            }
        }
        for (index, step) in decoded.steps.enumerated() {
            check(step.person, "person", personLimit, index)
            check(step.recordedAnswer, "recorded_answer", answerLimit, index)
            check(step.narration, "narration", narrationLimit, index)
        }
        guard errors.isEmpty else { return .failure(Invalid(errors: errors)) }
        func clean(_ value: String) -> String {
            ChatRedaction.redact(value.trimmingCharacters(in: .whitespacesAndNewlines)).text
        }
        let reports = Self.reports(in: data, count: decoded.steps.count)
        return .success(ReplayScript(
            sessionID: decoded.sessionID, title: clean(decoded.title), pickedBecause: clean(decoded.pickedBecause),
            steps: decoded.steps.enumerated().map { index, step in
                ReplayScript.Step(person: clean(step.person), recordedAnswer: clean(step.recordedAnswer),
                                  narration: clean(step.narration), report: reports[index],
                                  follows: step.follows, inputKind: inputKinds.contains(step.inputKind ?? "")
                                      ? step.inputKind : nil,
                                  link: step.link.map(clean), visualBecause: step.visualBecause.map(clean))
            }))
    }

    /// Nil where a step has none, lacks `spoken` and `detail`, or exceeds `reportLimit`.
    static func reports(in data: Data, count: Int) -> [String?] {
        let steps = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["steps"] as? [Any] ?? []
        return (0..<count).map { index in
            guard index < steps.count, let step = steps[index] as? [String: Any],
                  let report = step["report"] as? [String: Any],
                  (report["spoken"] as? String)?.isEmpty == false, (report["detail"] as? String)?.isEmpty == false,
                  let out = try? JSONSerialization.data(withJSONObject: redacted(report)),
                  out.count <= reportLimit else { return nil }
            return String(data: out, encoding: .utf8)
        }
    }

    private static func redacted(_ value: Any) -> Any {
        switch value {
        case let text as String: ChatRedaction.redact(text).text
        case let array as [Any]: array.map(redacted)
        case let object as [String: Any]: object.mapValues(redacted)
        default: value
        }
    }

    /// One repair call on the island repair route when invalid; `nil` if that fails or repair is off.
    @MainActor
    static func parseScript(_ report: String, board: Board? = nil) async -> ReplayScript? {
        switch validate(report) {
        case let .success(script):
            Trace.line("chat replay script parsed steps=\(script.steps.count) repaired=false")
            return script
        case let .failure(invalid):
            Trace.line("chat replay script invalid errors=\(invalid.errors.count) first=\"\(invalid.errors.first ?? "")\"; repairing")
            guard let repaired = await repair(report, errors: invalid.errors, board: board) else { return nil }
            switch validate(repaired) {
            case let .success(script):
                Trace.line("chat replay script parsed steps=\(script.steps.count) repaired=true")
                return script
            case let .failure(again):
                Trace.line("chat replay script repair failed errors=\(again.errors.count)")
                return nil
            }
        }
    }

    @MainActor
    private static func repair(_ report: String, errors: [String], board: Board?) async -> String? {
        let system = "You fix a JSON object so it matches a schema and its limits. Return only the fixed JSON object. "
            + "Shorten fields that are too long; keep their meaning. Keep 1 or 2 steps."
        let errorLines: String = errors.map { "- \($0)" }.joined(separator: "\n")
        let schema: String = brief(file: "(not needed)", sessionID: "…")
        let body: String = String(report.prefix(20_000))
        var user = "Errors:\n" + errorLines
        user += "\n\nSchema:\n" + schema
        user += "\n\nThe object to fix:\n" + body
        return await authoringText(system: system, user: user, board: board, component: "chat-replay.repair")
    }

    /// The island repair route, else the author's own model. Nil when off or failed.
    @MainActor
    static func authoringText(system: String, user: String, board: Board?, component: String) async -> String? {
        let credential: VoiceCredential
        let model: String
        let authorize: ModelCall.Authorize?
        switch await AppRoutes.authoringRepairRoute(for: board) {
        case .off:
            Trace.line("chat replay \(component) off")
            return nil
        case let .route(route):
            (credential, model, authorize) = (route.credential, route.model, route.authorize)
        case .authorModel:
            guard let author = AppRoutes.authoringCredential() else {
                Trace.line("chat replay \(component) skipped reason=no-author-credential")
                return nil
            }
            (credential, model, authorize) = (author, AuthoringLanePlan.model(settings: AppSettings.current),
                                               AppRoutes.authoringAuthorize())
        }
        do {
            let request = try VoiceRequest.buildMemoryManager(credential: credential, system: system, user: user,
                                                              model: model, effort: "low")
            let reply = await HTTPModelClient(traceComponent: component)
                .call(ModelCall(request: HTTPRequest(request), wireFormat: credential.wireFormat, authorize: authorize))
            switch reply {
            case let .success(reply): return reply.text
            case let .failure(failure):
                Trace.line("chat replay \(component) call failed detail=\(failure)")
                return nil
            }
        } catch {
            Trace.line("chat replay \(component) not sent detail=\(error.localizedDescription)")
            return nil
        }
    }
}
