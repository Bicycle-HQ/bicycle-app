import Foundation
import Testing
@testable import Base

/// The UI ↔ core protocol (web plan §5.8) against its golden files, which the TypeScript mirror tests against too.
@Suite("Core messages")
struct CoreMessagesTests {
    static let board = UUID(uuidString: "6B1F4E2A-0C3D-4E5F-8A9B-1C2D3E4F5A6B")!
    static let job = UUID(uuidString: "0F0E0D0C-0B0A-4908-8706-050403020100")!

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/core-protocol")

    static var heard: Heard {
        Heard(playbacks: [UtterancePlayback(tag: UtteranceTag(id: 1, owner: "reply", text: "Hello there."),
                                            outcome: .complete, framesGenerated: 10, framesPlayed: 10)],
              unreported: ["And more."])
    }

    static let events: [(String, CoreEvent)] = [
        ("event.start", .start(StartConfig(userID: "user-1", settings: CoreSettings(["speedMode": "fast", "rate": 1.5]),
                                           skillPacks: ["explain", "read"],
                                           skillFiles: ["explain/SKILL.md": "# Explain\n", "_layers/code.md": "Code layer.\n"],
                                           capabilities: .webV1))),
        ("event.start.openUIPrompt", .start(StartConfig(settings: CoreSettings(), skillPacks: [],
                                                        openUIPrompt: "You write OpenUI Lang.\n", capabilities: .webV1))),
        ("event.userText", .userText(text: "How does TCP open a connection?", boardID: board)),
        ("event.paste", .paste(boardID: board, kind: "link", text: "https://example.com/article")),
        ("event.pullRequest", .pullRequest(boardID: board, pr: SuppliedPullRequest(
            owner: "acme", repo: "net", number: 42, url: "https://github.com/acme/net/pull/42",
            title: "Retry the handshake once", author: "alice", state: "open",
            baseRef: "main", headRef: "retry-handshake", body: "Retries the handshake once.",
            headSHA: "89abcdef0123456789abcdef0123456789abcdef", diffHash: "sha256:5f2c",
            commits: [.init(sha: "0123456789abcdef0123456789abcdef01234567", author: "alice",
                            subject: "Retry the handshake once")],
            reviewComments: [.init(author: "bob", path: "src/net.ts", text: "Why only once?")],
            issueComments: [.init(author: "bob", text: "Looks good to me.")],
            diff: "diff --git a/src/net.ts b/src/net.ts\nindex 1111111..2222222 100644\n--- a/src/net.ts\n+++ b/src/net.ts\n@@ -1,3 +1,5 @@\n export function open() {\n-  return connect();\n+  const first = connect();\n+  if (first.ok) return first;\n+  return connect();\n }\n",
            truncated: true, omitted: [.init(path: "assets/logo.png", additions: 0, deletions: 0)],
            files: 2, additions: 3, deletions: 1))),
        ("event.transcript", .transcript(partial: nil, final: "show me the handshake", turnEnd: true)),
        ("event.transcript.flux", .transcript(partial: "show me the", final: nil, turnEnd: false,
                                              event: .eagerEndOfTurn, turnIndex: 2)),
        ("event.transcriptConnected", .transcriptConnected),
        ("event.voiceActivity", .voiceActivity(speaking: true, level: 0.62)),
        ("event.voiceToggle", .voiceToggle(on: true, boardID: board)),
        ("event.speechStarted", .speechStarted(id: "u-1")),
        ("event.speechEnded", .speechEnded(id: "u-1", heard: heard)),
        ("event.islandAction", .islandAction(islandID: "island-1", action: ["type": "click", "block": "b2", "n": 1, "on": true])),
        ("event.islandAction.board", .islandAction(islandID: "island-main", action: ["type": "ready"], boardID: board)),
        ("event.boardEvent", .boardEvent(BoardEventDTO(kind: .move, boardID: board, islandIDs: ["island-1"],
                                                       frame: CoreRect(x: 10, y: 20, width: 300, height: 200)))),
        ("event.settingsChanged", .settingsChanged(CoreSettings(["voice": "alba", "captions": true]))),
        ("event.hostReply", .hostReply(callID: 7, result: .ok(["status": 200, "body": "ok"]))),
        ("event.hostReply.error", .hostReply(callID: 8, result: .error("network down"))),
        ("event.hostChunk", .hostChunk(streamID: 3, data: "data: {\"delta\":\"Hi\"}")),
        ("event.hostEnd", .hostEnd(streamID: 3, error: nil)),
        // Phase 7: boards, history and settings.
        ("event.start.boardSync", .start(StartConfig(settings: CoreSettings(["teachingDepth": "quick"]),
                                                     skillPacks: ["learn"],
                                                     capabilities: CapabilityFlags(boardSync: true)))),
        ("event.listBoards", .listBoards),
        ("event.openBoard", .openBoard(boardID: board)),
        ("event.newBoard", .newBoard),
        ("event.renameBoard", .renameBoard(boardID: board, title: "TCP handshake")),
        ("event.deleteBoard", .deleteBoard(boardID: board)),
        ("event.takeOverBoard", .takeOverBoard(boardID: board)),
        ("event.holdBoard", .holdBoard(boardID: board, holder: "web-phone")),
        ("event.holdBoard.release", .holdBoard(boardID: board, holder: nil)),
        ("event.start.device", .start(StartConfig(settings: CoreSettings(), skillPacks: [],
                                                  capabilities: CapabilityFlags(boardSync: true),
                                                  device: BoardDevice(id: "web-3f2a", name: "Chrome on Mac")))),
    ]

    static let commands: [(String, CoreCommand)] = [
        ("command.board.mintIsland", .board(.mintIsland(
            boardID: board, islandID: "island-1", type: "openui", title: "TCP handshake",
            document: IslandDocument(text: "root = Card([])", source: .authored(jobID: job, model: "sonnet")),
            parentIslandID: nil, size: CoreSize(width: 480, height: 320),
            frame: CoreRect(x: 40, y: 60, width: 480, height: 320)))),
        ("command.board.updateDocument", .board(.updateDocument(
            boardID: board, islandID: "island-1", title: "TCP, step by step",
            document: IslandDocument(text: "root = Card([a])", revision: 2, status: .complete,
                                     source: .authored(jobID: job, model: "sonnet"))))),
        ("command.board.removeIsland", .board(.removeIsland(boardID: board, islandID: "island-1"))),
        ("command.board.setMinimized", .board(.setMinimized(boardID: board, islandID: "island-1", minimized: true))),
        ("command.board.setFrame", .board(.setFrame(boardID: board, islandID: "island-1",
                                                    frame: CoreRect(x: 900, y: 40, width: 520, height: 380)))),
        ("command.board.islandMessage", .board(.islandMessage(boardID: board, islandID: "island-main", message: [
            "type": "updateScene", "elementsJSON": "[]",
        ]))),
        ("command.board.addEdge", .board(.addEdge(boardID: board, from: "island-1", to: "island-2", label: "follow-up"))),
        ("command.board.removeEdge", .board(.removeEdge(boardID: board, from: "island-1", to: "island-2"))),
        ("command.board.show", .board(.show(boardID: board, address: Address(surface: "island-1", part: "b2"),
                                            takeCamera: true))),
        ("command.whiteboard", .whiteboard(WhiteboardCommand(boardID: board, operations: [
            DrawOperation(op: DrawOperation.createNode, id: "A", label: "5"),
            DrawOperation(op: DrawOperation.annotate, id: "A", text: "smallest so far"),
        ]))),
        ("command.whiteboard.walkStep", .whiteboard(WhiteboardCommand(boardID: board, operations: [
            DrawOperation(op: DrawOperation.move, id: "n2", into: "sorted"),
            DrawOperation(op: DrawOperation.restyle, id: "n2", style: "visited"),
        ], frames: ["n2": CoreRect(x: 412, y: 96, width: 120, height: 48),
                    "sorted": CoreRect(x: 380, y: 40, width: 220, height: 160)]))),
        ("command.speak", .speak(id: "u-1", text: "Here is the handshake.", kind: "reply", owner: "turn-4")),
        ("command.cancelSpeech", .cancelSpeech(owner: "turn-4")),
        ("command.listen", .listen(on: true)),
        ("command.caption", .caption("Here is the handshake.")),
        ("command.turnState", .turnState(.hearing("show me the"))),
        ("command.turnState.confirming", .turnState(.confirming(ConfirmationPrompt(brief: "Delete the board",
                                                                                     understood: "You want it gone")))),
        ("command.hostCall", .hostCall(callID: 7, op: "storage.get", payload: ["key": "boards/1"])),
        ("command.hostStream", .hostStream(streamID: 3, op: "http.stream",
                                           payload: ["url": "/v1/chat/completions", "method": "POST"])),
        ("command.trace", .trace(["turn 4 start", "turn 4 spoke"])),
        ("command.analytics", .analytics(event: "island_minted", props: ["type": "openui", "count": 2, "x": nil])),
        // Phase 7: boards, history and settings.
        ("command.boards", .boards([
            BoardListing(boardID: board, title: "TCP handshake", updatedAt: "2026-11-18T10:04:05.120Z", islandCount: 2),
            BoardListing(boardID: job, title: "", updatedAt: "2026-11-17T08:00:00.000Z", islandCount: 0),
        ])),
        ("command.boards.sections", .boards([
            BoardListing(boardID: board, title: "TCP handshake", updatedAt: "2026-11-18T10:04:05.120Z", islandCount: 2,
                         folder: "/Users/me/code/geui"),
            BoardListing(boardID: job, title: "", updatedAt: "2026-11-17T08:00:00.000Z", islandCount: 0),
        ], sections: [
            BoardSection(folder: "/Users/me/code/geui", name: "geui", boardIDs: [board]),
            BoardSection(folder: "", name: "No folder", boardIDs: [job]),
        ])),
        ("command.boardOpened", .boardOpened(boardID: board, title: "TCP handshake", history: [
            HistoryTurn(role: "user", text: "How does TCP open a connection?"),
            HistoryTurn(role: "assistant", text: "With a three-way handshake: SYN, SYN-ACK, ACK."),
        ])),
        ("command.settings", .settings(CoreSettings([
            "ttsVoice": "maya", "teachingDepth": "standard", "skillPacks": ["general", "learn"], "captions": true,
            "speakTypedReplies": false, "voiceModel": "saral-fast",
        ]))),
        ("command.boardSync.heldElsewhere", .boardSync(boardID: board, state: .heldElsewhere, holder: "Mac")),
        ("command.boardSync.tooLarge", .boardSync(boardID: board, state: .tooLarge)),
    ]

    // MARK: Helpers

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try CoreProtocol.makeEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try CoreProtocol.makeDecoder().decode(type, from: data)
    }

    /// JSON compared as values, so key order and number spelling (`1` vs `1.0`) do not matter; the TypeScript
    /// side compares the same way.
    static func sameJSON(_ a: Data, _ b: Data) throws -> Bool {
        let left = try JSONSerialization.jsonObject(with: a, options: [.fragmentsAllowed])
        let right = try JSONSerialization.jsonObject(with: b, options: [.fragmentsAllowed])
        // `NSObject.isEqual` on Apple platforms; structural without the Objective-C runtime (WASI, PortableTests).
        return JSONObjectValues.isEqual(left, right)
    }

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("\(name).json"))
    }

    static func checkGolden<T: Codable & Equatable>(_ name: String, _ value: T) throws {
        let encoded = try encode(value)
        if ProcessInfo.processInfo.environment["CORE_PROTOCOL_RECORD"] == "1" {
            let pretty = JSONEncoder()
            pretty.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            pretty.dateEncodingStrategy = .millisecondsSince1970
            var data = try pretty.encode(value)
            data.append(0x0A)
            try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
            try data.write(to: fixtures.appendingPathComponent("\(name).json"))
        }
        let golden = try fixture(name)
        #expect(try sameJSON(encoded, golden), "\(name): encoding differs from the golden file")
        #expect(try decode(T.self, golden) == value, "\(name): golden file decodes to a different value")
    }

    // MARK: Tests

    @Test("every event round-trips", arguments: events.map(\.0))
    func eventRoundTrips(name: String) throws {
        let value = try #require(Self.events.first { $0.0 == name }?.1)
        #expect(try Self.decode(CoreEvent.self, Self.encode(value)) == value)
    }

    @Test("every command round-trips", arguments: commands.map(\.0))
    func commandRoundTrips(name: String) throws {
        let value = try #require(Self.commands.first { $0.0 == name }?.1)
        #expect(try Self.decode(CoreCommand.self, Self.encode(value)) == value)
    }

    @Test("events match their golden files", arguments: events.map(\.0))
    func eventGolden(name: String) throws {
        try Self.checkGolden(name, try #require(Self.events.first { $0.0 == name }?.1))
    }

    @Test("commands match their golden files", arguments: commands.map(\.0))
    func commandGolden(name: String) throws {
        try Self.checkGolden(name, try #require(Self.commands.first { $0.0 == name }?.1))
    }

    @Test("every case has a golden file and every golden file a case")
    func goldenFilesCoverEveryCase() throws {
        // While recording, the golden tests are still writing in parallel.
        guard ProcessInfo.processInfo.environment["CORE_PROTOCOL_RECORD"] != "1" else { return }
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.fixtures.path)
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
        let known = Set(Self.events.map(\.0) + Self.commands.map(\.0) + ["event.unknown", "command.unknown"])
        #expect(Set(files) == known)
        let eventTypes = Set(Self.events.map(\.1.type))
        #expect(eventTypes == ["start", "userText", "paste", "pullRequest", "transcript", "transcriptConnected", "voiceActivity", "voiceToggle", "speechStarted",
                               "speechEnded", "islandAction", "boardEvent", "settingsChanged", "hostReply",
                               "hostChunk", "hostEnd", "listBoards", "openBoard", "newBoard", "renameBoard",
                               "deleteBoard", "takeOverBoard", "holdBoard"])
        let commandTypes = Set(Self.commands.map(\.1.type))
        #expect(commandTypes == ["board", "whiteboard", "speak", "cancelSpeech", "listen", "caption", "turnState",
                                 "hostCall", "hostStream", "trace", "analytics", "boards", "boardOpened", "settings", "boardSync"])
    }

    @Test("every envelope carries the protocol version")
    func envelopeCarriesVersion() throws {
        for (_, value) in Self.events {
            let object = try JSONSerialization.jsonObject(with: Self.encode(value)) as? [String: Any]
            #expect(object?["v"] as? Int == CoreProtocol.version)
            #expect(object?["type"] as? String == value.type)
            #expect(object?["body"] is [String: Any])
        }
        for (_, value) in Self.commands {
            let object = try JSONSerialization.jsonObject(with: Self.encode(value)) as? [String: Any]
            #expect(object?["v"] as? Int == CoreProtocol.version)
            #expect(object?["type"] as? String == value.type)
        }
    }

    @Test("an unknown type decodes to .unknown instead of failing")
    func unknownTypes() throws {
        #expect(try Self.decode(CoreEvent.self, Self.fixture("event.unknown")) == .unknown(type: "pointerTrail"))
        #expect(try Self.decode(CoreCommand.self, Self.fixture("command.unknown")) == .unknown(type: "sourceResults"))
        let op = Data(#"{"v":1,"type":"board","body":{"op":"camera","zoom":2}}"#.utf8)
        #expect(try Self.decode(CoreCommand.self, op) == .board(.unknown(op: "camera")))
        // A newer envelope is skipped (its body may mean something else now), not read as v1; a missing `v` is v1.
        let newer = Data(#"{"v":2,"type":"caption","body":{"text":"hi","extra":[1,2]}}"#.utf8)
        #expect(try Self.decode(CoreCommand.self, newer) == .unknown(type: "caption"))
        let newerEvent = Data(#"{"v":3,"type":"userText","body":{"text":"hi"}}"#.utf8)
        #expect(try Self.decode(CoreEvent.self, newerEvent) == .unknown(type: "userText"))
        let unversioned = Data(#"{"type":"caption","body":{"text":"hi"}}"#.utf8)
        #expect(try Self.decode(CoreCommand.self, unversioned) == .caption("hi"))
    }

    @Test("start is read leniently, as the TypeScript reader reads it: a key left out is its default")
    func lenientStart() throws {
        let bare = Data(#"{"v":1,"type":"start","body":{}}"#.utf8)
        #expect(try Self.decode(CoreEvent.self, bare) == .start(StartConfig()))
        let partial = Data(#"{"v":1,"type":"start","body":{"skillPacks":["learn"]}}"#.utf8)
        #expect(try Self.decode(CoreEvent.self, partial) == .start(StartConfig(skillPacks: ["learn"])))
    }

    @Test("a host reply of null is ok(null), not an error")
    func hostReplyNull() throws {
        let data = Data(#"{"v":1,"type":"hostReply","body":{"callID":1,"ok":null}}"#.utf8)
        #expect(try Self.decode(CoreEvent.self, data) == .hostReply(callID: 1, result: .ok(.null)))
    }

    @Test("JSONValue keeps booleans and numbers apart")
    func jsonValueKinds() throws {
        let data = Data(#"{"a":true,"b":1,"c":0,"d":"1","e":[false,null,2.5],"f":{}}"#.utf8)
        let value = try Self.decode(JSONValue.self, data)
        #expect(value == ["a": true, "b": 1, "c": 0, "d": "1", "e": [false, nil, 2.5], "f": .object([:])])
    }

    @Test("Heard keeps every chunk's outcome")
    func heardRoundTrips() throws {
        let heard = Self.heard
        #expect(heard.chunks.map(\.playback) == [.complete, .notPlayed])
        #expect(try Self.decode(Heard.self, Self.encode(heard)) == heard)
    }

    // MARK: RunEvent

    static var answer: LookupAnswer {
        let node = LookupDebrief.Node(id: "a", label: "Client", detail: "the caller")
        let edge = LookupDebrief.Edge(from: "a", to: "b", carries: "SYN")
        let message = LookupDebrief.Message(from: "client", to: "server", label: "SYN", duration: "1 ms")
        var answer = LookupAnswer(
            spoken: "Three packets open it.", detail: "SYN, SYN-ACK, ACK.", costUSD: 0.25, sessionID: "s-1",
            facts: "[1]", records: "[2]", terms: [LookupTerm(term: "SYN", explanation: "synchronise")],
            debrief: LookupDebrief(
                background: "bg", goal: "goal", changes: [.init(file: "a.swift", why: "fix", hunk: "@@")],
                figure: .flow(nodes: [node], edges: [edge]), verified: ["built"], notVerified: ["ui"],
                findings: [.init(severity: .high, file: "a.swift", line: 3, finding: "race")], didDo: ["read"],
                decisions: [.init(decision: "keep", alternatives: [.init(alternative: "drop", whyNot: "slow")])],
                openQuestions: ["why?"], complete: true),
            units: [LookupUnit(
                kind: .world, title: "Window", body: "body", evidence: ["e"], whyShown: "why", nodes: [node],
                edges: [edge], participants: ["client", "server"], messages: [message], items: ["i"],
                columns: ["c"], rows: [["r"]], shape: .exchange, instance: "inst", leavesOut: "out", figure: "fig",
                frames: [.init(caption: "cap", litNodes: ["a"], litEdges: ["a-b"], readout: "r", carries: "c")],
                predict: .init(question: "q", choices: ["x", "y"], answer: "x", why: "w"),
                variants: [.init(name: "v", nodes: [node], edges: [edge], participants: ["p"], messages: [message],
                                 frames: [])],
                inputs: [.init(id: "w", label: "Window", min: 1, max: 10, step: 1, value: 4, unit: "pkts")],
                readouts: [.init(id: "t", label: "Throughput", unit: "Mb/s")], function: "w * 2",
                basis: .illustrative, assumptions: ["no loss"], summary: "s",
                chart: .init(inputID: "w", readoutIDs: ["t"]), prose: "p", tryThis: "t", handOff: "h")],
            media: .init(kind: .loop, reason: "r", title: "t", summary: "s", narration: "n", targetUnitTitles: ["Window"]),
            preview: .init(url: "https://example.com", title: "Example"),
            recipe: ServeRecipe(kind: .devServer, command: "npm run dev", cwd: "web", portHint: 5173, title: "Web"),
            mode: .explanation, promise: "p", usualAnswer: "u", followUps: ["next?"],
            memories: [BoardMemory(source: "/tmp/a.md", title: "A", text: "t", locator: "l",
                                   recordedAt: Date(timeIntervalSince1970: 1_700_000_000))],
            report: .init(notice: "n", claims: [.init(text: "c", source: "s")],
                          changes: [.init(target: "a", why: "b")],
                          consent: .init(effect: .other("posting"), question: "Post it?"),
                          consentCondition: .init(met: false, evidence: "none")),
            images: [LookupImage(url: "https://example.com/a.png", shows: "a", source: "s")], verdict: "ok")
        answer.inputTokens = 10
        answer.outputTokens = 20
        answer.plan = "plan"
        answer.planSkill = "explain"
        answer.planMissing = ["x"]
        return answer
    }

    static var run: WorkRun {
        var run = WorkRun(
            id: job, brief: "find the handshake",
            originalRequestBrief: "orig", cwd: "/repo", parentSessionID: "parent", resumeID: "resume",
            forkSessionID: "fork", resumeModel: .pinnedAtStart, verb: .codex,
            scope: .board(id: board, sessionID: "sess"), startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            state: .running, finishedAt: Date(timeIntervalSince1970: 1_700_000_060), model: "gpt",
            reasoningEffort: .high, lane: .typed, activity: ["reading"],
            events: [AgentStreamEvent(kind: .toolUse(id: "t1", name: "Read", inputJSON: "{}"),
                                      at: Date(timeIntervalSince1970: 1_700_000_001), parent: "p", status: "ok")],
            originIslandID: "o", result: ResultDestination(amends: Address(surface: "s", part: "b"), hangsOff: "task-island"),
            reader: "r",
            form: .whatIf, said: "said", purpose: .author, deliveredBrief: "delivered", taskID: board)
        run.stoppedAtLimit = true
        return run
    }

    @Test("every RunEvent round-trips with every field of the run")
    func runEventRoundTrips() throws {
        var answered = Self.run
        answered.state = .answered(Self.answer)
        var failed = Self.run
        failed.state = .failed("It stopped.")
        let events: [RunEvent] = [
            .started(Self.run),
            .agent(Self.run, AgentStreamEvent(kind: .text(text: "hi"), at: Date(timeIntervalSince1970: 1_700_000_002))),
            .answered(answered, Self.answer),
            .failed(failed, "It stopped."),
            .cancelled(Self.run),
        ]
        for event in events {
            let record = RunEventRecord(cursor: RunCursor(4), event: event)
            #expect(try Self.decode(RunEventRecord.self, Self.encode(record)) == record)
        }
        let scope = ConversationScope.session(id: "s")
        #expect(try Self.decode(ConversationScope.self, Self.encode(scope)) == scope)
    }

    @Test("a run's live hand-offs stay off the wire")
    func runDropsLiveHandOffs() throws {
        var run = Self.run
        run.agentBrief = "brief"
        let decoded = try Self.decode(WorkRun.self, Self.encode(run))
        #expect(decoded.agentBrief == nil)
        #expect(decoded.presentation == nil)
        var expected = run
        expected.agentBrief = nil
        #expect(decoded == expected)
    }
}
