import Testing
@testable import Base
@testable import Compose

@Suite("Source opening answer ownership")
@MainActor
struct SourceOpeningAnswerTests {
    private var hits: [SourceRecord.Hit] {
        let unit = SourceUnit(id: "one", kind: .section, label: "§3", title: "The measured result")
        return [.init(unit: unit, chunk: .init(unit: unit.id, text: "Source passage", offset: 0),
                      score: 1, by: .locator)]
    }

    @Test("A missing shared answer preserves the completed voice reply, including its qualifications")
    func fallbackCopiesSpokenAnswer() throws {
        let voice = "The result covers one setting. This passage does not establish a broader result."
        let answer = try #require(FollowUpDriver.sourceOpeningAnswer(spoken: voice, hits: hits + hits))
        #expect(answer.answer == voice)
        #expect(answer.spoken == voice)
        #expect(answer.labels == ["§3"])
        let section = answer.inserting(section: "ask-1", into: "root = Card([header])\nheader = CardHeader(\"Source\")")
        #expect(section.contains("Prose(" + OpenUILang.string(voice) + ")"))
        #expect(section.contains("Evidence([\"§3\"]"))
        #expect(AuthoringCoordinator.structuralErrors(in: section).isEmpty)
    }

    @Test("Empty or whitespace-only speech cannot become a fabricated answer", arguments: ["", " ", "\n\t"])
    func emptySpeechHasNoAnswer(spoken: String) {
        #expect(FollowUpDriver.sourceOpeningAnswer(spoken: spoken, hits: hits) == nil)
    }
}
