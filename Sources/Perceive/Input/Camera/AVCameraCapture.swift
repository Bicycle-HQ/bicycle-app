import AVFoundation
import CoreMedia
import Foundation

/// Only `CameraSource` talks to this. Session changes run on one serial queue; frames arrive on another.
public final class AVCameraCapture: NSObject, CameraCapture, AVCaptureVideoDataOutputSampleBufferDelegate,
    @unchecked Sendable {

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "canvas.camera.session")
    private let frameQueue = DispatchQueue(label: "canvas.camera.frames", qos: .userInitiated)

    private var device: AVCaptureDevice?
    private var configured = false
    private var inUseObservation: NSKeyValueObservation?
    private var notificationTokens: [any NSObjectProtocol] = []
    /// Read on `sessionQueue` only.
    private var wanted: CameraRequirements?

    private var onFrame: (@Sendable (CameraFrame) -> Void)?
    private var onStatus: (@Sendable (CameraStatus) -> Void)?

    public override init() {
        super.init()
    }

    public func setHandlers(onFrame: @escaping @Sendable (CameraFrame) -> Void,
                            onStatus: @escaping @Sendable (CameraStatus) -> Void) {
        self.onFrame = onFrame
        self.onStatus = onStatus
    }

    public func run(_ requirements: CameraRequirements) {
        sessionQueue.async { [self] in
            wanted = requirements
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                apply(requirements)
            case .notDetermined:
                // `NSCameraUsageDescription` in Info.plist is the sentence the prompt shows.
                AVCaptureDevice.requestAccess(for: .video) { [self] granted in
                    sessionQueue.async { [self] in
                        guard let wanted else { return }
                        if granted { apply(wanted) } else { onStatus?(.denied) }
                    }
                }
            default:
                onStatus?(.denied)
            }
        }
    }

    public func stop() {
        sessionQueue.async { [self] in
            wanted = nil
            if session.isRunning { session.stopRunning() }
        }
    }

    // MARK: - Session

    private func apply(_ requirements: CameraRequirements) {
        if !configured {
            guard configure() else { return }
        }
        session.beginConfiguration()
        session.sessionPreset = Self.preset(for: requirements)
        session.commitConfiguration()
        setFrameRate(requirements.fps)
        if !session.isRunning { session.startRunning() }
        onStatus?(device?.isInUseByAnotherApplication == true ? .inUseByAnotherApp : .running)
    }

    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(for: .video) else {
            onStatus?(.unavailable("No camera found."))
            return false
        }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            onStatus?(.unavailable("The camera could not be opened: \(error.localizedDescription)"))
            return false
        }
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            onStatus?(.unavailable("The camera could not be added to the capture session."))
            return false
        }
        session.addInput(input)
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        output.setSampleBufferDelegate(self, queue: frameQueue)
        session.addOutput(output)
        session.commitConfiguration()

        self.device = device
        inUseObservation = device.observe(\.isInUseByAnotherApplication, options: [.new]) { [weak self] device, _ in
            guard let self else { return }
            self.report(device.isInUseByAnotherApplication ? .inUseByAnotherApp : .running)
        }
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.report(.unavailable("The camera stopped: \(error?.localizedDescription ?? "unknown error")"))
        })
        notificationTokens.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil
        ) { [weak self] _ in
            self?.report(.inUseByAnotherApp)
        })
        notificationTokens.append(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil
        ) { [weak self] _ in
            self?.report(.running)
        })
        configured = true
        return true
    }

    /// Ignored after `stop()`: a late notification is about a session nobody uses.
    private func report(_ status: CameraStatus) {
        sessionQueue.async { [self] in
            guard wanted != nil else { return }
            onStatus?(status)
        }
    }

    private static func preset(for requirements: CameraRequirements) -> AVCaptureSession.Preset {
        if requirements.height <= 480 { return .vga640x480 }
        if requirements.height <= 720 { return .hd1280x720 }
        return .high
    }

    /// When the format cannot cap the rate, `CameraSource` thins the frames.
    private func setFrameRate(_ fps: Double) {
        guard let device, fps > 0 else { return }
        let supported = device.activeFormat.videoSupportedFrameRateRanges.contains {
            $0.minFrameRate <= fps && fps <= $0.maxFrameRate
        }
        guard supported, (try? device.lockForConfiguration()) != nil else { return }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
    }

    // MARK: - Frames

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(CameraFrame(pixelBuffer: buffer, time: ProcessInfo.processInfo.systemUptime))
    }
}
