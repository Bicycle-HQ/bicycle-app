import AVFoundation
import CoreMedia
import Foundation

/// Mixes the mic into the first audio track, the only one most players play. Mic gain is measured per recording; the video is copied untouched.
enum DemoAudioMixer {
    static let silenceFloorDecibels: Float = -55
    static let fallbackTargetDecibels: Float = -24
    static let gainRangeDecibels: ClosedRange<Float> = -12...24
    static let measureFrameSeconds = 0.05
    /// Headroom for the AAC encoder.
    static let peakLimit: Float = 0.9

    static let sampleRate = 48_000
    fileprivate static let framesPerOutputBuffer: Int64 = 4_096
    private static let clipKnee: Float = 0.7

    struct MixResult {
        let duration: Double
        let microphoneGainDecibels: Float
        let microphoneSpeechDecibels: Float?
        let systemSpeechDecibels: Float?
    }

    /// Replaces the file in place; on error the original is left as it was.
    static func mixIntoSingleTrack(fileAt url: URL) async throws -> MixResult {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw MixError.noVideoTrack
        }
        let videoFormat = try await videoTrack.load(.formatDescriptions).first
        let videoTransform = try await videoTrack.load(.preferredTransform)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { throw MixError.noAudioTracks }
        var channelCounts: [UInt32] = []
        for track in audioTracks {
            let format = try await track.load(.formatDescriptions).first
            let description = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            channelCounts.append(description?.mChannelsPerFrame ?? 0)
        }
        // The writer records the mic as the only mono track, after system audio.
        let microphoneIndex = channelCounts.firstIndex(of: 1)
            ?? (audioTracks.count == 2 ? 1 : nil)

        var levels: [TrackLevel] = []
        for track in audioTracks {
            levels.append(try await measureLevel(of: track, in: asset))
        }
        let microphoneLevel = microphoneIndex.map { levels[$0] }
        let systemSpeech = levels.indices
            .filter { $0 != microphoneIndex }
            .compactMap { levels[$0].speechDecibels }
            .max()
        let gainDecibels = microphoneLevel.map {
            microphoneGainDecibels(for: $0, systemSpeechDecibels: systemSpeech)
        } ?? 0
        let microphoneGain = pow(10, gainDecibels / 20)
        let gains = audioTracks.indices.map { $0 == microphoneIndex ? microphoneGain : 1 }

        let temporaryURL = url.deletingPathExtension().appendingPathExtension("mixing.mp4")
        try? FileManager.default.removeItem(at: temporaryURL)

        do {
            let job = try MixJob(
                asset: asset,
                videoTrack: videoTrack,
                videoFormat: videoFormat,
                videoTransform: videoTransform,
                audioTracks: audioTracks,
                gains: gains,
                outputURL: temporaryURL
            )
            try await job.run()
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        return MixResult(
            duration: duration.seconds,
            microphoneGainDecibels: gainDecibels,
            microphoneSpeechDecibels: microphoneLevel?.speechDecibels,
            systemSpeechDecibels: systemSpeech
        )
    }

    struct TrackLevel {
        let speechDecibels: Float?
        let peak: Float
    }

    static func microphoneGainDecibels(for microphone: TrackLevel, systemSpeechDecibels: Float?) -> Float {
        guard let speech = microphone.speechDecibels else { return 0 }
        let target = systemSpeechDecibels ?? fallbackTargetDecibels
        var gain = min(max(target - speech, gainRangeDecibels.lowerBound), gainRangeDecibels.upperBound)
        if microphone.peak > 0 {
            gain = min(gain, 20 * log10(peakLimit / microphone.peak))
        }
        return gain
    }

    private static func measureLevel(of track: AVAssetTrack, in asset: AVAsset) async throws -> TrackLevel {
        try await LevelMeter(asset: asset, track: track).run()
    }

    /// The reader upmixes the mono mic to both channels.
    fileprivate static var pcmSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    /// Continuous slope at the knee, so loud peaks bend instead of clipping hard.
    static func softClip(_ sample: Float) -> Float {
        let magnitude = abs(sample)
        guard magnitude > clipKnee else { return sample }
        let range = peakLimit - clipKnee
        let bent = clipKnee + range * tanh((magnitude - clipKnee) / range)
        return sample < 0 ? -bent : bent
    }

    enum MixError: LocalizedError {
        case noVideoTrack
        case noAudioTracks
        case cannotConfigure
        case cannotStart(Error?)
        case readFailed(Error?)
        case writeFailed(Error?)
        case cannotBuildAudioBuffer(OSStatus)
        case stalled

        var errorDescription: String? {
            switch self {
            case .noVideoTrack: "The recording has no video track."
            case .noAudioTracks: "The recording has no audio tracks."
            case .cannotConfigure: "The audio mix could not configure its reader or writer."
            case let .cannotStart(error): "The audio mix could not start: \(error?.localizedDescription ?? "unknown")."
            case let .readFailed(error): "The audio mix could not read the recording: \(error?.localizedDescription ?? "unknown")."
            case let .writeFailed(error): "The audio mix could not write the movie: \(error?.localizedDescription ?? "unknown")."
            case let .cannotBuildAudioBuffer(status): "The audio mix could not build a sample buffer (status \(status))."
            case .stalled: "The audio mix writer stopped accepting samples."
            }
        }
    }
}

/// Synchronous on its own queue so AVAssetReader/Writer are never touched from two threads.
private final class MixJob: @unchecked Sendable {
    private static let stallTimeout: TimeInterval = 30

    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let videoOutput: AVAssetReaderTrackOutput
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput
    private var mixer: TimelineMixer
    private let queue = DispatchQueue(label: "com.canvas.demo-recorder.audio-mix", qos: .utility)

    init(asset: AVAsset, videoTrack: AVAssetTrack, videoFormat: CMFormatDescription?,
         videoTransform: CGAffineTransform, audioTracks: [AVAssetTrack], gains: [Float],
         outputURL: URL) throws {
        reader = try AVAssetReader(asset: asset)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat
        )
        videoInput.transform = videoTransform

        let pcmSettings = DemoAudioMixer.pcmSettings
        var sources: [TimelineMixer.Source] = []
        for (track, gain) in zip(audioTracks, gains) {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
            guard reader.canAdd(output) else { throw DemoAudioMixer.MixError.cannotConfigure }
            reader.add(output)
            sources.append(TimelineMixer.Source(output: output, gain: gain))
        }
        guard reader.canAdd(videoOutput) else { throw DemoAudioMixer.MixError.cannotConfigure }
        reader.add(videoOutput)
        mixer = try TimelineMixer(sources: sources, reader: reader)

        audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: DemoAudioMixer.sampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ]
        )
        videoInput.expectsMediaDataInRealTime = false
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw DemoAudioMixer.MixError.cannotConfigure
        }
        writer.add(videoInput)
        writer.add(audioInput)
    }

    func run() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try runSynchronously()
                    continuation.resume()
                } catch {
                    reader.cancelReading()
                    if writer.status == .writing { writer.cancelWriting() }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runSynchronously() throws {
        guard reader.startReading() else { throw DemoAudioMixer.MixError.cannotStart(reader.error) }
        guard writer.startWriting() else { throw DemoAudioMixer.MixError.cannotStart(writer.error) }
        writer.startSession(atSourceTime: .zero)

        var pendingVideo = try nextVideoSample()
        var pendingAudio = try mixer.nextBuffer()
        if pendingVideo == nil { videoInput.markAsFinished() }
        if pendingAudio == nil { audioInput.markAsFinished() }
        var lastProgress = Date()

        // Offer both inputs: the writer interleaves and holds back the one ahead.
        while pendingVideo != nil || pendingAudio != nil {
            if writer.status == .failed { throw DemoAudioMixer.MixError.writeFailed(writer.error) }
            let videoReady = pendingVideo != nil && videoInput.isReadyForMoreMediaData
            let audioReady = pendingAudio != nil && audioInput.isReadyForMoreMediaData
            let feedVideo: Bool
            switch (videoReady, audioReady) {
            case (true, true):
                feedVideo = CMSampleBufferGetPresentationTimeStamp(pendingVideo!)
                    <= CMSampleBufferGetPresentationTimeStamp(pendingAudio!)
            case (true, false): feedVideo = true
            case (false, true): feedVideo = false
            case (false, false):
                if Date().timeIntervalSince(lastProgress) > Self.stallTimeout {
                    throw DemoAudioMixer.MixError.stalled
                }
                usleep(2_000)
                continue
            }

            if feedVideo, let sample = pendingVideo {
                guard videoInput.append(sample) else { throw DemoAudioMixer.MixError.writeFailed(writer.error) }
                pendingVideo = try nextVideoSample()
                if pendingVideo == nil { videoInput.markAsFinished() }
            } else if let sample = pendingAudio {
                guard audioInput.append(sample) else { throw DemoAudioMixer.MixError.writeFailed(writer.error) }
                pendingAudio = try mixer.nextBuffer()
                if pendingAudio == nil { audioInput.markAsFinished() }
            }
            lastProgress = Date()
        }

        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else { throw DemoAudioMixer.MixError.writeFailed(writer.error) }
    }

    private func nextVideoSample() throws -> CMSampleBuffer? {
        if let sample = videoOutput.copyNextSampleBuffer() { return sample }
        if reader.status == .failed { throw DemoAudioMixer.MixError.readFailed(reader.error) }
        return nil
    }
}

private final class LevelMeter: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let queue = DispatchQueue(label: "com.canvas.demo-recorder.audio-measure", qos: .utility)

    init(asset: AVAsset, track: AVAssetTrack) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: DemoAudioMixer.pcmSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw DemoAudioMixer.MixError.cannotConfigure }
        reader.add(output)
    }

    func run() async throws -> DemoAudioMixer.TrackLevel {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DemoAudioMixer.TrackLevel, Error>) in
            queue.async { [self] in
                do {
                    continuation.resume(returning: try measureSynchronously())
                } catch {
                    reader.cancelReading()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func measureSynchronously() throws -> DemoAudioMixer.TrackLevel {
        guard reader.startReading() else { throw DemoAudioMixer.MixError.cannotStart(reader.error) }
        let frameLength = Int(Double(DemoAudioMixer.sampleRate) * DemoAudioMixer.measureFrameSeconds)
        let floorPower = pow(10, Double(DemoAudioMixer.silenceFloorDecibels) / 10)
        var frameSum = 0.0
        var frameValues = 0
        var speechSum = 0.0
        var speechValues = 0
        var peak: Float = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let valueCount = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard valueCount > 0 else { continue }
            var values = [Float](repeating: 0, count: valueCount)
            let status = values.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!
                )
            }
            guard status == kCMBlockBufferNoErr else { throw DemoAudioMixer.MixError.readFailed(nil) }
            for value in values {
                peak = max(peak, abs(value))
                frameSum += Double(value) * Double(value)
                frameValues += 1
                if frameValues == frameLength * 2 {
                    if frameSum / Double(frameValues) > floorPower {
                        speechSum += frameSum
                        speechValues += frameValues
                    }
                    frameSum = 0
                    frameValues = 0
                }
            }
        }
        if reader.status == .failed { throw DemoAudioMixer.MixError.readFailed(reader.error) }
        let speech = speechValues > 0
            ? Float(10 * log10(speechSum / Double(speechValues)))
            : nil
        return DemoAudioMixer.TrackLevel(speechDecibels: speech, peak: peak)
    }
}

/// Buffers are placed by presentation timestamp, so late, early or dropped samples stay aligned.
private struct TimelineMixer {
    struct Source {
        let output: AVAssetReaderTrackOutput
        let gain: Float
        var start: Int64 = 0
        var samples: [Float] = []
        var finished = false

        var end: Int64 { start + Int64(samples.count / 2) }
    }

    private var sources: [Source]
    private let reader: AVAssetReader
    private let format: CMAudioFormatDescription
    private var cursor: Int64 = 0

    init(sources: [Source], reader: AVAssetReader) throws {
        self.sources = sources
        self.reader = reader
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(DemoAudioMixer.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        )
        guard status == noErr, let format else {
            throw DemoAudioMixer.MixError.cannotBuildAudioBuffer(status)
        }
        self.format = format
    }

    mutating func nextBuffer() throws -> CMSampleBuffer? {
        let chunk = DemoAudioMixer.framesPerOutputBuffer
        while true {
            let active = sources.indices.filter { !sources[$0].finished }
            // Frames before every unfinished track's buffered end are final.
            let limit = active.isEmpty
                ? (sources.map(\.end).max() ?? cursor)
                : active.map { sources[$0].end }.min()!
            if limit - cursor >= chunk || (active.isEmpty && limit > cursor) {
                return try emit(frames: Int(min(chunk, limit - cursor)))
            }
            if active.isEmpty { return nil }
            // Reading the furthest-behind track keeps the reader's outputs advancing together.
            let lagging = active.min { sources[$0].end < sources[$1].end }!
            try read(into: lagging)
        }
    }

    private mutating func read(into index: Int) throws {
        guard let sample = sources[index].output.copyNextSampleBuffer() else {
            if reader.status == .failed { throw DemoAudioMixer.MixError.readFailed(reader.error) }
            sources[index].finished = true
            return
        }
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sample)
        guard presentation.isNumeric else { return }
        let valueCount = min(frames * 2, CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
        var values = [Float](repeating: 0, count: valueCount)
        let status = values.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!
            )
        }
        guard status == kCMBlockBufferNoErr else { throw DemoAudioMixer.MixError.readFailed(nil) }

        var at = Int64((presentation.seconds * Double(DemoAudioMixer.sampleRate)).rounded())
        var incoming = values[...]
        var source = sources[index]
        if at < source.end {
            let skip = Int(source.end - at)
            guard skip * 2 < incoming.count else { return }
            incoming = incoming.dropFirst(skip * 2)
            at = source.end
        }
        if at > source.end {
            if source.samples.isEmpty {
                source.start = at
            } else {
                source.samples.append(contentsOf: repeatElement(0, count: Int(at - source.end) * 2))
            }
        }
        source.samples.append(contentsOf: incoming)
        sources[index] = source
    }

    private mutating func emit(frames: Int) throws -> CMSampleBuffer {
        var mixed = [Float](repeating: 0, count: frames * 2)
        for source in sources {
            let offset = Int(cursor - source.start)
            let available = source.samples.count / 2
            for frame in 0..<frames {
                let sourceFrame = offset + frame
                guard sourceFrame >= 0, sourceFrame < available else { continue }
                mixed[frame * 2] += source.samples[sourceFrame * 2] * source.gain
                mixed[frame * 2 + 1] += source.samples[sourceFrame * 2 + 1] * source.gain
            }
        }
        for i in mixed.indices { mixed[i] = DemoAudioMixer.softClip(mixed[i]) }

        let buffer = try makeSampleBuffer(mixed, frames: frames, at: cursor)
        cursor += Int64(frames)
        for index in sources.indices {
            let consumed = Int(max(0, min(cursor - sources[index].start, Int64(sources[index].samples.count / 2))))
            sources[index].samples.removeFirst(consumed * 2)
            sources[index].start = max(sources[index].start + Int64(consumed), cursor)
        }
        return buffer
    }

    private func makeSampleBuffer(_ values: [Float], frames: Int, at frame: Int64) throws -> CMSampleBuffer {
        let byteCount = values.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else {
            throw DemoAudioMixer.MixError.cannotBuildAudioBuffer(status)
        }
        status = values.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw DemoAudioMixer.MixError.cannotBuildAudioBuffer(status)
        }
        var sample: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: frames,
            presentationTimeStamp: CMTime(value: frame, timescale: CMTimeScale(DemoAudioMixer.sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else {
            throw DemoAudioMixer.MixError.cannotBuildAudioBuffer(status)
        }
        return sample
    }
}
