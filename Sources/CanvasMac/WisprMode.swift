import AppKit
import Carbon.HIToolbox
import Observation

/// Wispr Flow is Talk's recogniser: the mic is fed silence, Wispr's key cuts a reply, and Wispr's paste becomes the turn.
/// Wispr's key has its own listen-only tap, apart from the call key; events pass through unchanged.
@MainActor
@Observable
final class WisprMode {

    /// Wispr offers no way to read its setting, so the person tells Bicycle.
    enum Key: String, CaseIterable {
        case fn
        case rightOption
        case rightCommand

        var keyCode: Int64 {
            switch self {
            case .fn: Int64(kVK_Function)
            case .rightOption: Int64(kVK_RightOption)
            case .rightCommand: Int64(kVK_RightCommand)
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .fn: .maskSecondaryFn
            case .rightOption: .maskAlternate
            case .rightCommand: .maskCommand
            }
        }

        var label: String {
            switch self {
            case .fn: "fn"
            case .rightOption: "Right Option (⌥)"
            case .rightCommand: "Right Command (⌘)"
            }
        }
    }

    static let keyDownNotification = Notification.Name("WisprMode.keyDown")

    private static let enabledDefaultsKey = "wisprModeEnabled"
    private static let keyDefaultsKey = "wisprModeKey"

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            AppModel.trace("wispr mode enabled=\(isEnabled)")
            onEnabledChanged?(isEnabled)
            if isEnabled {
                start()
                if !isWatching { Task { _ = await PermissionCard.shared.present(.accessibility) } }
            } else {
                teardownTap()
            }
        }
    }

    var key: Key {
        didSet {
            guard key != oldValue else { return }
            UserDefaults.standard.set(key.rawValue, forKey: Self.keyDefaultsKey)
            isHeld = false
            AppModel.trace("wispr mode key=\(key.rawValue)")
        }
    }

    private(set) var isWatching = false

    var onKeyDown: (() -> Void)?
    var onKeyUp: (() -> Void)?
    var onEnabledChanged: ((Bool) -> Void)?

    private var isHeld = false
    private var lastHeldAt = Date.distantPast

    /// A paste within a moment of the key's release is Wispr's, even when its sender cannot be read.
    var isDictating: Bool {
        isHeld || Date().timeIntervalSince(lastHeldAt) < 4
    }
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init() {
        isEnabled = UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? false
        key = UserDefaults.standard.string(forKey: Self.keyDefaultsKey).flatMap(Key.init(rawValue:)) ?? .fn
    }

    /// The paste route works without the tap; only the interrupt needs it.
    func start() {
        guard isEnabled, tap == nil else { return }
        guard AXIsProcessTrusted() else {
            WisprLog.line("key listener not installed — Bicycle is not trusted for Accessibility")
            return
        }
        installTap()
    }

    /// An unsigned rebuild resets the Accessibility grant.
    func refreshTrust() {
        guard isEnabled else { return }
        if tap == nil { WisprLog.line("check trusted=\(AXIsProcessTrusted()) bundle=\(Bundle.main.bundleIdentifier ?? "none")") }
        if AXIsProcessTrusted() {
            if tap == nil { installTap() }
        } else if tap != nil {
            teardownTap()
            WisprLog.line("key listener removed — Accessibility was revoked")
        }
    }

    private func installTap() {
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                let passThrough = Unmanaged.passUnretained(event)
                guard let userInfo else { return passThrough }
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let flags = event.flags
                MainActor.assumeIsolated {
                    let mode = Unmanaged<WisprMode>.fromOpaque(userInfo).takeUnretainedValue()
                    mode.handle(type: type, keyCode: keyCode, flags: flags)
                }
                return passThrough
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            WisprLog.line("key listener refused by CGEvent.tapCreate")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        runLoopSource = source
        isWatching = true
        WisprLog.line("key listener installed on \(key.rawValue)")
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
        isHeld = false
        isWatching = false
    }

    private func handle(type: CGEventType, keyCode: Int64, flags: CGEventFlags) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            isHeld = false
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard type == .flagsChanged, keyCode == key.keyCode else { return }
        let down = flags.contains(key.flag)
        guard down != isHeld else { return }
        isHeld = down
        lastHeldAt = Date()
        WisprLog.line("key \(key.rawValue) \(down ? "down" : "up") active=\(NSApp.isActive)")
        if down {
            NotificationCenter.default.post(name: Self.keyDownNotification, object: nil)
            onKeyDown?()
        } else {
            onKeyUp?()
        }
    }
}
