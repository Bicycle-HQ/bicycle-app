import Accelerate
import Foundation

/// Reproduces `WhisperFeatureExtractor(chunk_length=8)`: Smart Turn v3 takes mel features. A dense
/// DFT as GEMM because vDSP's FFT does not accept n_fft = 400.
public struct LogMelSpectrogram: Sendable {
    public static let sampleRate = 16_000
    public static let fftLength = 400
    public static let hopLength = 160
    public static let melBins = 80
    /// The reference drops the last of 801 frames.
    public static let frames = 800
    public static let windowSamples = 8 * 16_000
    public static let spectrumBins = fftLength / 2 + 1  // 201

    /// Periodic Hann (`np.hanning(401)[:-1]`), length 400.
    private let window: [Float]
    /// Row-major `[k][b]` (400 × 201) so a frame-major GEMM produces bin-major output.
    private let cosTable: [Float]
    private let sinTable: [Float]
    private let melFilters: [Float]

    public init() {
        let n = Self.fftLength
        window = (0..<n).map { Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double($0) / Double(n))) }

        var cosTable = [Float](repeating: 0, count: n * Self.spectrumBins)
        var sinTable = [Float](repeating: 0, count: n * Self.spectrumBins)
        for k in 0..<n {
            for b in 0..<Self.spectrumBins {
                let angle = -2.0 * Double.pi * Double(k) * Double(b) / Double(n)
                cosTable[k * Self.spectrumBins + b] = Float(cos(angle))
                sinTable[k * Self.spectrumBins + b] = Float(sin(angle))
            }
        }
        self.cosTable = cosTable
        self.sinTable = sinTable
        melFilters = Self.slaneyMelFilterBank()
    }

    /// Row-major `[mel][frame]`; only the last 8 s are used, left-padded when shorter.
    public func features(from samples: [Float]) -> [Float] {
        let normalized = Self.normalize(Self.lastWindow(of: samples))
        let padded = Self.reflectPad(normalized, by: Self.fftLength / 2)

        let frameCount = 1 + (padded.count - Self.fftLength) / Self.hopLength
        var framed = [Float](repeating: 0, count: frameCount * Self.fftLength)
        padded.withUnsafeBufferPointer { source in
            framed.withUnsafeMutableBufferPointer { destination in
                for frame in 0..<frameCount {
                    let start = frame * Self.hopLength
                    vDSP_vmul(
                        source.baseAddress! + start, 1, window, 1,
                        destination.baseAddress! + frame * Self.fftLength, 1,
                        vDSP_Length(Self.fftLength))
                }
            }
        }

        let bins = Self.spectrumBins
        var real = [Float](repeating: 0, count: frameCount * bins)
        var imaginary = [Float](repeating: 0, count: frameCount * bins)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(frameCount), Int32(bins), Int32(Self.fftLength), 1.0,
            framed, Int32(Self.fftLength), cosTable, Int32(bins), 0.0,
            &real, Int32(bins))
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(frameCount), Int32(bins), Int32(Self.fftLength), 1.0,
            framed, Int32(Self.fftLength), sinTable, Int32(bins), 0.0,
            &imaginary, Int32(bins))

        var power = [Float](repeating: 0, count: frameCount * bins)
        vDSP_vsq(real, 1, &power, 1, vDSP_Length(power.count))
        vDSP_vsq(imaginary, 1, &imaginary, 1, vDSP_Length(imaginary.count))
        vDSP_vadd(power, 1, imaginary, 1, &power, 1, vDSP_Length(power.count))

        var mel = [Float](repeating: 0, count: frameCount * Self.melBins)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(frameCount), Int32(Self.melBins), Int32(bins), 1.0,
            power, Int32(bins), melFilters, Int32(Self.melBins), 0.0,
            &mel, Int32(Self.melBins))

        var floorValue = Float(1e-10)
        vDSP_vthr(mel, 1, &floorValue, &mel, 1, vDSP_Length(mel.count))
        var count = Int32(mel.count)
        vvlog10f(&mel, mel, &count)

        // Also drops the final frame (`log_spec[:, :-1]`).
        var features = [Float](repeating: 0, count: Self.melBins * Self.frames)
        for frame in 0..<Self.frames {
            for bin in 0..<Self.melBins {
                features[bin * Self.frames + frame] = mel[frame * Self.melBins + bin]
            }
        }

        // Clamp over kept frames only, as the reference slices before `max() - 8`.
        var maximum = Float(0)
        vDSP_maxv(features, 1, &maximum, vDSP_Length(features.count))
        var lower = maximum - 8.0
        vDSP_vthr(features, 1, &lower, &features, 1, vDSP_Length(features.count))
        var offset = Float(4.0)
        var scale = Float(0.25)
        vDSP_vsadd(features, 1, &offset, &features, 1, vDSP_Length(features.count))
        vDSP_vsmul(features, 1, &scale, &features, 1, vDSP_Length(features.count))
        return features
    }

    // MARK: - Steps, each isolated so a test can pin it

    public static func lastWindow(of samples: [Float]) -> [Float] {
        if samples.count >= windowSamples {
            return Array(samples.suffix(windowSamples))
        }
        return [Float](repeating: 0, count: windowSamples - samples.count) + samples
    }

    /// Over the whole window including padding: the reference normalises after padding. `sqrt(var + eps)`, not `max(std, eps)`.
    public static func normalize(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }
        var mean = Float(0)
        vDSP_meanv(samples, 1, &mean, vDSP_Length(samples.count))
        var centered = [Float](repeating: 0, count: samples.count)
        var negativeMean = -mean
        vDSP_vsadd(samples, 1, &negativeMean, &centered, 1, vDSP_Length(samples.count))
        var meanSquare = Float(0)
        vDSP_measqv(centered, 1, &meanSquare, vDSP_Length(centered.count))
        var scale = 1.0 / (meanSquare + 1e-7).squareRoot()
        vDSP_vsmul(centered, 1, &scale, &centered, 1, vDSP_Length(centered.count))
        return centered
    }

    /// Edge sample not repeated: `[a,b,c]` by 2 is `[c,b,a,b,c,b,a]`.
    public static func reflectPad(_ samples: [Float], by amount: Int) -> [Float] {
        guard amount > 0, samples.count > 1 else { return samples }
        var padded = [Float]()
        padded.reserveCapacity(samples.count + 2 * amount)
        for offset in stride(from: amount, to: 0, by: -1) { padded.append(samples[offset]) }
        padded.append(contentsOf: samples)
        let last = samples.count - 1
        for offset in 1...amount { padded.append(samples[last - offset]) }
        return padded
    }

    // MARK: - Mel filterbank

    package static func hertzToMel(_ frequency: Double) -> Double {
        let minimumLogHertz = 1000.0
        let minimumLogMel = 15.0
        let step = 27.0 / log(6.4)
        if frequency >= minimumLogHertz {
            return minimumLogMel + log(frequency / minimumLogHertz) * step
        }
        return 3.0 * frequency / 200.0
    }

    package static func melToHertz(_ mel: Double) -> Double {
        let minimumLogHertz = 1000.0
        let minimumLogMel = 15.0
        let step = log(6.4) / 27.0
        if mel >= minimumLogMel {
            return minimumLogHertz * exp(step * (mel - minimumLogMel))
        }
        return 200.0 * mel / 3.0
    }

    /// Matches `mel_filter_bank(norm="slaney", mel_scale="slaney")`.
    static func slaneyMelFilterBank() -> [Float] {
        let bins = spectrumBins
        let mels = melBins
        let nyquist = Double(sampleRate / 2)
        let fftFrequencies = (0..<bins).map { nyquist * Double($0) / Double(bins - 1) }

        let melMaximum = hertzToMel(nyquist)
        let filterFrequencies = (0..<(mels + 2)).map {
            melToHertz(melMaximum * Double($0) / Double(mels + 1))
        }

        var filters = [Float](repeating: 0, count: bins * mels)
        for bin in 0..<bins {
            for mel in 0..<mels {
                let lower = filterFrequencies[mel]
                let centre = filterFrequencies[mel + 1]
                let upper = filterFrequencies[mel + 2]
                let down = (fftFrequencies[bin] - lower) / (centre - lower)
                let up = (upper - fftFrequencies[bin]) / (upper - centre)
                let value = max(0.0, min(down, up))
                filters[bin * mels + mel] = Float(value * (2.0 / (upper - lower)))
            }
        }
        return filters
    }
}
