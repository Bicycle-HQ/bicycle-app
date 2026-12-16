#if DEBUG
import AVFoundation
import AudioToolbox
import Base
import CoreAudio
import Foundation
import Perceive

/// Seams the scenario runner sets; each is nil outside a run. Set once on the main actor before the conversation starts.
enum ScenarioHooks {
    nonisolated(unsafe) static var transcriber: (any StreamingTranscribing)?
    /// Opens no device, so room noise cannot start a turn.
    nonisolated(unsafe) static var microphone: (any ContinuousAudioCapturing)?
    nonisolated(unsafe) static var tap: (@Sendable (String) -> (any FrameProcessor)?)?

    /// Main actor.
    nonisolated(unsafe) static var onSpokenLine: (@MainActor (String, String?) -> Void)?
    /// Main actor.
    nonisolated(unsafe) static var onReplyCommitted: (@MainActor () -> Void)?

    static var isTextMode: Bool { transcriber != nil }
}

enum ScenarioAudioDevices {
    static func deviceID(named name: String, input: Bool) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr
        else { return nil }
        for device in devices {
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cfName: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &nameSize, &cfName) == noErr,
                  let deviceName = cfName?.takeRetainedValue() as String?, deviceName == name else { continue }
            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize) == noErr, streamSize > 0 {
                return device
            }
        }
        return nil
    }

    private static func address(input: Bool) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = address(input: input)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        return device
    }

    @discardableResult
    static func setDefaultDevice(_ device: AudioDeviceID, input: Bool) -> OSStatus {
        var id = device
        var address = address(input: input)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    }

    nonisolated(unsafe) private static var replaced: [(device: AudioDeviceID, input: Bool)] = []

    /// The app's microphone always opens the default input, so the default is the only way to choose it. `restore()` and `run.sh` put it back.
    static func useAsDefaultDevices(named name: String) -> String? {
        for input in [true] {
            guard let device = deviceID(named: name, input: input) else {
                return "\(input ? "input" : "output") device \"\(name)\" not found"
            }
            let previous = defaultDevice(input: input)
            let status = setDefaultDevice(device, input: input)
            guard status == noErr else {
                return "could not make \"\(name)\" the default \(input ? "input" : "output") (status \(status))"
            }
            if let previous, previous != device { replaced.append((previous, input)) }
            Trace.line("scenario: default \(input ? "input" : "output") is \"\(name)\" id=\(device) for this run "
                       + "(was \(previous.map(String.init) ?? "unknown"))")
        }
        return nil
    }

    static func restore() {
        for (device, input) in replaced {
            let status = setDefaultDevice(device, input: input)
            Trace.line("scenario: default \(input ? "input" : "output") restored id=\(device) status=\(status)")
        }
        replaced = []
    }
}
#endif

#if DEBUG
import CoreGraphics
import ObjectiveC
import WebKit

/// Weak: an island that closes drops out.
@MainActor
enum ScenarioWebViews {
    private final class Box { weak var view: WKWebView?; init(_ view: WKWebView) { self.view = view } }
    private static var views: [String: Box] = [:]

    private(set) static var keepsPaintingWhenHidden = false

    static func register(_ view: WKWebView, islandID: String) {
        views[islandID] = Box(view)
        if keepsPaintingWhenHidden { keepPainting(view) }
    }

    /// WebKit stops painting a page whose window is covered or off-Space. Uses WebKit SPI; debug builds only.
    static func keepPaintingWhenHidden() {
        keepsPaintingWhenHidden = true
        var count = 0
        for box in views.values { if let view = box.view { keepPainting(view); count += 1 } }
        Trace.line("scenario: web views keep painting when hidden (\(count) open)")
    }

    private static func keepPainting(_ view: WKWebView) {
        // Called through its IMP: the property is not KVC compliant and `setValue(_:forKey:)` throws an ObjC exception.
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard view.responds(to: selector), let method = class_getInstanceMethod(type(of: view), selector) else {
            Trace.line("scenario: WKWebView has no _setWindowOcclusionDetectionEnabled:; "
                       + "a covered window records without the board")
            return
        }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        let setter = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        setter(view, selector, false)
        // The setter does not re-evaluate visibility; hide and show the view so a page mounted while covered paints again.
        let occluded = view.window.map { !$0.occlusionState.contains(.visible) } ?? false
        Trace.line("scenario: web view keeps painting window=\(view.window != nil) occluded=\(occluded)")
        if !view.isHidden {
            view.isHidden = true
            view.isHidden = false
        }
    }

    /// A locked Mac stops the page's frames while WebKit's own snapshot still draws.
    static func paintProbe(islandID: String) async -> String {
        guard let view = view(for: islandID) else { return "no_web_view" }
        let script = """
        return await new Promise((resolve) => {
          const timer = setTimeout(() => resolve(document.visibilityState + " raf=none"), 1000);
          requestAnimationFrame(() => { clearTimeout(timer); resolve(document.visibilityState + " raf=ok"); });
        });
        """
        let page: String
        do {
            page = (try await view.callAsyncJavaScript(script, contentWorld: .page) as? String) ?? "unknown"
        } catch {
            page = "error"
        }
        return "page=\(page) screen_locked=\(ScenarioSession.screenLocked)"
    }

    static func view(for islandID: String) -> WKWebView? {
        if let view = views[islandID]?.view { return view }
        // Ids are sometimes written in another case.
        return views.first { $0.key.lowercased() == islandID.lowercased() }?.value.view
    }
}

enum ScenarioSession {
    static var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }
}
#endif
