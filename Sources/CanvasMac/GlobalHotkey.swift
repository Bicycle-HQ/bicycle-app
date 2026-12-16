import AppKit
import Perceive
import Carbon.HIToolbox
import Foundation
import Observation

/// All events pass through unchanged; combinations never activate the call.
@MainActor
@Observable
final class GlobalHotkey {

    enum Key: String, CaseIterable {
        case option
        case control

        var keyCodes: Set<Int64> {
            switch self {
            case .option: [Int64(kVK_Option), Int64(kVK_RightOption)]
            case .control: [Int64(kVK_Control), Int64(kVK_RightControl)]
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .option: .maskAlternate
            case .control: .maskControl
            }
        }

        var deviceMask: UInt64 {
            switch self {
            case .option: 0x20 | 0x40
            case .control: 0x01 | 0x2000
            }
        }

        var label: String {
            switch self {
            case .option: "⌥"
            case .control: "⌃"
            }
        }
    }

    /// Changing it forgets any press in flight.
    var key: Key {
        didSet {
            guard key != oldValue else { return }
            UserDefaults.standard.set(key.rawValue, forKey: Self.keyDefaultsKey)
            classifier.reset()
            AppModel.trace("hotkey key changed to \(key.rawValue)")
        }
    }

    private static let keyDefaultsKey = "hotkeyKey"

    /// Absent means on, so nobody who never opens Settings sees a change.
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if isEnabled {
                AppModel.trace("hotkey enabled=true — installing tap")
                unavailableReason = nil
                start()
                if !isAvailable { Task { _ = await PermissionCard.shared.present(.accessibility) } }
            } else {
                teardownTap()
                unavailableReason = "Global key is off."
                AppModel.trace("hotkey enabled=false — tap removed")
            }
        }
    }

    private static let enabledDefaultsKey = "hotkeyEnabled"

    /// Means "the key actually works", not "we asked for permission".
    private(set) var isAvailable = false

    private(set) var unavailableReason: String?

    var onActivate: (() -> Void)?

    private var classifier = CallHotkeyClassifier()

    private var heldKeys: Set<Int64> = []

    /// The first reason wins; cleared when a new press starts.
    private var cancelReason: String?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init() {
        let stored = UserDefaults.standard.string(forKey: Self.keyDefaultsKey)
        key = stored.flatMap(Key.init(rawValue:)) ?? .option
        isEnabled = UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    // MARK: - Installing

    func start() {
        guard tap == nil else { return }
        guard isEnabled else {
            isAvailable = false
            unavailableReason = "Global key is off."
            return
        }

        if isTrusted {
            installTap()
            return
        }

        isAvailable = false
        unavailableReason = "Global key needs Accessibility permission."
        AppModel.trace("hotkey not installed — Canvas is not trusted for Accessibility")
    }

    /// Unsigned rebuilds change the binary, which silently resets the Accessibility grant.
    func refreshTrust() {
        guard isEnabled else { return }
        if isTrusted {
            if tap == nil { installTap() }
        } else if tap != nil {
            teardownTap()
            unavailableReason = "Accessibility permission was revoked."
            AppModel.trace("hotkey torn down — Accessibility permission revoked")
        }
    }

    /// Never raises the system prompt; `PermissionCard` does the asking.
    private var isTrusted: Bool { AXIsProcessTrusted() }

    private func installTap() {
        // keyUp feeds `heldKeys`, so a key held before the hotkey is known without querying system state.
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, userInfo in
                let passThrough = Unmanaged.passUnretained(event)
                guard let userInfo else { return passThrough }

                // Only scalars cross the isolation boundary; `CGEvent` is not `Sendable`.
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let flags = event.flags

                // The source is on the main run loop; hopping async would reorder keyDown against its keyUp.
                MainActor.assumeIsolated {
                    let hotkey = Unmanaged<GlobalHotkey>.fromOpaque(userInfo).takeUnretainedValue()
                    hotkey.handle(type: type, keyCode: keyCode, flags: flags)
                }
                return passThrough
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            isAvailable = false
            unavailableReason = "macOS refused the keyboard tap."
            AppModel.trace("hotkey tap refused by CGEvent.tapCreate despite being trusted")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        runLoopSource = source
        isAvailable = true
        unavailableReason = nil
        AppModel.trace("hotkey tap installed on \(key.rawValue) — call toggle live")
    }

    private func teardownTap() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        classifier.reset()
        heldKeys.removeAll()
        isAvailable = false
    }

    func reinstall() {
        teardownTap()
        start()
    }

    // MARK: - The events

    private func handle(type: CGEventType, keyCode: Int64, flags: CGEventFlags) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            classifier.reset()
            heldKeys.removeAll()
            cancelReason = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            AppModel.trace("hotkey tap was disabled by the system; re-enabled")
            return
        }

        switch type {
        case .flagsChanged where key.keyCodes.contains(keyCode):
            // Read from the event alone: the session key state lags a head-inserted tap.
            let side = Self.sideName(keyCode)
            let flagsHex = String(flags.rawValue, radix: 16)
            func line(_ edge: String) -> String { "hotkey — \(side) \(edge) (key \(keyCode), flags 0x\(flagsHex))" }
            if Self.isDown(keyCode: keyCode, flags: flags, key: key,
                           wasHeld: classifier.isHolding(keyCode: Int(keyCode))) {
                if !classifier.isHoldingAny { cancelReason = nil }
                let others = Self.otherModifierNames(flags, excluding: key.flag)
                if cancelReason == nil {
                    if !others.isEmpty {
                        cancelReason = "other modifier held (\(others))"
                    } else if !heldKeys.isEmpty {
                        cancelReason = "\(heldKeys.count) other key(s) already held"
                    } else if classifier.isHoldingAny {
                        cancelReason = "both sides pressed"
                    }
                }
                classifier.keyDown(keyCode: Int(keyCode), hasOtherModifiers: !others.isEmpty,
                                   hasOtherKeys: !heldKeys.isEmpty)
                let note = classifier.isArmed ? "armed" : "will not toggle: \(cancelReason ?? "not standalone")"
                AppModel.trace(line("down") + " — \(note)")
            } else {
                let wasHeld = classifier.isHolding(keyCode: Int(keyCode))
                if classifier.keyUp(keyCode: Int(keyCode)) {
                    AppModel.trace(line("up") + " — toggle call")
                    onActivate?()
                    return
                }
                let reason = if !wasHeld {
                    "unmatched release, its press was not seen"
                } else if classifier.isHoldingAny {
                    "other side still held"
                } else {
                    cancelReason ?? "not standalone"
                }
                AppModel.trace(line("up") + " — no toggle: \(reason)")
            }
        case .flagsChanged:
            // Recorded, not traced, so ordinary shortcuts add no lines.
            if classifier.isHoldingAny, cancelReason == nil {
                cancelReason = "another modifier pressed (key \(keyCode))"
            }
            classifier.cancel()
        case .keyDown:
            // The key code is not kept: the Accessibility explanation promises typed text is not recorded.
            heldKeys.insert(keyCode)
            if classifier.isHoldingAny, cancelReason == nil {
                cancelReason = "another key pressed"
            }
            classifier.cancel()
        case .keyUp:
            heldKeys.remove(keyCode)
        default:
            break
        }
    }

    /// Device bits name the physical side; events without them (remote desktop, remappers) fall back to the combined flag.
    private static func isDown(keyCode: Int64, flags: CGEventFlags, key: Key, wasHeld: Bool) -> Bool {
        if flags.rawValue & key.deviceMask != 0, let side = sideMask(keyCode) {
            return flags.rawValue & side != 0
        }
        return !wasHeld && flags.contains(key.flag)
    }

    /// NX_DEVICELALTKEYMASK and friends, from IOKit's IOLLEvent.h.
    private static func sideMask(_ keyCode: Int64) -> UInt64? {
        switch Int(keyCode) {
        case kVK_Option: 0x20
        case kVK_RightOption: 0x40
        case kVK_Control: 0x01
        case kVK_RightControl: 0x2000
        default: nil
        }
    }

    private static func sideName(_ keyCode: Int64) -> String {
        switch Int(keyCode) {
        case kVK_Option: "left option"
        case kVK_RightOption: "right option"
        case kVK_Control: "left control"
        case kVK_RightControl: "right control"
        default: "key \(keyCode)"
        }
    }

    private static func otherModifierNames(_ flags: CGEventFlags, excluding own: CGEventFlags) -> String {
        let names: [(CGEventFlags, String)] = [(.maskCommand, "cmd"), (.maskShift, "shift"),
                                               (.maskControl, "ctrl"), (.maskAlternate, "opt"),
                                               (.maskSecondaryFn, "fn")]
        return names.filter { flags.contains($0.0) && $0.0 != own }.map(\.1).joined(separator: "+")
    }

    // MARK: - Accessibility, explained before it is asked for

    var hintLine: String {
        "Press \(key.label) to start or stop a call"
    }

    /// Names the rebuild problem: on development builds it is nearly always the cause.
    var unavailableHelp: String {
        """
        Bicycle needs Accessibility permission to watch for \(key.label). \
        If you granted it before, an unsigned rebuild replaced the binary and \
        macOS reset the grant — remove Bicycle from the list and add it again.
        """
    }
}
