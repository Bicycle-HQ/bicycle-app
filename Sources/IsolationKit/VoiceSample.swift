import Foundation

/// voxlock's `loud_sample(s, sec=3, within=30)`: the 3 s the enrol graph takes.
public enum VoiceSampleSelection {
    public static let sampleRate = 16_000

    public static func fit(_ samples: [Float]) -> [Float]? {
        let need = VoxLockModels.sampleCount
        guard samples.count >= need else { return nil }
        guard samples.count > need else { return samples }
        let segment = Array(samples.prefix(30 * sampleRate))
        let frames = segment.count / 160
        let width = 300
        guard frames > width else { return Array(segment.prefix(need)) }
        var energy = [Double](repeating: 0, count: frames)
        for i in 0..<frames {
            var sum = 0.0
            for s in segment[(i * 160)..<(i * 160 + 160)] { sum += Double(s) * Double(s) }
            energy[i] = sum / 160
        }
        // The first maximum wins, as argmax does.
        var running = energy[0..<width].reduce(0, +)
        var best = running
        var bestAt = 0
        if frames > width {
            for i in 1...(frames - width) {
                running += energy[i + width - 1] - energy[i - 1]
                if running > best { best = running; bestAt = i }
            }
        }
        let start = bestAt * 160
        let picked = Array(segment[start..<min(segment.count, start + need)])
        return picked.count == need ? picked : nil
    }
}

/// voxlock's `live()` rule: 10 ms frames at least 10 dB above the quietest of the last 2 s, until 300 are in hand.
public struct VoiceSampleCollector: Sendable {
    static let frame = 160
    static let floorWindow = 200
    static let minimumFloorHistory = 20
    static let marginDB: Double = 10
    static let silenceFloorDB: Double = -90
    public static let framesNeeded = 300

    private var energy: [Double] = []
    private var voiced: [Float] = []
    private var rest: [Float] = []

    public init() {}

    public var voicedFrames: Int { voiced.count / Self.frame }

    public mutating func feed(_ chunk: [Float]) -> [Float]? {
        var samples = rest + chunk
        var at = 0
        while samples.count - at >= Self.frame {
            let frame = samples[at..<(at + Self.frame)]
            at += Self.frame
            var sum = 0.0
            for s in frame { sum += Double(s) * Double(s) }
            let level = 10 * log10(sum / Double(Self.frame) + 1e-10)
            if level > Self.silenceFloorDB {
                energy.append(level)
                if energy.count > Self.floorWindow { energy.removeFirst() }
            }
            if energy.count >= Self.minimumFloorHistory, let floor = energy.min(),
               level >= floor + Self.marginDB {
                voiced += frame
            }
        }
        samples.removeFirst(at)
        rest = samples
        guard voiced.count >= Self.framesNeeded * Self.frame else { return nil }
        let sample = Array(voiced.prefix(Self.framesNeeded * Self.frame))
        voiced = []
        energy = []
        return sample
    }

    /// Called when audio stops being contiguous, so frames are not joined across a skipped reply.
    public mutating func breakContinuity() {
        rest = []
    }
}

/// Never uploaded.
public final class VoiceSampleStore: @unchecked Sendable {
    public enum Source: String, Codable, Sendable {
        case recorded
        case automatic
    }

    public struct Info: Codable, Sendable, Equatable {
        public var source: Source
        public var date: Date
        public var inputDeviceUID: String?
        public var inputDeviceName: String?
        public var seconds: Double
        /// Set when the JSON was missing beside a WAV; such a file counts as a recording, so an automatic sample does not overwrite it.
        public var recoveredWithoutInfo: Bool? = nil

        public init(source: Source, date: Date, inputDeviceUID: String?, inputDeviceName: String?, seconds: Double) {
            self.source = source
            self.date = date
            self.inputDeviceUID = inputDeviceUID
            self.inputDeviceName = inputDeviceName
            self.seconds = seconds
        }
    }

    public static let shared = VoiceSampleStore()

    public let folder: URL
    private let lock = NSLock()

    public init(folder: URL? = nil) {
        self.folder = folder ?? Self.defaultFolder
    }

    public static var defaultFolder: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Canvas/voice-sample", isDirectory: true)
    }

    private var audioURL: URL { folder.appendingPathComponent("voice-sample.wav") }
    private var infoURL: URL { folder.appendingPathComponent("voice-sample.json") }

    public func info() -> Info? {
        lock.lock(); defer { lock.unlock() }
        return readInfo()
    }

    public func load() -> (samples: [Float], info: Info)? {
        lock.lock(); defer { lock.unlock() }
        guard let info = readInfo(), let audio = PCMWAV.read(audioURL), audio.sampleRate == 16_000,
              audio.samples.count >= VoxLockModels.sampleCount else { return nil }
        return (audio.samples, info)
    }

    /// An automatic sample never replaces a recorded one.
    @discardableResult
    public func save(_ samples: [Float], info: Info) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if info.source == .automatic, readInfo()?.source == .recorded { return false }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PCMWAV.encode(samples, sampleRate: 16_000).write(to: audioURL, options: .atomic)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(info).write(to: infoURL, options: .atomic)
        return true
    }

    public func forget() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: audioURL)
        try? FileManager.default.removeItem(at: infoURL)
    }

    private func readInfo() -> Info? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: infoURL), let info = try? decoder.decode(Info.self, from: data) {
            return info
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: audioURL.path) else { return nil }
        let bytes = (attributes[.size] as? Int) ?? 44
        var info = Info(
            source: .recorded, date: (attributes[.modificationDate] as? Date) ?? Date(),
            inputDeviceUID: nil, inputDeviceName: nil, seconds: Double(max(0, bytes - 44)) / 32_000)
        info.recoveredWithoutInfo = true
        return info
    }
}

public enum PCMWAV {
    public static func encode(_ samples: [Float], sampleRate: Int) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(bytes)
        data.reserveCapacity(data.count + samples.count * 2)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * Float(Int16.max))
            u16(UInt16(bitPattern: v))
        }
        return data
    }

    public static func read(_ url: URL) -> (samples: [Float], sampleRate: Int)? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    public static func decode(_ data: Data) -> (samples: [Float], sampleRate: Int)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: bytes[8..<12], encoding: .ascii) == "WAVE" else { return nil }
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        var at = 12
        var format = 0, channels = 0, rate = 0, bits = 0
        while at + 8 <= bytes.count {
            let id = String(bytes: bytes[at..<(at + 4)], encoding: .ascii) ?? ""
            let size = u32(at + 4)
            let body = at + 8
            if id == "fmt ", body + 16 <= bytes.count {
                format = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
                if format == 0xFFFE, body + 26 <= bytes.count { format = u16(body + 24) }
            } else if id == "data" {
                guard channels > 0, rate > 0 else { return nil }
                let end = min(bytes.count, body + size)
                var samples: [Float] = []
                if format == 1, bits == 16 {
                    let step = 2 * channels
                    var i = body
                    samples.reserveCapacity((end - body) / step)
                    while i + 1 < end {
                        samples.append(Float(Int16(bitPattern: UInt16(u16(i)))) / 32768)
                        i += step
                    }
                } else if format == 3, bits == 32 {
                    let step = 4 * channels
                    var i = body
                    while i + 3 < end {
                        samples.append(Float(bitPattern: UInt32(u32(i))))
                        i += step
                    }
                } else {
                    return nil
                }
                return (samples, rate)
            }
            at = body + size + (size & 1)
        }
        return nil
    }
}
