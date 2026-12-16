import Testing
import AVFoundation
import Foundation
@testable import EchoKit

/// Device-change bookkeeping of the shared audio engine; each test posts on its own `NotificationCenter`.
@Suite("SharedAudioEngine")
struct SharedAudioEngineTests {

    /// Collects what observers were told, from whatever thread told them.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [SharedAudioEngine.Change] = []
        func record(_ change: SharedAudioEngine.Change) {
            lock.lock(); seen.append(change); lock.unlock()
        }
        var changes: [SharedAudioEngine.Change] {
            lock.lock(); defer { lock.unlock() }
            return seen
        }
    }

    @Test("a configuration change on the current engine reaches every observer")
    func configurationChangeReachesObservers() {
        let center = NotificationCenter()
        let shared = SharedAudioEngine(notificationCenter: center)
        let first = Recorder(), second = Recorder()
        _ = shared.observe { first.record($0) }
        _ = shared.observe { second.record($0) }

        center.post(name: .AVAudioEngineConfigurationChange, object: shared.engine)

        #expect(first.changes == [.configurationChanged])
        #expect(second.changes == [.configurationChanged])
    }

    @Test("replace hands out a fresh engine and tells observers")
    func replaceTellsObservers() {
        let center = NotificationCenter()
        let shared = SharedAudioEngine(notificationCenter: center)
        let recorder = Recorder()
        _ = shared.observe { recorder.record($0) }
        let old = shared.engine

        let fresh = shared.replace()

        #expect(fresh !== old)
        #expect(shared.engine === fresh)
        #expect(recorder.changes == [.replaced])
    }

    @Test("a change posted for a replaced engine is not reported")
    func changeOnReplacedEngineIgnored() {
        let center = NotificationCenter()
        let shared = SharedAudioEngine(notificationCenter: center)
        let old = shared.engine
        shared.replace()
        let recorder = Recorder()
        _ = shared.observe { recorder.record($0) }

        center.post(name: .AVAudioEngineConfigurationChange, object: old)
        #expect(recorder.changes.isEmpty)

        center.post(name: .AVAudioEngineConfigurationChange, object: shared.engine)
        #expect(recorder.changes == [.configurationChanged])
    }

    @Test("a change on an engine it does not own is ignored")
    func changeOnUnrelatedEngineIgnored() {
        let center = NotificationCenter()
        let shared = SharedAudioEngine(notificationCenter: center)
        let recorder = Recorder()
        _ = shared.observe { recorder.record($0) }

        center.post(name: .AVAudioEngineConfigurationChange, object: AVAudioEngine())

        #expect(recorder.changes.isEmpty)
    }

    @Test("an observer that stopped observing hears nothing more")
    func stoppedObserverHearsNothing() {
        let center = NotificationCenter()
        let shared = SharedAudioEngine(notificationCenter: center)
        let kept = Recorder(), dropped = Recorder()
        _ = shared.observe { kept.record($0) }
        let token = shared.observe { dropped.record($0) }

        shared.stopObserving(token)
        center.post(name: .AVAudioEngineConfigurationChange, object: shared.engine)
        shared.replace()

        #expect(kept.changes == [.configurationChanged, .replaced])
        #expect(dropped.changes.isEmpty)
    }

    @Test("an attached player that is not playing does not count as output")
    func idlePlayerIsNotOutput() {
        let shared = SharedAudioEngine(notificationCenter: NotificationCenter())
        let player = AVAudioPlayerNode()
        shared.engine.attach(player)

        #expect(shared.isOutputPlaying == false)
    }
}
