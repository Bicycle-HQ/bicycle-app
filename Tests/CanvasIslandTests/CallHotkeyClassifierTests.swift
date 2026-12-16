import Testing
@testable import Perceive

@Suite("Standalone call hotkey")
struct CallHotkeyClassifierTests {
    private let left = 58
    private let right = 61

    @Test("a standalone press toggles once on release, regardless of duration")
    func standaloneRelease() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: left)
        #expect(subject.keyUp(keyCode: left) == true)
        #expect(subject.keyUp(keyCode: left) == false)
        // There is no clock or hold threshold: a long press is the same action.
        subject.keyDown(keyCode: right)
        #expect(subject.keyUp(keyCode: right) == true)
    }

    @Test("Space or any other key cancels a modifier press")
    func anotherKeyCancels() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: left)
        subject.cancel()
        #expect(subject.keyUp(keyCode: left) == false)
        subject.keyDown(keyCode: left)
        #expect(subject.keyUp(keyCode: left) == true, "a later standalone press still works")
    }

    @Test("another modifier cancels in either press order")
    func modifierCombinations() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: left, hasOtherModifiers: true)
        #expect(subject.keyUp(keyCode: left) == false)
        subject.keyDown(keyCode: left)
        subject.cancel()
        subject.keyDown(keyCode: left)
        #expect(subject.keyUp(keyCode: left) == false, "a duplicate event cannot rearm a cancelled press")
    }

    @Test("a key already held before the modifier also prevents activation")
    func keyBeforeModifier() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: left, hasOtherKeys: true)
        #expect(subject.keyUp(keyCode: left) == false)
    }

    @Test("duplicate key-down events cannot create multiple activations")
    func duplicateEvents() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: left)
        subject.keyDown(keyCode: left)
        #expect(subject.keyUp(keyCode: left) == true)
        #expect(subject.keyUp(keyCode: left) == false)
    }

    @Test("pressing both sides of the modifier cancels until both are released")
    func bothSides() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: left)
        subject.keyDown(keyCode: right)
        #expect(subject.keyUp(keyCode: left) == false)
        #expect(subject.keyUp(keyCode: right) == false)
        subject.keyDown(keyCode: right)
        #expect(subject.keyUp(keyCode: right) == true)
    }

    @Test("a release seen after installation or reset never activates")
    func reset() {
        var subject = CallHotkeyClassifier()
        #expect(subject.keyUp(keyCode: left) == false)
        subject.keyDown(keyCode: left)
        subject.reset()
        #expect(subject.keyUp(keyCode: left) == false)
    }

    @Test("two standalone presses are two toggles with no double-tap behavior")
    func repeatedPresses() {
        var subject = CallHotkeyClassifier()
        subject.keyDown(keyCode: right)
        #expect(subject.keyUp(keyCode: right) == true)
        subject.keyDown(keyCode: right)
        #expect(subject.keyUp(keyCode: right) == true)
    }
}
