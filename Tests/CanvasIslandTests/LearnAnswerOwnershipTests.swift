import Foundation
import Testing
@testable import Base
@testable import Compose

@Suite("Learn answer ownership")
@MainActor
struct LearnAnswerOwnershipTests {
    private func example() throws -> ExampleRecord {
        let form = try #require(ExampleForm.parse([
            "things": [["id": "first", "label": "First"], ["id": "second", "label": "Second"],
                       ["id": "third", "label": "Third"]],
            "holders": [["id": "active", "label": "Active, front first", "holds": ["first", "second"]]],
            "steps": [["title": "Replace tail", "do": [
                ["op": "take", "thing": "second"],
                ["op": "put", "thing": "third", "into": "active", "at": "front"]]]]
        ]))
        return try #require(form.lowered().record)
    }

    private func instructions(_ record: ExampleRecord) -> AuthorInstructions {
        var instructions = AuthorInstructions()
        instructions.companionOf = "the-chosen-picture"
        instructions.exampleRecord = record
        instructions.sections = ["why", "questions"]
        var recipe = PresentationSkill(id: "owned-example")
        recipe.presentation = .init([
            "layers": ["definition", "math", "code"],
            "offers": [
                ["id": "definition", "says": "Define this idea.", "action": "section", "section": "definition"],
                ["id": "math", "says": "Show its formula.", "action": "section", "section": "formal"],
                ["id": "code", "says": "Walk its code.", "action": "section", "section": "code"]
            ]
        ])
        instructions.recipeSkill = recipe
        return instructions
    }

    @Test("A completed reply and the replayed order land together without another author")
    func completedAnswerUsesExecutableStates() throws {
        let record = try example()
        let spoken = "The second item leaves. The new item goes to the front."
        let source = AuthoringRunner.Request.Source.voiceTurn(question: "Why?", outline: spoken, context: .init())
        let text = try #require(LearnAnswerCompile.document(source: source, title: "Same example",
                                                            instructions: instructions(record)))
        #expect(text.contains("Prose(" + OpenUILang.string(spoken) + ")"))
        #expect(text.contains("Active, front first: Third, First"))
        #expect(!text.contains("Active, front first: Third, First, Second"))
        #expect(AuthoringCoordinator.structuralErrors(in: text).isEmpty)
    }

    @Test("An amendment preserves other layers and replaces its owned answer once")
    func amendmentsKeepOtherLayersAndReplaceAnswer() throws {
        let instructions = instructions(try example())
        let first = try #require(LearnAnswerCompile.document(
            source: .voiceTurn(question: "q", outline: "First explanation.", context: .init()),
            title: "Example", instructions: instructions))
        let previous = OpenUILang.upsertingRootChild("definition", statement: "definition = Part(\"definition\", [terms])",
                                                     in: first) + "\nterms = Prose(\"Keep this definition.\")"
        let next = try #require(LearnAnswerCompile.document(
            source: .amend(existingDocument: previous, question: "again", anchorBlockID: "why",
                           material: .voiceTurn(outline: "A clearer explanation.", context: .init())),
            title: "Example", instructions: instructions))
        #expect(next.contains("Keep this definition."))
        #expect(!next.contains("First explanation."))
        #expect(next.contains("A clearer explanation."))
        #expect(OpenUILang.statementIDs(in: next).filter { $0 == "recorded_why" }.count == 1)
        #expect(AuthoringCoordinator.structuralErrors(in: next).isEmpty)
    }

    @Test("An unrelated turn cannot reuse a board's last example, and unfinished pictures keep their writer")
    func scopedRecordRequired() throws {
        let source = AuthoringRunner.Request.Source.voiceTurn(question: "another subject", outline: "New answer.", context: .init())
        var chosen = instructions(try example())
        chosen.exampleRecord = nil
        #expect(LearnAnswerCompile.document(source: source, title: "New subject", instructions: chosen) == nil)
        chosen = instructions(try example())
        chosen.whatIf = "an-alternative"
        #expect(LearnAnswerCompile.document(source: source, title: "New subject", instructions: chosen) == nil)
    }

    @Test("A status label cannot change membership; removing an item changes the drawing's record")
    func membershipHasOneOperationOwner() throws {
        let form = try #require(example().primitives)
        let initial = form.startSnapshot().snapshot
        let renamed = form.applying(.set(thing: "second", name: "status", value: "outside"), to: initial).snapshot
        #expect(renamed.holders["active"] == ["first", "second"])
        let removed = form.applying(.take(thing: "second"), to: renamed).snapshot
        #expect(removed.holders["active"] == ["first"])
    }

    @Test("A layer requiring an equation keeps its structured author instead of copying symbol-free speech")
    func structuredLayerKeepsUnspokenContent() throws {
        let anchor = "symbolic-ownership-fixture"
        LayerContract.register(.init(id: anchor, parts: [
            .init(id: "formula", component: "Equation/CodeBlock"),
            .init(id: "symbols", component: "Term")
        ], voice: "Speak only the plain meaning."))
        var chosen = instructions(try example())
        chosen.sections = [anchor, "questions"]
        let result = LearnAnswerCompile.document(
            source: .voiceTurn(question: "Show the mathematical rule.", outline: "It combines the values.", context: .init()),
            title: "Rule", instructions: chosen)
        #expect(result == nil, "The normal author must provide the formula and definitions absent from speech")
    }

    @Test("The companion keeps clickable declared questions and does not duplicate them on amendment")
    func mandatoryQuestionsStayAvailable() throws {
        let chosen = instructions(try example())
        let first = try #require(LearnAnswerCompile.document(
            source: .voiceTurn(question: "Why?", outline: "One item replaces another.", context: .init()),
            title: "Example", instructions: chosen))
        #expect(AuthoringCoordinator.partAnchors(in: first).contains("questions"))
        #expect(first.contains("@ToAssistant(\"Show its formula.\")"))
        #expect(first.contains("@ToAssistant(\"Walk its code.\")"))
        let next = try #require(LearnAnswerCompile.document(
            source: .amend(existingDocument: first, question: "Explain again.", anchorBlockID: "why",
                           material: .voiceTurn(outline: "The replacement keeps the order.", context: .init())),
            title: "Example", instructions: chosen))
        #expect(OpenUILang.statementIDs(in: next).filter { $0 == "recorded_questions" }.count == 1)
        #expect(next.contains("@ToAssistant(\"Show its formula.\")"))
    }
}
