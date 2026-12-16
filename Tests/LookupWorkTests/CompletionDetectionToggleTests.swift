import Foundation
import Testing
@testable import Work

// VOI-232: the completion-detection toggle's rule moved out of AppModel.
// Turning it on asks once (the dialog stays in the app); the manual answer
// prepares the instructions and changes nothing; turning it off never asks.

@MainActor
private final class Recorder: CompletionDetecting {
    var set: [Bool] = []
    func setCompletionDetection(_ enabled: Bool) { set.append(enabled) }
}

@MainActor
@Suite("CompletionDetectionToggle")
struct CompletionDetectionToggleTests {

    private func defaults() -> UserDefaults {
        let name = "completion-toggle-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("the manual answer prepares the instructions and does not turn detection on")
    func manualAnswer() {
        let target = Recorder()
        let toggle = CompletionDetectionToggle(target: target, defaults: defaults())
        var asked = 0
        var prepared = 0
        toggle.set(true, confirm: { asked += 1; return .manual }, prepareManualInstall: { prepared += 1 })
        #expect(asked == 1)
        #expect(prepared == 1)
        #expect(target.set.isEmpty)
        #expect(!toggle.hasAcceptedAutomaticInstall)
    }

    @Test("cancel changes nothing")
    func cancelAnswer() {
        let target = Recorder()
        let toggle = CompletionDetectionToggle(target: target, defaults: defaults())
        toggle.set(true, confirm: { .cancel }, prepareManualInstall: { Issue.record("prepared on cancel") })
        #expect(target.set.isEmpty)
    }

    @Test("the automatic answer is remembered: detection turns on, and the next time nobody is asked")
    func automaticAnswerAskedOnce() {
        let target = Recorder()
        let toggle = CompletionDetectionToggle(target: target, defaults: defaults())
        var asked = 0
        toggle.set(true, confirm: { asked += 1; return .automatic }, prepareManualInstall: {})
        toggle.set(true, confirm: { asked += 1; return .cancel }, prepareManualInstall: {})
        #expect(asked == 1)
        #expect(target.set == [true, true])
        #expect(toggle.hasAcceptedAutomaticInstall)
    }

    @Test("turning it off never asks")
    func offNeverAsks() {
        let target = Recorder()
        let toggle = CompletionDetectionToggle(target: target, defaults: defaults())
        toggle.set(false, confirm: { Issue.record("asked to turn off"); return .cancel }, prepareManualInstall: {})
        #expect(target.set == [false])
    }
}
