import Foundation
import Testing
@testable import Base
@testable import Work

// When a board has no meaningful name after its first turn — a headless board, or one attached to a session
// the transcript has not titled yet — ONE haiku call names it from what was said.

/// A `claude` stand-in: drains stdin into `captureFile` when asked, then emits a fixed envelope and exits.
private func fakeClaude(emitting json: String, status: Int32 = 0,
                        captureFile: String? = nil) throws -> (binary: String, args: [String]) {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("fake-namer-\(UUID()).sh").path
    let capture = captureFile.map { "cat > '\($0)'" } ?? "cat > /dev/null"
    try "#!/bin/sh\n\(capture)\nprintf '%s' '\(json)'\nexit \(status)\n"
        .write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (path, [])
}

private func user(_ text: String) -> ConversationMessage { .init(role: .user, text: text) }
private func canvas(_ text: String) -> ConversationMessage { .init(role: .assistant, text: text) }

extension ProcessGlobalStateTests {

@Suite(.serialized)
struct BoardNamerTests {

    @Test("names a conversation from its first turns")
    func namesAConversation() throws {
        let options = BoardNamer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"name":"YouTube transcription for gbrain"}}"#))
        #expect(BoardNamer.name(from: [user("can you transcribe this video")], options: options)
                == "YouTube transcription for gbrain")
    }

    @Test("a model that returns garbage names nothing — a board keeps the name it has")
    func garbageIsNil() throws {
        // Never a stated failure to the person.
        let options = BoardNamer.Options(commandOverride: try fakeClaude(emitting: "not json at all"))
        #expect(BoardNamer.name(from: [user("hello")], options: options) == nil)
    }

    @Test("a model that exits non-zero names nothing")
    func nonZeroExitIsNil() throws {
        let options = BoardNamer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"name":"x"}}"#, status: 3))
        #expect(BoardNamer.name(from: [user("hello")], options: options) == nil)
    }

    @Test("a binary that is not there names nothing")
    func missingBinaryIsNil() {
        let options = BoardNamer.Options(commandOverride: ("/nonexistent/claude", []))
        #expect(BoardNamer.name(from: [user("hello")], options: options) == nil)
    }

    @Test("no user turn: nothing is asked and nothing is named")
    func noTurnsMeansNoCall() {
        // The override points at a binary that would fail loudly if run.
        let options = BoardNamer.Options(commandOverride: ("/nonexistent/claude-must-not-run", []))
        #expect(BoardNamer.name(from: [], options: options) == nil)
        #expect(BoardNamer.name(from: [canvas("I went and looked")], options: options) == nil)
    }

    @Test("a name over sixty characters is truncated, never shown in full")
    func longNameIsTruncated() throws {
        let long = "A very long name the model produced despite being asked for five words at most"
        let options = BoardNamer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"name":"\#(long)"}}"#))
        guard let name = BoardNamer.name(from: [user("hi")], options: options) else {
            Issue.record("expected a name"); return
        }
        #expect(name.count <= BoardNamer.maxNameLength)
        #expect(name.hasPrefix("A very long name"))
    }

    @Test("quotes and trailing punctuation the model added anyway are stripped")
    func normalisesTheAnswer() throws {
        let options = BoardNamer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"name":"\"Board naming.\""}}"#))
        #expect(BoardNamer.name(from: [user("hi")], options: options) == "Board naming")
    }

    @Test("a whitespace-only name is no name")
    func blankNameIsNil() throws {
        let options = BoardNamer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"name":"   "}}"#))
        #expect(BoardNamer.name(from: [user("hi")], options: options) == nil)
    }

    // MARK: - What is sent

    @Test("only the first three USER turns are sent, and no more than six hundred characters")
    func promptIsCapped() {
        // The board is named from how the conversation OPENS.
        let turns = [user("first thing"), canvas("a reply nobody needs to name a board"),
                     user("second thing"), user(String(repeating: "z", count: 2_000)),
                     user("fourth thing")]
        let prompt = BoardNamer.prompt(for: turns)
        #expect(prompt.contains("first thing"))
        #expect(prompt.contains("second thing"))
        #expect(!prompt.contains("fourth thing"), "the fourth user turn is past the cap")
        #expect(!prompt.contains("a reply nobody needs"), "Canvas's own turns are not what the board is about")
        #expect(prompt.count < 1_200, "the conversation excerpt is bounded, whatever the turns hold")
    }

    @Test("the brief reaches the model on stdin, not as an argument")
    func briefGoesOverStdin() throws {
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("namer-stdin-\(UUID()).txt").path
        let options = BoardNamer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"name":"Named"}}"#,
                                            captureFile: capture))
        _ = BoardNamer.name(from: [user("transcribe this video for me")], options: options)
        let sent = try String(contentsOfFile: capture, encoding: .utf8)
        #expect(sent.contains("transcribe this video for me"))
    }

    @Test("the call is haiku, structured, and carries no budget cap")
    func commandShape() {
        let args = BoardNamer.arguments(options: BoardNamer.Options())
        #expect(args.contains("--model"))
        #expect(args.contains("claude-haiku-4-5"))
        #expect(args.contains("--json-schema"))
        #expect(!args.contains("--max-budget-usd"), "budget caps are off by decision (VOI-71)")
    }

    // MARK: - What is worth naming, and what is not

    @Test("a greeting is not something to name a board after")
    func greetingsAreNotSubstantive() {
        for greeting in ["hello", "Hi.", "hey!", "Thanks", "ok", "YES", "no", "  testing  "] {
            #expect(!BoardNamer.isSubstantiveTurn(greeting), "\(greeting) is not a brief")
        }
        #expect(!BoardNamer.isSubstantiveTurn("add a file"), "five words or fewer says too little")
        #expect(!BoardNamer.isSubstantiveTurn(""))
    }

    @Test("six words that are not a greeting are worth naming a board after")
    func sixWordsAreSubstantive() {
        #expect(BoardNamer.isSubstantiveTurn("add a hello file containing the word hi"))
        #expect(BoardNamer.isSubstantiveTurn("hello, can you look at the failing test"),
                "a greeting only disqualifies a message that is ONLY a greeting")
    }

    @Test("a generic label is not a name — the board keeps its default instead")
    func genericNamesAreRejected() {
        for generic in ["New Conversation", "conversation", "Chat", "untitled", "New Board",
                        "Hello", "greeting", "ab", "x", "  "] {
            #expect(BoardNamer.isGenericName(generic), "\(generic) tells a person nothing")
        }
        #expect(!BoardNamer.isGenericName("Hello file scratch"))
        #expect(!BoardNamer.isGenericName("YouTube transcription for gbrain"))
    }

    @Test("the prompt forbids a generic label in so many words")
    func promptForbidsGenericLabels() {
        let prompt = BoardNamer.prompt(for: [user("add a hello file containing the word hi")])
        #expect(prompt.contains("Never a generic label"))
        #expect(prompt.contains("two to five words"))
    }

    @Test("parse accepts both envelope shapes claude -p emits")
    func parseEnvelopes() {
        #expect(BoardNamer.parse(Data(#"{"structured_output":{"name":"a"}}"#.utf8)) == "a")
        #expect(BoardNamer.parse(Data(#"{"result":"{\"name\":\"b\"}"}"#.utf8)) == "b")
        #expect(BoardNamer.parse(Data(#"{"result":""}"#.utf8)) == nil)
    }
}

}
