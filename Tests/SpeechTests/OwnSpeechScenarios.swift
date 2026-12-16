import Testing
import Foundation
@testable import Base

// What Ada played, what the mic heard back and when, and whether it is her echo or the person.

struct EchoScenario: CustomTestStringConvertible, Sendable {
    let name: String
    /// Text and the second its audio started.
    let played: [(text: String, at: TimeInterval)]
    /// Second playback stopped; nil while it still plays.
    var endedAt: TimeInterval? = nil
    let heard: String
    /// Second the text arrived.
    let at: TimeInterval
    /// Second the recogniser gave the first words; nil uses `at`.
    var startedAt: TimeInterval? = nil
    var captureDelay: TimeInterval = 0.3
    let expected: OwnSpeechEcho.Verdict

    var testDescription: String { name }
}

@Suite("OwnSpeechScenarios")
struct OwnSpeechScenarios {

    static let chasm = "I'll walk you through PR 13154, which changes how CHASM namespace"
    static let peers = "The PR changes how the source picks peers for namespace replication and records which peers are"
    static let register = "You register or update a namespace."

    static let echoes: [EchoScenario] = [
        .init(name: "reply start: I'm adding -> Hi", played: [("I'm adding the answer to the island", 0)],
              heard: "Hi,", at: 0.6, expected: .echo),
        .init(name: "reply start: I'm adding -> I am I that", played: [("I'm adding the answer to the island", 0)],
              heard: "I am I that", at: 1.0, expected: .echo),
        .init(name: "reply start: I'm adding -> I am, I did", played: [("I'm adding the answer to the island", 0)],
              heard: "I am, I did.", at: 1.3, expected: .echo),
        .init(name: "the source -> a source", played: [("When the source decides which clusters should receive a", 0)],
              heard: "When a source decides", at: 1.8, expected: .echo),
        .init(name: "register or update -> register for updated",
              played: [(register, 0), ("The source chooses peers from the namespace cluster list.", 2.0)],
              heard: "register for updated", at: 2.2, expected: .echo),
        .init(name: "card you can -> cards you could",
              played: [("We have two questions on the card you can answer now.", 0)],
              heard: "cards you could", at: 3.2, expected: .echo),
        .init(name: "whole sentence heard back",
              played: [("I recommend supporting Slotted Mac, one interface for Linux.", 0)],
              heard: "I recommend supporting Slotted Mac, one interface for Linux.", at: 4.0, startedAt: 1.0,
              expected: .echo),
        .init(name: "oscillator -> oscillating",
              played: [("So it acts like a cleaner oscillator that follows a brow curve", 0)],
              heard: "cleaner oscillating that follows", at: 3.6, expected: .echo),
        .init(name: "backchannel over her", played: [(register, 0)], heard: "mhm", at: 1.0, expected: .echo),
        .init(name: "okay over her", played: [(register, 0)], heard: "okay", at: 1.0, expected: .echo),
        .init(name: "tail echo after playback ends", played: [("Here is the plan for today.", 0)], endedAt: 2.0,
              heard: "plan for today", at: 2.9, expected: .echo),
    ]

    /// Misheard words (number spoken as words, "with" for "which") or swapped order: need sound-alike matching.
    static let misheard: [EchoScenario] = [
        .init(name: "PR number misheard", played: [(chasm, 0)],
              heard: "I'll walk you through PR thirty five words with", at: 3.0, expected: .echo),
        .init(name: "records which -> record with", played: [(peers, 0)],
              heard: "record with", at: 6.8, expected: .echo),
        .init(name: "you register or -> to register for", played: [(register, 0)],
              heard: "to register for a", at: 2.0, expected: .echo),
        .init(name: "and recorded -> recorded and",
              played: [("The addressed delivery sends its target and recorded removal information.", 0)],
              heard: "recorded and", at: 3.4, expected: .echo),
    ]

    static let people: [EchoScenario] = [
        .init(name: "uh no", played: [(register, 0)], heard: "Uh, no.", at: 1.5, expected: .person("Uh, no.")),
        .init(name: "a question over her", played: [(chasm, 0)],
              heard: "What allowed you to run that way?", at: 3.0,
              expected: .person("What allowed you to run that way?")),
        .init(name: "a new request with cancel", played: [(peers, 0)],
              heard: "Start a new agent. Uh, I think we can cancel that one.", at: 4.0,
              expected: .person("Start a new agent. Uh, I think we can cancel that one.")),
        .init(name: "stop over her", played: [(register, 0)], heard: "stop", at: 1.0, expected: .person("stop")),
        .init(name: "wait over her", played: [(register, 0)], heard: "wait", at: 1.0, expected: .person("wait")),
        .init(name: "her words repeated 4 s later",
              played: [("The PR changes how the source picks peers for namespace replication", 0)], endedAt: 4.0,
              heard: "namespace replication, what's that?", at: 8.0, startedAt: 7.6,
              expected: .person("namespace replication, what's that?")),
        .init(name: "echo then the person", played: [("When the source decides which clusters should receive a", 0)],
              heard: "when the source decides how about we skip this part", at: 3.0,
              expected: .person("how about we skip this part")),
        .init(name: "backchannel with nothing played", played: [], heard: "okay", at: 1.0, expected: .person("okay")),
    ]

    @Test("her own words heard back are echo", arguments: echoes)
    func echo(_ scenario: EchoScenario) { #expect(Self.run(scenario).personWords == scenario.expected.personWords) }

    @Test("misheard echo is echo", arguments: misheard)
    func misheardEcho(_ scenario: EchoScenario) { #expect(Self.run(scenario).personWords == scenario.expected.personWords) }

    @Test("the person's words are the person's", arguments: people)
    func person(_ scenario: EchoScenario) { #expect(Self.run(scenario).personWords == scenario.expected.personWords) }

    @Test("words cut before they played cannot come back as echo")
    func cutWordsAreNotEcho() {
        let clock = ScenarioClock()
        let recent = RecentSpeech(now: { clock.now })
        let text = "Here is the plan. Then we review the open pull requests together."
        recent.record(text)
        recent.setPlaying(true)
        clock.now = Date(timeIntervalSince1970: 1.5)
        let tag = UtteranceTag(id: 1, owner: nil, text: text)
        recent.cut(UtterancePlayback(tag: tag, outcome: .cut, framesGenerated: 100, framesPlayed: 27))
        recent.setPlaying(false)
        clock.now = Date(timeIntervalSince1970: 2.0)
        #expect(recent.verdict(heard: "the plan", startedAt: nil, source: .partial) == .echo)
        #expect(recent.verdict(heard: "open pull requests together", startedAt: nil, source: .partial)
                == .person("open pull requests together"))
    }

    static func run(_ scenario: EchoScenario) -> OwnSpeechEcho.Verdict {
        let clock = ScenarioClock()
        let recent = RecentSpeech(now: { clock.now }, captureDelay: { scenario.captureDelay })
        for item in scenario.played {
            clock.now = Date(timeIntervalSince1970: item.at)
            recent.setPlaying(true)
            recent.record(item.text)
        }
        if let ended = scenario.endedAt {
            clock.now = Date(timeIntervalSince1970: ended)
            recent.setPlaying(false)
        }
        clock.now = Date(timeIntervalSince1970: scenario.at)
        let started = scenario.startedAt.map { Date(timeIntervalSince1970: $0) }
        return recent.verdict(heard: scenario.heard, startedAt: started, source: .partial)
    }
}

final class ScenarioClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 0)
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}
