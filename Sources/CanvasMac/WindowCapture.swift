import AppKit
import Base
import ImageIO
import ScreenCaptureKit
import Stage
import UniformTypeIdentifiers
import Work

/// ScreenCaptureKit, because `WKWebView`s draw in another process and come out blank in a view snapshot. Needs Screen Recording permission; without it the capture is nil.
struct WindowCapture: CanvasCapturing {
    @MainActor private static var askedForPermission = false
    @MainActor private static var toldAboutPermission = false

    var noPermission: @MainActor @Sendable () -> Void = {}

    func capture() async -> Data? {
        let started = Date()
        let allowed = await MacPermissions.screenRecordingWorks()
        let windowNumber: Int? = await MainActor.run {
            guard allowed else {
                if !Self.askedForPermission {
                    Self.askedForPermission = true
                    MacPermissions.requestScreenRecording()
                }
                if !Self.toldAboutPermission {
                    Self.toldAboutPermission = true
                    noPermission()
                }
                return nil
            }
            // The stroke just ended in this window, so it is the main one.
            return (NSApp.mainWindow ?? NSApp.keyWindow)?.windowNumber ?? 0
        }
        guard let windowNumber else { return Self.failed("no screen recording permission") }
        guard windowNumber > 0 else { return Self.failed("no canvas window") }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == CGWindowID(windowNumber) }) else {
                return Self.failed("window \(windowNumber) not shareable")
            }
            let configuration = SCStreamConfiguration()
            configuration.width = Int(window.frame.width.rounded())
            configuration.height = Int(window.frame.height.rounded())
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
            guard let png = Self.png(image) else { return Self.failed("png encode") }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Trace.line("laser screenshot \(image.width)x\(image.height) bytes=\(png.count) ms=\(ms)")
            return png
        } catch {
            return Self.failed("\(error.localizedDescription)")
        }
    }

    private static func failed(_ reason: String) -> Data? {
        Trace.line("laser screenshot failed reason=\(reason)")
        return nil
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

extension SessionNotification.Action {
    static let openSettings = SessionNotification.Action(title: "Open Settings", value: "open-settings")
}
