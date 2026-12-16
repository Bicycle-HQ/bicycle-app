import Foundation

/// Mono float samples. A plain value, not `AVAudioPCMBuffer`, to keep `CanvasCore` free of AVFoundation and turns testable without a mic.
public struct CapturedAudio: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var duration: TimeInterval {
        sampleRate > 0 ? Double(samples.count) / sampleRate : 0
    }
}
