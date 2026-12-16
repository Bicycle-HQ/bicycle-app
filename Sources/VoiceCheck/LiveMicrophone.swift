import AVFoundation
import Base
import Perceive
import EchoKit
import Foundation

/// A short copy of `MicrophoneCapture.startContinuousCapture`; a device change ends the run instead of re-establishing capture.
final class LiveMicrophone: @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case permissionDenied
        case noInputDevice
        case converterUnavailable(String)
        case echoCancellationUnavailable(String)
        case engineFailed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "Microphone access was refused. Grant it in System Settings › Privacy & Security › Microphone."
            case .noInputDevice:
                return "No usable microphone: the input node reports no format."
            case let .converterUnavailable(detail):
                return "Could not prepare audio conversion: \(detail)"
            case let .echoCancellationUnavailable(detail):
                return "Could not enable echo cancellation: \(detail). Refusing to run with an open mic and no AEC."
            case let .engineFailed(detail):
                return "The microphone could not be started: \(detail)"
            }
        }
    }

    static func ensurePermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw CaptureError.permissionDenied
            }
        default:
            throw CaptureError.permissionDenied
        }
    }

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let chunkSamples: Int
    private var accumulator: [Float] = []
    private var onChunk: (@Sendable (CapturedAudio) -> Void)?
    /// Raw and converted peaks side by side, so a converter that writes zeros is not mistaken for silence.
    private var rawPeak: Float = 0
    private var convertedPeak: Float = 0
    private var firstBufferReport: String?

    /// When set, Apple's voice processing is off and this canceller runs instead; `nil` measures `--aec apple`.
    private let echoCanceller: (any EchoCancelling)?
    private let echoReference: EchoReferenceBus?

    init(chunkSamples: Int,
         echoCanceller: (any EchoCancelling)? = nil,
         echoReference: EchoReferenceBus? = nil) {
        self.chunkSamples = chunkSamples
        self.echoCanceller = echoCanceller
        self.echoReference = echoReference
    }

    func drainLevels() -> (raw: Float, converted: Float) {
        lock.lock()
        defer {
            rawPeak = 0
            convertedPeak = 0
            lock.unlock()
        }
        return (rawPeak, convertedPeak)
    }

    func firstBuffer() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return firstBufferReport
    }

    func inputDescription() -> String {
        let format = engine.inputNode.outputFormat(forBus: 0)
        return String(format: "%.0f Hz, %u ch → 16000 Hz mono", format.sampleRate, format.channelCount)
    }

    func start(onChunk: @escaping @Sendable (CapturedAudio) -> Void) throws {
        lock.lock()
        self.onChunk = onChunk
        accumulator.removeAll(keepingCapacity: true)
        lock.unlock()

        let input = engine.inputNode
        // Exactly one canceller runs: Apple's gates the near end before ours would see it.
        do {
            try input.setVoiceProcessingEnabled(echoCanceller == nil)
        } catch {
            throw CaptureError.echoCancellationUnavailable(error.localizedDescription)
        }

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { throw CaptureError.converterUnavailable("could not build a 16 kHz mono format") }
        guard let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw CaptureError.converterUnavailable("no converter from \(inputFormat.sampleRate) Hz")
        }
        // Voice processing can make the input 5 channels; without a channel map `AVAudioConverter` writes silence.
        if inputFormat.channelCount > 1 {
            converter.channelMap = [0]
        }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4_096, format: inputFormat) { [weak self] buffer, _ in
            self?.accept(buffer, through: converter, to: target)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        guard engine.isRunning else {
            input.removeTap(onBus: 0)
            throw CaptureError.engineFailed("the engine did not report running after start()")
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        lock.lock()
        onChunk = nil
        lock.unlock()
    }

    private func accept(_ buffer: AVAudioPCMBuffer, through converter: AVAudioConverter, to target: AVAudioFormat) {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        let outFrames = output.frameLength
        guard error == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }
        let converted = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))

        var rawLevel: Float = 0
        if let input = buffer.floatChannelData?[0] {
            for index in 0..<Int(buffer.frameLength) { rawLevel = max(rawLevel, abs(input[index])) }
        }
        let convertedLevel = converted.reduce(Float(0)) { max($0, abs($1)) }

        lock.lock()
        if firstBufferReport == nil {
            firstBufferReport = "tap buffer \(buffer.frameLength) frames of \(buffer.format) "
                + "→ converter in \(converter.inputFormat) out \(converter.outputFormat) "
                + "→ \(outFrames) frames, raw peak \(rawLevel), converted peak \(convertedLevel)"
        }
        rawPeak = max(rawPeak, rawLevel)
        convertedPeak = max(convertedPeak, convertedLevel)
        accumulator.append(contentsOf: converted)
        var chunks: [[Float]] = []
        while accumulator.count >= chunkSamples {
            chunks.append(Array(accumulator.prefix(chunkSamples)))
            accumulator.removeFirst(chunkSamples)
        }
        let deliver = onChunk
        lock.unlock()

        guard let deliver else { return }
        for chunk in chunks {
            var samples = chunk
            // Same placement as `MicrophoneCapture.appendContinuous`, so VAD, recogniser and gate read one signal.
            if let echoCanceller, let echoReference {
                let hops = samples.count / EchoReferenceAligner.hopSamples
                if hops > 0, samples.count % EchoReferenceAligner.hopSamples == 0,
                   let far = echoReference.takeReference(hops: hops) {
                    samples = echoCanceller.process(near: samples, far: far)
                }
            }
            deliver(CapturedAudio(samples: samples, sampleRate: 16_000))
        }
    }
}
