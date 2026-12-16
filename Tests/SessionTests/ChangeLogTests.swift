import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

/// The central record's change log: events kept until the topic changes,
/// not a 90-second ring of five sentences.
struct ChangeLogTests {

    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func node(_ id: String, _ label: String, x: Double, author: CanvasObject.Author = .user) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: 0, width: 100, height: 40), label: label,
                     author: author)
    }

    @Test("each named edit derives one event and one sentence", arguments: [
        ("added", "You added Retry."),
        ("moved", "You moved Retry after Fail."),
        ("renamed", "You renamed Try to Retry."),
        ("connected", "You connected Fail to Retry."),
        ("deleted", "You removed Retry."),
    ])
    func derivedSentences(action: String, expected: String) throws {
        let retry = node("n2", "Retry", x: 0)
        let labels = ["n1": "Fail", "n2": "Retry"]
        let event: ChangeLog.Event?
        switch action {
        case "added":
            event = ChangeLog.event(before: nil, after: retry, who: .user, at: start)
        case "moved":
            var moved = retry
            moved.frame.origin.x = 300
            event = ChangeLog.event(before: retry, after: moved, who: .user, at: start, movedAfter: "Fail")
        case "renamed":
            event = ChangeLog.event(before: node("n2", "Try", x: 0), after: retry, who: .user, at: start)
        case "connected":
            let edge = CanvasObject(id: "e1", kind: .edge, frame: .zero, author: .user,
                                    edge: .init(from: "n1", to: "n2"))
            event = ChangeLog.event(before: nil, after: edge, who: .user, at: start, labelFor: { labels[$0] })
        default:
            event = ChangeLog.event(before: retry, after: nil, who: .user, at: start)
        }
        let derived = try #require(event)
        #expect(derived.what.rawValue == action)
        #expect(ChangeLog.sentence(for: derived) == expected)
    }

    @Test("a resize is not one of the named edits")
    func resizeIsNotAnEvent() {
        let before = node("n2", "Retry", x: 0)
        var after = before
        after.frame.size.width = 300
        #expect(ChangeLog.event(before: before, after: after, who: .user, at: start) == nil)
    }

    @Test("a model edit is spoken in the first person")
    func modelEditSentence() {
        let event = ChangeLog.Event(who: .collaboration, what: .added, objectID: "n3", label: "Done", at: start)
        #expect(ChangeLog.sentence(for: event) == "I added Done.")
    }

    @Test("events stay past 90 seconds and clear only when the topic changes")
    func keptUntilTopicChanges() {
        var log = ChangeLog(topic: "retry flow")
        log.record(.init(who: .user, what: .moved, objectID: "n2", label: "Retry", at: start, relatedLabel: "Fail"))
        for offset in 1...6 {
            log.record(.init(who: .user, what: .added, objectID: "x\(offset)", label: "Step \(offset)",
                             at: start.addingTimeInterval(Double(offset) * 30)))
        }
        // Seven events, three and a half minutes apart from first to last:
        // the old ring would have kept five and aged the first one out.
        #expect(log.events.count == 7)
        #expect(log.sentences.first == "You moved Retry after Fail.")

        log.topicChanged(to: "  Retry Flow ")
        #expect(log.events.count == 7)

        log.topicChanged(to: "pricing")
        #expect(log.events.isEmpty)
        #expect(log.topic == "pricing")
    }

    @Test("the cap drops the oldest event")
    func capDropsOldest() {
        var log = ChangeLog(cap: 3)
        for index in 0..<5 {
            log.record(.init(who: .user, what: .added, objectID: "n\(index)", label: "N\(index)", at: start))
        }
        #expect(log.events.map(\.objectID) == ["n2", "n3", "n4"])
        #expect(ChangeLog.defaultCap == 50)
    }

    @Test("the Jev form is JSON-serializable and carries the related label")
    func jevForm() throws {
        var log = ChangeLog()
        log.record(.init(who: .user, what: .moved, objectID: "n2", label: "Retry", at: start, relatedLabel: "Fail"))
        let events = log.jevEvents
        #expect(JSONSerialization.isValidJSONObject(events))
        let first = try #require(events.first)
        #expect(first["who"] as? String == "user")
        #expect(first["what"] as? String == "moved")
        #expect(first["relatedLabel"] as? String == "Fail")
        #expect(first["previousLabel"] == nil)
    }
}
