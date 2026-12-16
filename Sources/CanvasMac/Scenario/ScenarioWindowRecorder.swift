#if DEBUG
import AppKit
import AVFoundation
import Base
import CoreMedia
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers

/// Window-only filter so the video holds the window on any Space; a display filter records black. Needs Screen Recording permission.
/// WebKit stops painting occluded pages, so island web views are told to keep painting.
@MainActor
final class ScenarioWindowRecorder {
    private var capture: ScenarioWindowCapture?
    private var activity: NSObjectProtocol?
    private var watch: Task<Void, Never>?

    var isRecording: Bool { capture != nil }
    var firstFrameAt: Date? { capture?.firstFrameAt }

    func start(to url: URL) async -> String? {
        guard capture == nil else { return nil }
        // Before the capture starts: the board must be painting and App Nap must not throttle it.
        ScenarioWebViews.keepPaintingWhenHidden()
        Self.bringForwardOnce()
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical],
            reason: "scenario run recording")
        let target: Target
        do {
            target = try await Self.target(logging: true)
        } catch {
            return Self.explain(error)
        }
        let size = target.pixelSize(maxWidth: 1_920)
        let width = size.width - size.width % 2
        let height = size.height - size.height % 2
        try? FileManager.default.removeItem(at: url)
        let errorFile = url.deletingLastPathComponent().appendingPathComponent("record-error.txt")
        let capture = ScenarioWindowCapture()
        do {
            try await capture.start(filter: target.filter, width: width, height: height, to: url)
        } catch {
            return Self.explain(error)
        }
        self.capture = capture
        // The blank check uses its own capture: a window capture sends no frames while nothing changes.
        watch = Task { @MainActor in
            var tick = 0
            var streak = 0
            var reported = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                if let window = Self.mainNSWindow() { Self.makeOpaque(window, when: "during the run") }
                tick += 1
                guard tick % 5 == 0 else { continue }
                guard let blank = await Self.blankSample() else {
                    streak = 0
                    reported = false
                    continue
                }
                streak += 1
                if streak >= 3, !reported {
                    reported = true
                    let reason = "\(blank) samples_in_a_row=\(streak) at_s=\(tick * 2)"
                    Trace.line("scenario: recording looks blank reason=\(reason)")
                    Self.append("recording looks blank reason=\(reason)\n", to: errorFile)
                }
            }
        }
        Trace.line("scenario: recording window=\(target.window.windowID) \"\(target.window.title ?? "")\" "
                   + "filter=window display=\(target.display.displayID) frame=\(Self.describe(target.window.frame)) "
                   + "size=\(width)x\(height) fps=\(ScenarioWindowCapture.framesPerSecond) audio=app into \(url.path)")
        return nil
    }

    func stop() async -> String? {
        watch?.cancel()
        watch = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        guard let capture else { return nil }
        self.capture = nil
        do {
            let summary = try await capture.stop()
            Trace.line("scenario: recording finished \(summary)")
            return nil
        } catch {
            Trace.line("scenario: recording did not finish: \(Self.explain(error))")
            return Self.explain(error)
        }
    }

    static func screenshot(to url: URL) async -> String? {
        do {
            let target = try await target(logging: false)
            let size = target.pixelSize(maxWidth: nil)
            let configuration = SCStreamConfiguration()
            configuration.width = size.width
            configuration.height = size.height
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: target.filter, configuration: configuration)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { return "could not create \(url.lastPathComponent)" }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? nil : "could not write \(url.lastPathComponent)"
        } catch {
            return explain(error)
        }
    }

    struct Target {
        let window: SCWindow
        let display: SCDisplay
        let filter: SCContentFilter
        let scale: CGFloat

        func pixelSize(maxWidth: Int?) -> (width: Int, height: Int) {
            var width = Int((window.frame.width * scale).rounded())
            var height = Int((window.frame.height * scale).rounded())
            if let maxWidth, width > maxWidth {
                height = height * maxWidth / width
                width = maxWidth
            }
            return (width, height)
        }
    }

    static func target(logging: Bool) async throws -> Target {
        // Not only on-screen windows: the main window on another Space is still the one to record.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let pid = ProcessInfo.processInfo.processIdentifier
        let own = content.windows.filter { $0.owningApplication?.processID == pid }
        if logging {
            for window in own {
                Trace.line("scenario: shareable window=\(window.windowID) layer=\(window.windowLayer) "
                           + "onScreen=\(window.isOnScreen) frame=\(describe(window.frame)) \"\(window.title ?? "")\"")
            }
        }
        let window = try mainWindow(among: own, listed: content.windows.count)
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let display = content.displays.first(where: { $0.frame.contains(center) })
            ?? content.displays.max(by: { $0.frame.intersection(window.frame).area < $1.frame.intersection(window.frame).area })
        else { throw ScenarioError("no display is shareable") }
        let scale = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }?.backingScaleFactor ?? 2
        let filter = SCContentFilter(desktopIndependentWindow: window)
        return Target(window: window, display: display, filter: filter, scale: scale)
    }

    private static func mainWindow(among own: [SCWindow], listed: Int) throws -> SCWindow {
        let wanted: Int? = (NSApp.mainWindow
            ?? NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
                .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })?.windowNumber
        // Off-screen listing also holds zero-size helper windows.
        let normal = own.filter { $0.windowLayer == 0 && $0.frame.width >= 200 && $0.frame.height >= 200 }
        if let wanted, let window = normal.first(where: { Int($0.windowID) == wanted }) { return window }
        if let window = normal.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            return window
        }
        throw ScenarioError("no Bicycle window is shareable (\(listed) windows listed)")
    }

    /// Once only: the person may be working in another app.
    private static func bringForwardOnce() {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = mainNSWindow() else {
            Trace.line("scenario: recording: no main window to bring forward")
            return
        }
        makeOpaque(window, when: "at recording start")
        window.orderFrontRegardless()
        let visible = window.occlusionState.contains(.visible)
        if !window.isOnActiveSpace || !visible {
            Trace.line("scenario: warning: the main window is not in view at recording start "
                       + "(onActiveSpace=\(window.isOnActiveSpace) visible=\(visible)); "
                       + "the window-only capture records it anyway")
        } else {
            Trace.line("scenario: main window in view at recording start (onActiveSpace=true visible=true)")
        }
    }

    /// Blank: 99 % of a 96 x 60 grid has luma < 10 or > 245.
    private static func blankSample() async -> String? {
        guard let target = try? await target(logging: false) else { return nil }
        let configuration = SCStreamConfiguration()
        configuration.width = 96
        configuration.height = 60
        configuration.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: target.filter, configuration: configuration) else { return nil }
        return blankKind(image)
    }

    nonisolated static func blankKind(_ image: CGImage) -> String? {
        let columns = 96, rows = 60
        var pixels = [UInt8](repeating: 0, count: columns * rows * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: columns, height: rows,
                                          bitsPerComponent: 8, bytesPerRow: columns * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        guard drawn else { return nil }
        var dark = 0, light = 0
        for index in 0..<(columns * rows) {
            let r = Int(pixels[index * 4]), g = Int(pixels[index * 4 + 1]), b = Int(pixels[index * 4 + 2])
            let luma = (r * 299 + g * 587 + b * 114) / 1000
            if luma < 10 { dark += 1 } else if luma > 245 { light += 1 }
        }
        let total = columns * rows
        if dark * 100 >= total * 99 { return "all_black" }
        if light * 100 >= total * 99 { return "all_white" }
        return nil
    }

    /// Not filtered by visibility: a transparent or ordered-out window is still it.
    private static func mainNSWindow() -> NSWindow? {
        NSApp.mainWindow
            ?? NSApp.windows.first { $0.title == "Bicycle" && $0.canBecomeMain }
            ?? NSApp.windows.filter { $0.canBecomeMain }
                .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// The onboarding hold makes the main window transparent and never ends in a scenario run, so the recorder undoes it.
    private static func makeOpaque(_ window: NSWindow, when: String) {
        guard window.alphaValue < 1 || window.ignoresMouseEvents || !window.isVisible else { return }
        Trace.line("scenario: warning: the main window was hidden \(when) (alpha=\(window.alphaValue) "
                   + "ignoresMouse=\(window.ignoresMouseEvents) visible=\(window.isVisible)); "
                   + "made opaque and ordered in")
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        if !window.isVisible { window.orderFrontRegardless() }
    }

    nonisolated static func append(_ text: String, to url: URL) {
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private static func describe(_ rect: CGRect) -> String {
        "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"
    }

    private static func explain(_ error: Error) -> String {
        if let scenario = error as? ScenarioError { return scenario.description }
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain, ns.code == SCStreamError.userDeclined.rawValue {
            return "Screen Recording permission is missing for this app (System Settings > Privacy & Security "
                + "> Screen & System Audio Recording): \(ns.localizedDescription)"
        }
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }
}

/// Everything the writer touches is touched only on `queue`.
private final class ScenarioWindowCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let framesPerSecond: Int32 = 20

    private let queue = DispatchQueue(label: "scenario.window-recorder", qos: .userInitiated)
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var finishing = false
    private var latestEnd: CMTime?
    private var videoFrames = 0
    private var audioBuffers = 0
    private var streamError: String?
    private let firstFrame = Mutex<Date?>(nil)
    var firstFrameAt: Date? { firstFrame.withLock { $0 } }

    @MainActor
    func start(filter: SCContentFilter, width: Int, height: Int, to url: URL) async throws {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        configuration.queueDepth = 6
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = false
        configuration.sampleRate = 48_000
        configuration.channelCount = 2

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // A run killed at its time cap still leaves a file that plays up to the last fragment.
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_000_000,
                AVVideoExpectedSourceFrameRateKey: Self.framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: Self.framesPerSecond * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                // B-frames hold ScreenCaptureKit's pool surfaces and starve the stream.
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        video.expectsMediaDataInRealTime = true
        audio.expectsMediaDataInRealTime = true
        guard writer.canAdd(video), writer.canAdd(audio) else {
            throw ScenarioError("the movie writer would not take an h264 and an AAC track")
        }
        writer.add(video)
        writer.add(audio)

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        queue.sync {
            self.writer = writer
            self.videoInput = video
            self.audioInput = audio
        }
        self.stream = stream
        try await stream.startCapture()
    }

    func stop() async throws -> String {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !finishing, let writer, let videoInput, let audioInput else {
                    continuation.resume(returning: "already finished")
                    return
                }
                finishing = true
                let summary = "video_frames=\(videoFrames) audio_buffers=\(audioBuffers)"
                    + (streamError.map { " stream_error=\"\($0)\"" } ?? "")
                guard sessionStarted else {
                    writer.cancelWriting()
                    continuation.resume(throwing: ScenarioError("no video frame arrived (\(summary))"))
                    return
                }
                if let latestEnd { writer.endSession(atSourceTime: latestEnd) }
                videoInput.markAsFinished()
                audioInput.markAsFinished()
                writer.finishWriting { [self] in
                    if self.writer?.status == .completed {
                        continuation.resume(returning: summary)
                    } else {
                        continuation.resume(throwing: self.writer?.error
                                            ?? ScenarioError("finishWriting failed (\(summary))"))
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard !finishing, let writer, CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isValid, time.isNumeric else { return }
        let input: AVAssetWriterInput?
        switch type {
        case .screen:
            // Status-only samples carry no image and fail the writer.
            guard Self.isCompleteFrame(sampleBuffer) else { return }
            input = videoInput
        case .audio:
            input = audioInput
        default:
            return
        }
        if !sessionStarted {
            guard type == .screen, writer.startWriting() else { return }
            writer.startSession(atSourceTime: time)
            sessionStarted = true
            firstFrame.withLock { $0 = Date() }
        }
        guard let input, input.isReadyForMoreMediaData, input.append(sampleBuffer) else { return }
        if type == .screen { videoFrames += 1 } else { audioBuffers += 1 }
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let end = duration.isValid && duration.isNumeric ? CMTimeAdd(time, duration) : time
        if latestEnd.map({ CMTimeCompare(end, $0) > 0 }) ?? true { latestEnd = end }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let text = error.localizedDescription
        queue.async { [self] in streamError = text }
        Trace.line("scenario: recording stream stopped: \(text)")
    }

    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return false }
        return SCFrameStatus(rawValue: raw) == .complete
    }
}
private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
#endif
