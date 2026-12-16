import Foundation
import Testing
@testable import Base
@testable import Stage

// Which engine speaks a notification, and what happens when the ANE is busy.

@Suite("Which engine speaks, and when it steps aside")
struct SpeechRoutePolicyTests {

    @Test("the system voice is used whenever the person chose it")
    func systemChoiceIsHonoured() {
        for kind in [PlaybackKind.reply, .announcement] {
            #expect(SpeechRoutePolicy.route(kind: kind, choice: .system,
                                            pocketReady: true, contended: false) == .systemVoice)
        }
    }

    /// The existing fallback discipline, unchanged: never silence, never a dropped utterance.
    @Test("PocketTTS that is not ready always falls back rather than waiting or dropping")
    func notReadyAlwaysFallsBack() {
        for kind in [PlaybackKind.reply, .announcement] {
            #expect(SpeechRoutePolicy.route(kind: kind, choice: .pocket,
                                            pocketReady: false, contended: false) == .systemVoice)
            #expect(SpeechRoutePolicy.route(kind: kind, choice: .pocket,
                                            pocketReady: false, contended: true) == .systemVoice)
        }
    }

    /// A notification, on an idle machine, with PocketTTS ready, speaks in PocketTTS.
    @Test("an announcement speaks in PocketTTS, like a reply does")
    func announcementsUsePocketTTS() {
        #expect(SpeechRoutePolicy.route(kind: .announcement, choice: .pocket,
                                        pocketReady: true, contended: false) == .pocketTTS)
        #expect(SpeechRoutePolicy.route(kind: .reply, choice: .pocket,
                                        pocketReady: true, contended: false) == .pocketTTS)
    }

    @Test("under contention the announcement steps aside and the reply does not")
    func contentionMovesOnlyAnnouncements() {
        #expect(SpeechRoutePolicy.route(kind: .announcement, choice: .pocket,
                                        pocketReady: true, contended: true) == .systemVoice,
                "an unsolicited sentence must not break up")
        #expect(SpeechRoutePolicy.route(kind: .reply, choice: .pocket,
                                        pocketReady: true, contended: true) == .pocketTTS,
                "the person asked for this voice and is waiting for this answer")
    }
}

@Suite("Recent starvation is the contention signal")
struct SpeechContentionMonitorTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("a machine that has never starved is not contended")
    func quietMachineIsNotContended() {
        let monitor = SpeechContentionMonitor()
        #expect(!monitor.isContended(at: start))
    }

    /// An underrun IS the measurement: the device queue reached zero while FluidAudio was still producing PCM.
    @Test("an underrun marks the machine contended for the length of the window")
    func underrunMarksContention() {
        let monitor = SpeechContentionMonitor(window: 60)
        monitor.recordUnderrun(at: start)

        #expect(monitor.isContended(at: start))
        #expect(monitor.isContended(at: start.addingTimeInterval(59)))
    }

    /// The window is bounded because contention is transient: the background agent whose CoreML model was
    /// resident finishes, and the next announcement should get the voice the person chose back.
    @Test("contention expires, so the good voice comes back")
    func contentionExpires() {
        let monitor = SpeechContentionMonitor(window: 60)
        monitor.recordUnderrun(at: start)
        #expect(!monitor.isContended(at: start.addingTimeInterval(61)))
    }

    @Test("a later underrun extends the window from itself, not from the first")
    func windowRunsFromTheLatestUnderrun() {
        let monitor = SpeechContentionMonitor(window: 60)
        monitor.recordUnderrun(at: start)
        monitor.recordUnderrun(at: start.addingTimeInterval(50))
        #expect(monitor.isContended(at: start.addingTimeInterval(100)))
        #expect(!monitor.isContended(at: start.addingTimeInterval(111)))
    }
}

// Whether the chosen voice is loaded before anything asks it to speak. A cold load takes far longer than
// that, so the FIRST announcement after launch always lost the race and later ones won — which is why it read
// as intermittent.
@Suite("Whether the chosen voice is warmed before anything speaks")
struct SpeechWarmUpPolicyTests {

    @Test("choosing PocketTTS is the request to load it")
    func pocketChoiceWarms() {
        #expect(SpeechRoutePolicy.shouldWarm(choice: .pocket))
    }

    /// The 939 MB download is the reason this guard exists.
    @Test("the system voice never fetches anything")
    func systemChoiceNeverWarms() {
        #expect(!SpeechRoutePolicy.shouldWarm(choice: .system))
    }

    @Test("every choice is decided, and only PocketTTS warms")
    func onlyPocketWarms() {
        for choice in TTSEngineChoice.allCases {
            #expect(SpeechRoutePolicy.shouldWarm(choice: choice) == (choice == .pocket))
        }
    }
}
