import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Observation
import ScreenCaptureKit

/// Canvas owns the `AVAssetWriter` instead of using `SCRecordingOutput`, whose replayd dependency can take a healthy capture down.
@MainActor
@Observable
final class DemoRecorder {

    enum State: Equatable {
        case idle
        case starting
        case recording
        case paused
        case finishing
        case saved(URL)
        case failed(String)
    }

    private(set) var state: State = .idle
    private var capture: CanvasDisplayCapture?
    private var target: CanvasDisplayCapture.Target?
    private var recoveryAttempt = 0
    private var recoveryTask: Task<Void, Never>?
    /// A rebuilt stream writes a new part; parts are joined when the recording ends.
    private var partURLs: [URL] = []

    private var lastPausePress: Date?

    private static let maximumRecoveryAttempts = 3
    nonisolated static let doubleTapWindow: TimeInterval = 0.4
    private static let recoveryDelays: [UInt64] = [2, 4, 8]

    var isRecording: Bool {
        switch state {
        case .starting, .recording, .paused, .finishing: true
        case .idle, .saved, .failed: false
        }
    }

    var statusTitle: String {
        switch state {
        case .idle, .saved: "Record demo"
        case .starting: "Starting recording…"
        case .recording: "Stop recording"
        case .paused: "Stop paused recording"
        case .finishing: "Saving recording…"
        case .failed: "Record demo"
        }
    }

    var statusIcon: String {
        switch state {
        case .recording: "stop.circle.fill"
        case .paused: "pause.circle.fill"
        case .starting, .finishing: "record.circle"
        case .idle, .saved, .failed: "record.circle"
        }
    }

    var lastRecordingURL: URL? {
        if case let .saved(url) = state { return url }
        return nil
    }

    func toggle(capturing window: NSWindow?) {
        if isRecording {
            stop()
        } else {
            Task { [weak self, weak window] in
                guard await PermissionAsks.shared.screenRecording() else { return }
                self?.start(capturing: window)
            }
        }
    }

    func start(capturing window: NSWindow?) {
        guard case .starting = state else {
            guard !isRecording else { return }
            guard let window else {
                Self.log("start refused: Canvas has no window")
                state = .failed("Bicycle could not find its window to record.")
                return
            }
            guard let screen = window.screen,
                  let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                Self.log("start refused: Canvas window has no display")
                state = .failed("Bicycle could not find the display its window is on.")
                return
            }
            guard ensureScreenRecordingPermission() else { return }
            let scale = max(screen.backingScaleFactor, 1)
            let target = CanvasDisplayCapture.Target(
                displayID: CGDirectDisplayID(displayNumber.uint32Value),
                pixelWidth: max(Int(screen.frame.width * scale), 2),
                pixelHeight: max(Int(screen.frame.height * scale), 2)
            )
            Self.log("start requested display_id=\(target.displayID) size=\(target.pixelWidth)x\(target.pixelHeight)")
            state = .starting
            self.target = target
            recoveryAttempt = 0
            partURLs = []
            startCapture(target)
            return
        }
    }

    func stop() {
        lastPausePress = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        guard let capture else {
            guard state != .finishing else { return }
            target = nil
            finishRecording(failure: nil)
            return
        }
        Self.log("stop requested")
        state = .finishing
        Task { [weak self, capture] in
            do {
                try await capture.stop()
            } catch {
                guard let self, self.capture === capture else { return }
                Self.log("stopCapture threw \(Self.describe(error))")
                self.capture = nil
                self.target = nil
                self.finishRecording(failure: Self.explain(error))
            }
        }
    }

    func pause() {
        guard case .recording = state, let capture else { return }
        Self.log("pause requested")
        lastPausePress = nil
        capture.pause()
        state = .paused
    }

    func resume() {
        guard case .paused = state, let capture else { return }
        Self.log("resume requested")
        lastPausePress = nil
        capture.resume()
        state = .recording
    }

    enum KeyAction: Equatable {
        case start
        case pause
        case resume
        case stop
    }

    /// Nil means the key is not ours, so it reaches whatever has focus.
    nonisolated static func keyAction(for state: State, lastPausePress: Date?, now: Date) -> KeyAction? {
        switch state {
        case .idle, .saved, .failed:
            return .start
        case .recording:
            return .pause
        case .paused:
            if let lastPausePress, now.timeIntervalSince(lastPausePress) <= doubleTapWindow {
                return .stop
            }
            return .resume
        case .starting, .finishing:
            return nil
        }
    }

    @discardableResult
    func handleRKey(capturing window: NSWindow?, now: Date = Date()) -> Bool {
        guard let action = Self.keyAction(for: state, lastPausePress: lastPausePress, now: now) else {
            return false
        }
        Self.log("r key action=\(action)")
        switch action {
        case .start:
            toggle(capturing: window)
        case .pause:
            pause()
            lastPausePress = now
        case .resume:
            resume()
        case .stop:
            lastPausePress = nil
            stop()
        }
        return true
    }

    func revealLastRecording() {
        guard let lastRecordingURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastRecordingURL])
    }

    private static func nextOutputURL() -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let directory = movies.appendingPathComponent("Bicycle Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("Bicycle demo \(stamp).mp4")
    }

    private func startCapture(_ target: CanvasDisplayCapture.Target) {
        let outputURL = Self.nextOutputURL()
        partURLs.append(outputURL)
        let capture = CanvasDisplayCapture(outputURL: outputURL)
        capture.onStarted = { [weak self, weak capture] in
            guard let self, self.capture === capture else { return }
            Self.log("recording output started attempt=\(self.recoveryAttempt + 1)")
            self.recoveryAttempt = 0
            self.state = .recording
        }
        capture.onFinished = { [weak self, weak capture] url in
            guard let self, self.capture === capture else { return }
            Self.log("recording output finished file=\(url.lastPathComponent)")
            self.capture = nil
            self.target = nil
            self.recoveryTask?.cancel()
            self.recoveryTask = nil
            self.finishRecording(failure: nil)
        }
        capture.onFailed = { [weak self, weak capture] error in
            guard let self, let capture, self.capture === capture else { return }
            self.handleCaptureFailure(error, from: capture)
        }
        self.capture = capture

        Task { [weak self, capture] in
            do {
                try await capture.start(capturing: target)
            } catch {
                guard let self, self.capture === capture else { return }
                self.handleCaptureFailure(error, from: capture)
            }
        }
    }

    private func handleCaptureFailure(_ error: Error, from capture: CanvasDisplayCapture) {
        guard self.capture === capture else { return }
        let detail = Self.describe(error)
        Self.log("recording output failed \(detail)")
        self.capture = nil

        guard Self.isSystemStopped(error),
              let target,
              recoveryAttempt < Self.maximumRecoveryAttempts else {
            self.target = nil
            finishRecording(failure: Self.explain(error))
            return
        }

        let delay = Self.recoveryDelays[recoveryAttempt]
        recoveryAttempt += 1
        state = .starting
        Self.log("stream stopped by macOS; rebuilding stream attempt=\(recoveryAttempt)/\(Self.maximumRecoveryAttempts) after \(delay)s")
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, self.target == target, self.capture == nil else { return }
            self.startCapture(target)
        }
    }

    /// Parts are deleted only once the joined file is written. A failed recording with at least one part is saved, never hidden.
    private func finishRecording(failure: String?) {
        let parts = partURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        partURLs = []
        guard let first = parts.first else {
            state = failure.map { .failed($0) } ?? .idle
            return
        }
        if let failure {
            Self.log("recording ended after a failure; saving \(parts.count) part(s): \(failure)")
        }
        guard parts.count > 1 else {
            state = .saved(first)
            NSWorkspace.shared.activateFileViewerSelecting([first])
            return
        }
        state = .finishing
        Self.log("joining parts count=\(parts.count) files=\(parts.map(\.lastPathComponent).joined(separator: ", "))")
        Task { [weak self] in
            do {
                let duration = try await Self.joinParts(parts)
                Self.log(
                    "parts joined count=\(parts.count) " +
                    "duration=\(String(format: "%.1f", duration)) file=\(first.lastPathComponent)"
                )
            } catch {
                Self.log("parts join failed; keeping \(parts.count) part files \(Self.describe(error))")
            }
            guard let self, case .finishing = self.state, self.capture == nil else { return }
            self.state = .saved(first)
            NSWorkspace.shared.activateFileViewerSelecting([first])
        }
    }

    /// Joins without re-encoding. On any error before the replace, every part is left as it was.
    nonisolated private static func joinParts(_ parts: [URL]) async throws -> Double {
        let composition = AVMutableComposition()
        var videoTrack: AVMutableCompositionTrack?
        var audioTracks: [AVMutableCompositionTrack] = []
        var cursor = CMTime.zero
        for part in parts {
            let asset = AVURLAsset(url: part)
            let duration = try await asset.load(.duration)
            let partRange = CMTimeRange(start: .zero, duration: duration)
            if let source = try await asset.loadTracks(withMediaType: .video).first {
                if videoTrack == nil {
                    videoTrack = composition.addMutableTrack(
                        withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                    videoTrack?.preferredTransform = try await source.load(.preferredTransform)
                }
                let range = CMTimeRangeGetIntersection(try await source.load(.timeRange), otherRange: partRange)
                if !range.isEmpty {
                    try videoTrack?.insertTimeRange(range, of: source, at: CMTimeAdd(cursor, range.start))
                }
            }
            // A part whose mix failed keeps separate system and mic tracks; map by index so nothing is lost.
            for (index, source) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
                if index >= audioTracks.count {
                    guard let track = composition.addMutableTrack(
                        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                    ) else { throw JoinError.cannotBuildComposition }
                    audioTracks.append(track)
                }
                let range = CMTimeRangeGetIntersection(try await source.load(.timeRange), otherRange: partRange)
                if !range.isEmpty {
                    try audioTracks[index].insertTimeRange(range, of: source, at: CMTimeAdd(cursor, range.start))
                }
            }
            cursor = CMTimeAdd(cursor, duration)
        }
        guard videoTrack != nil else { throw JoinError.cannotBuildComposition }

        let first = parts[0]
        let temporaryURL = first.deletingPathExtension().appendingPathExtension("joining.mp4")
        try? FileManager.default.removeItem(at: temporaryURL)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw JoinError.cannotExport
        }
        do {
            try await export.export(to: temporaryURL, as: .mp4)
            _ = try FileManager.default.replaceItemAt(first, withItemAt: temporaryURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        for part in parts.dropFirst() {
            do {
                try FileManager.default.removeItem(at: part)
            } catch {
                log("could not delete joined part file=\(part.lastPathComponent) \(describe(error))")
            }
        }
        return cursor.seconds
    }

    private enum JoinError: LocalizedError {
        case cannotBuildComposition
        case cannotExport

        var errorDescription: String? {
            switch self {
            case .cannotBuildComposition: "The recording parts could not be put together."
            case .cannotExport: "The joined recording could not be exported."
            }
        }
    }

    private static func isSystemStopped(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            // -3804/-3805: service connection died; -3821: macOS stopped the stream. All need a new stream and writer.
            return [-3804, -3805, -3821].contains(nsError.code)
        }
        // Defensive only: Canvas no longer creates SCRecordingOutput.
        return nsError.domain == "com.apple.ReplayKit.RPRecordingErrorDomain"
            && nsError.code == -5814
    }

    private static func explain(_ error: Error) -> String {
        if isSystemStopped(error) {
            return "macOS stopped the capture stream after \(maximumRecoveryAttempts) automatic recovery attempts. Close other screen-recording or screen-sharing apps, then try again."
        }
        let message = error.localizedDescription
        if message.localizedCaseInsensitiveContains("permission") ||
            message.localizedCaseInsensitiveContains("not authorized") ||
            message.localizedCaseInsensitiveContains("denied") {
            return "Allow Bicycle in System Settings › Privacy & Security › Screen Recording, then try again."
        }
        return "Bicycle could not record this demo: \(message)"
    }

    private func ensureScreenRecordingPermission() -> Bool {
        guard !CGPreflightScreenCaptureAccess() else {
            Self.log("screen recording authorization already granted")
            return true
        }
        Self.log("screen recording authorization absent; continuing to ScreenCaptureKit")
        // macOS 15's legacy preflight can return false while ScreenCaptureKit works; let the capture start error decide.
        return true
    }

    nonisolated fileprivate static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        var detail = "domain=\(nsError.domain) code=\(nsError.code) description=\(nsError.localizedDescription)"
        // AVFoundation's -11800 is a wrapper; the real cause is in the underlying error and reason.
        if let reason = nsError.localizedFailureReason {
            detail += " reason=\(reason)"
        }
        // Not declared in the macOS SDK headers, so read by its value.
        if let dependencies = nsError.userInfo["AVErrorFailedDependenciesKey"] {
            detail += " failed_dependencies=\(dependencies)"
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            detail += " underlying_domain=\(underlying.domain) underlying_code=\(underlying.code)" +
                " underlying_description=\(underlying.localizedDescription)"
        }
        return detail
    }

    nonisolated fileprivate static func log(_ message: String) {
        FileHandle.standardError.write(Data("[canvas demo recording] \(message)\n".utf8))
    }
}

/// Kept outside observable UI state so stream callbacks never mutate SwiftUI state from the capture queue.
private final class CanvasDisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Capped to leave headroom for on-device voice models on an 8 GB Mac; otherwise WindowServer stops the stream.
    private static let maximumPixelWidth = 1_920
    private static let framesPerSecond: Int32 = 24
    /// The encoder, writer input and sample queue can each hold a pool surface, so 3 runs dry; Apple documents 3 to 8.
    private static let queueDepth = 6

    struct Target: Sendable, Equatable {
        let displayID: CGDirectDisplayID
        let pixelWidth: Int
        let pixelHeight: Int
    }

    let outputURL: URL
    var onStarted: (@MainActor () -> Void)?
    var onFinished: (@MainActor (URL) -> Void)?
    var onFailed: (@MainActor (Error) -> Void)?

    private let sampleQueue = DispatchQueue(
        label: "com.canvas.demo-recorder.samples",
        qos: .userInitiated
    )
    private let terminalLock = NSLock()
    private var terminalClaimed = false
    private var stream: SCStream?
    private var movieWriter: CanvasMovieWriter?

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func start(capturing target: Target) async throws {
        DemoRecorder.log("loading shareable content")
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        DemoRecorder.log("shareable content loaded displays=\(content.displays.count)")
        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            DemoRecorder.log("target display unavailable id=\(target.displayID)")
            throw RecordingError.displayUnavailable
        }

        let recordingSize = Self.recordingSize(for: target)
        let configuration = SCStreamConfiguration()
        configuration.width = recordingSize.width
        configuration.height = recordingSize.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        configuration.queueDepth = Self.queueDepth
        configuration.capturesAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = false
        configuration.captureMicrophone = true
        configuration.showsCursor = true
        DemoRecorder.log(
            "stream configured system_audio=true microphone=true " +
            "source_size=\(target.pixelWidth)x\(target.pixelHeight) " +
            "recording_size=\(recordingSize.width)x\(recordingSize.height) " +
            "fps=\(Self.framesPerSecond) queue_depth=\(Self.queueDepth)"
        )

        let stream = SCStream(
            filter: SCContentFilter(display: display, excludingWindows: []),
            configuration: configuration,
            delegate: self
        )
        let movieWriter = try CanvasMovieWriter(
            outputURL: outputURL,
            width: recordingSize.width,
            height: recordingSize.height,
            framesPerSecond: Self.framesPerSecond,
            queue: sampleQueue
        )
        movieWriter.onFailed = { [weak self] error in
            self?.finishAfterFailure(error)
        }

        DemoRecorder.log("adding Canvas-owned screen and audio outputs")
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue)
        self.stream = stream
        self.movieWriter = movieWriter
        DemoRecorder.log("starting ScreenCaptureKit stream")
        try await stream.startCapture()
        DemoRecorder.log("ScreenCaptureKit stream started")
        Task { @MainActor [onStarted] in onStarted?() }
    }

    func stop() async throws {
        guard let stream else { throw RecordingError.notRunning }
        guard claimTerminal() else { return }
        DemoRecorder.log("stopping ScreenCaptureKit stream")
        var captureError: Error?
        do {
            try await stream.stopCapture()
        } catch where Self.isAlreadyStopped(error) {
            // The writer still holds everything received, so the stop succeeded.
            DemoRecorder.log("stream was already stopped; finalising the recording \(DemoRecorder.describe(error))")
        } catch {
            captureError = error
        }
        DemoRecorder.log("ScreenCaptureKit stream stopped")
        try await movieWriter?.finish(reason: "stop")
        if let captureError { throw captureError }
        await Self.mixAudioTracks(at: outputURL)
        Task { @MainActor [outputURL, onFinished] in onFinished?(outputURL) }
    }

    func pause() {
        movieWriter?.pause()
    }

    func resume() {
        movieWriter?.resume()
    }

    private static func isAlreadyStopped(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamErrorDomain && nsError.code == -3808
    }

    /// Most players play only the first audio track. A failed mix keeps the original.
    private static func mixAudioTracks(at url: URL) async {
        do {
            let result = try await DemoAudioMixer.mixIntoSingleTrack(fileAt: url)
            func decibels(_ value: Float?) -> String {
                value.map { String(format: "%.1f", $0) } ?? "none"
            }
            DemoRecorder.log(
                "audio mixed mic_gain_db=\(decibels(result.microphoneGainDecibels)) " +
                "mic_speech_db=\(decibels(result.microphoneSpeechDecibels)) " +
                "system_speech_db=\(decibels(result.systemSpeechDecibels)) " +
                "duration=\(String(format: "%.1f", result.duration))"
            )
        } catch {
            DemoRecorder.log("audio mix failed \(DemoRecorder.describe(error))")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        movieWriter?.append(sampleBuffer, type: outputType)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let detail = DemoRecorder.describe(error)
        DemoRecorder.log("stream delegate stopped with error \(detail)")
        finishAfterFailure(error)
    }

    private func finishAfterFailure(_ error: Error) {
        guard claimTerminal() else { return }
        Task { [weak self] in
            guard let self else { return }
            // Finalise what was received before reporting. Stop the stream first (a writer failure leaves it running); a throw here is ignored.
            try? await self.stream?.stopCapture()
            do {
                try await self.movieWriter?.finish(reason: "failure")
                // Mix an interrupted part too, or the mic track is lost when parts are joined.
                await Self.mixAudioTracks(at: self.outputURL)
            } catch {
                DemoRecorder.log("could not finalize interrupted recording \(DemoRecorder.describe(error))")
            }
            await MainActor.run { [onFailed] in onFailed?(error) }
        }
    }

    private func claimTerminal() -> Bool {
        terminalLock.lock()
        defer { terminalLock.unlock() }
        guard !terminalClaimed else { return false }
        terminalClaimed = true
        return true
    }

    private static func recordingSize(for target: Target) -> (width: Int, height: Int) {
        guard target.pixelWidth > maximumPixelWidth else {
            return (width: even(target.pixelWidth), height: even(target.pixelHeight))
        }
        let scale = Double(maximumPixelWidth) / Double(target.pixelWidth)
        return (
            width: maximumPixelWidth,
            height: even(Int((Double(target.pixelHeight) * scale).rounded()))
        )
    }

    private static func even(_ value: Int) -> Int {
        max(value - (value % 2), 2)
    }

    private enum RecordingError: LocalizedError {
        case displayUnavailable
        case notRunning

        var errorDescription: String? {
            switch self {
            case .displayUnavailable: "The display Bicycle is on is not available to record."
            case .notRunning: "No demo recording is currently running."
            }
        }
    }
}

/// All outputs use `queue`, so AVAssetWriter is never called concurrently. Touch state only on `queue`.
private final class CanvasMovieWriter: @unchecked Sendable {
    var onFailed: ((Error) -> Void)?

    private let writer: AVAssetWriter
    private let queue: DispatchQueue
    private let videoInput: AVAssetWriterInput
    private let systemAudioInput: AVAssetWriterInput
    private let microphoneInput: AVAssetWriterInput
    private var sessionStarted = false
    private var finishing = false
    private var reportedFailure = false
    private var counts = FrameCounts()
    /// `finish` ends the session here so the last video frame lasts to the end.
    private var latestEndTime: CMTime?
    private var paused = false
    private var awaitingFirstSampleAfterResume = false
    /// Samples are moved back by this so the file has no gap where a pause was.
    private var pausedTotal: CMTime = .zero
    /// Keeps a resumed video frame from landing on the previous frame's time.
    private let frameInterval: CMTime
    /// Sources resume in no fixed order after a pause; a sample landing before its input's previous one is dropped.
    private var inputClocks: [Int: (start: CMTime, end: CMTime)] = [:]

    private struct FrameCounts {
        var screenSamples = 0
        var complete = 0
        var idle = 0
        var blank = 0
        var started = 0
        var suspended = 0
        var stopped = 0
        var noStatus = 0
        var completeWithoutImage = 0
        var notReady = 0
        var droppedBackpressure = 0
        var appended = 0
        var appendFailed = 0
        var firstAppendedTime: CMTime?
        var lastAppendedTime: CMTime?

        mutating func record(_ status: SCFrameStatus?) {
            screenSamples += 1
            switch status {
            case .complete: complete += 1
            case .idle: idle += 1
            case .blank: blank += 1
            case .started: started += 1
            case .suspended: suspended += 1
            case .stopped: stopped += 1
            case .none: noStatus += 1
            @unknown default: noStatus += 1
            }
        }

        func summary(reason: String) -> String {
            var span = 0.0
            if let first = firstAppendedTime, let last = lastAppendedTime {
                span = CMTimeGetSeconds(CMTimeSubtract(last, first))
            }
            return "frame summary reason=\(reason) screen_samples=\(screenSamples) " +
                "complete=\(complete) idle=\(idle) blank=\(blank) started=\(started) " +
                "suspended=\(suspended) stopped=\(stopped) no_status=\(noStatus) " +
                "complete_without_image=\(completeWithoutImage) not_ready=\(notReady) " +
                "video_dropped_backpressure=\(droppedBackpressure) " +
                "video_appended=\(appended) video_append_failed=\(appendFailed) " +
                "video_span=\(String(format: "%.2f", span))s"
        }
    }

    init(outputURL: URL, width: Int, height: Int, framesPerSecond: Int32,
         queue: DispatchQueue) throws {
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        self.queue = queue
        frameInterval = CMTime(value: 1, timescale: framesPerSecond)

        videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 4_000_000,
                    AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                    AVVideoMaxKeyFrameIntervalKey: framesPerSecond * 2,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    // B-frame reordering holds ScreenCaptureKit pool surfaces in the encoder, so the pool runs dry.
                    AVVideoAllowFrameReorderingKey: false,
                ],
            ]
        )
        systemAudioInput = Self.audioInput(channels: 2, bitRate: 192_000)
        microphoneInput = Self.audioInput(channels: 1, bitRate: 96_000)

        videoInput.expectsMediaDataInRealTime = true
        systemAudioInput.expectsMediaDataInRealTime = true
        microphoneInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(videoInput),
              writer.canAdd(systemAudioInput),
              writer.canAdd(microphoneInput) else {
            throw RecordingError.cannotConfigureWriter
        }
        writer.add(videoInput)
        writer.add(systemAudioInput)
        writer.add(microphoneInput)
    }

    func pause() {
        queue.async { [self] in
            guard !finishing, !paused else { return }
            paused = true
            awaitingFirstSampleAfterResume = false
            DemoRecorder.log("writer paused")
        }
    }

    func resume() {
        queue.async { [self] in
            guard !finishing, paused else { return }
            paused = false
            awaitingFirstSampleAfterResume = true
            DemoRecorder.log("writer resumed")
        }
    }

    func append(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        guard !finishing, !paused else { return }

        var hasImage = false
        var status: SCFrameStatus?
        if type == .screen {
            status = Self.frameStatus(of: sampleBuffer)
            counts.record(status)
            hasImage = CMSampleBufferGetImageBuffer(sampleBuffer) != nil
            if status == .complete, !hasImage { counts.completeWithoutImage += 1 }
        }

        var presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              presentationTime.isValid, presentationTime.isNumeric else {
            if type == .screen { counts.notReady += 1 }
            return
        }

        // Status-only screen samples carry no image; starting or appending one fails the writer with -11800.
        if type == .screen, !(hasImage && status == .complete) { return }

        if awaitingFirstSampleAfterResume {
            awaitingFirstSampleAfterResume = false
            if let latestEndTime {
                let resumeAt = CMTimeAdd(CMTimeAdd(latestEndTime, pausedTotal), frameInterval)
                let gap = CMTimeSubtract(presentationTime, resumeAt)
                if CMTimeCompare(gap, .zero) > 0 {
                    pausedTotal = CMTimeAdd(pausedTotal, gap)
                }
                DemoRecorder.log(
                    "pause closed gap=\(String(format: "%.2f", CMTimeGetSeconds(gap)))s " +
                    "paused_total=\(String(format: "%.2f", CMTimeGetSeconds(pausedTotal)))s"
                )
            }
        }

        var sampleBuffer = sampleBuffer
        if CMTimeCompare(pausedTotal, .zero) > 0 {
            guard let retimed = Self.retimed(sampleBuffer, by: pausedTotal) else { return }
            sampleBuffer = retimed
            presentationTime = CMSampleBufferGetPresentationTimeStamp(retimed)
            if let clock = inputClocks[type.rawValue],
               CMTimeCompare(presentationTime, clock.start) <= 0 ||
               CMTimeCompare(presentationTime, clock.end) < 0 {
                return
            }
        }

        if !sessionStarted {
            // Anchor to the first video frame; earlier audio would land before the session.
            guard type == .screen else { return }
            guard writer.startWriting() else {
                reportWriterFailure(type: type, fallback: RecordingError.cannotStartWriter)
                return
            }
            writer.startSession(atSourceTime: presentationTime)
            sessionStarted = true
        }

        let input: AVAssetWriterInput
        switch type {
        case .screen: input = videoInput
        case .audio: input = systemAudioInput
        case .microphone: input = microphoneInput
        @unknown default: return
        }

        // Real-time source: dropping under backpressure is safer than blocking ScreenCaptureKit's queue.
        guard input.isReadyForMoreMediaData else {
            if type == .screen { counts.droppedBackpressure += 1 }
            return
        }
        guard input.append(sampleBuffer) else {
            if type == .screen { counts.appendFailed += 1 }
            reportWriterFailure(type: type, fallback: RecordingError.cannotAppendSample)
            return
        }
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let endTime = duration.isValid && duration.isNumeric
            ? CMTimeAdd(presentationTime, duration)
            : presentationTime
        if latestEndTime.map({ CMTimeCompare(endTime, $0) > 0 }) ?? true {
            latestEndTime = endTime
        }
        inputClocks[type.rawValue] = (start: presentationTime, end: endTime)
        if type == .screen {
            counts.appended += 1
            if counts.firstAppendedTime == nil { counts.firstAppendedTime = presentationTime }
            counts.lastAppendedTime = presentationTime
        }

        if writer.status == .failed {
            reportWriterFailure(type: type, fallback: RecordingError.cannotAppendSample)
        }
    }

    func finish(reason: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !finishing else {
                    continuation.resume()
                    return
                }
                finishing = true
                DemoRecorder.log(counts.summary(reason: reason))

                guard sessionStarted else {
                    writer.cancelWriting()
                    continuation.resume(throwing: RecordingError.noVideoFrames)
                    return
                }

                // A static screen sends only idle samples; without an explicit end the last frame gets no duration and plays as black.
                if let latestEndTime {
                    writer.endSession(atSourceTime: latestEndTime)
                }
                videoInput.markAsFinished()
                systemAudioInput.markAsFinished()
                microphoneInput.markAsFinished()
                writer.finishWriting { [self] in
                    guard writer.status == .completed else {
                        continuation.resume(
                            throwing: writer.error ?? RecordingError.cannotFinishWriter
                        )
                        return
                    }
                    continuation.resume()
                }
            }
        }
    }

    private func reportWriterFailure(type: SCStreamOutputType, fallback: Error) {
        guard !reportedFailure else { return }
        reportedFailure = true
        let error = writer.error ?? fallback
        DemoRecorder.log(
            "movie writer failed input=\(Self.name(of: type)) \(DemoRecorder.describe(error))"
        )
        onFailed?(error)
    }

    private static func retimed(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
                  sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count
              ) == noErr, count > 0 else { return nil }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(
                  sampleBuffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count
              ) == noErr else { return nil }
        for index in timing.indices {
            if timing[index].presentationTimeStamp.isValid {
                timing[index].presentationTimeStamp = CMTimeSubtract(timing[index].presentationTimeStamp, offset)
            }
            if timing[index].decodeTimeStamp.isValid {
                timing[index].decodeTimeStamp = CMTimeSubtract(timing[index].decodeTimeStamp, offset)
            }
        }
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
                  allocator: kCFAllocatorDefault,
                  sampleBuffer: sampleBuffer,
                  sampleTimingEntryCount: count,
                  sampleTimingArray: &timing,
                  sampleBufferOut: &copy
              ) == noErr else { return nil }
        return copy
    }

    private static func frameStatus(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
                  sampleBuffer, createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: rawStatus)
    }

    private static func name(of type: SCStreamOutputType) -> String {
        switch type {
        case .screen: "screen"
        case .audio: "audio"
        case .microphone: "microphone"
        @unknown default: "unknown"
        }
    }

    private static func audioInput(channels: Int, bitRate: Int) -> AVAssetWriterInput {
        AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: bitRate,
            ]
        )
    }

    private enum RecordingError: LocalizedError {
        case cannotConfigureWriter
        case cannotStartWriter
        case cannotAppendSample
        case cannotFinishWriter
        case noVideoFrames

        var errorDescription: String? {
            switch self {
            case .cannotConfigureWriter: "Bicycle could not configure the movie encoder."
            case .cannotStartWriter: "Bicycle could not start the movie encoder."
            case .cannotAppendSample: "Bicycle could not write a recording sample."
            case .cannotFinishWriter: "Bicycle could not finish the movie file."
            case .noVideoFrames: "No video frames arrived before recording stopped."
            }
        }
    }
}
