import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
import Base

/// 1024 px keeps one image near a thousand input tokens; the history repeats it from the prompt cache.
public struct VoiceImage: Sendable, Equatable {
    public static let maxEdge = 1024
    public static let jpegQuality = 0.8

    public let path: String
    public let mediaType: String
    public let base64: String

    public let caption: String

    public init(path: String, mediaType: String, base64: String, caption: String? = nil) {
        self.path = path
        self.mediaType = mediaType
        self.base64 = base64
        self.caption = caption ?? "Pasted image (saved at \(path)):"
    }

    public var dataURL: String { "data:\(mediaType);base64,\(base64)" }

    #if canImport(ImageIO)
    /// Encoded once and kept beside the file, so every later turn sends the same bytes and the prompt cache holds.
    public static func downscaled(fileAt path: String, caption: String? = nil, maxEdge: Int = maxEdge) -> VoiceImage? {
        let jpeg = path + ".voice.jpg"
        guard let data = cache.value(for: path) ?? FileManager.default.contents(atPath: jpeg) ?? { () -> Data? in
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let encoded = jpegData(source, maxEdge: maxEdge) else { return nil }
            try? encoded.write(to: URL(fileURLWithPath: jpeg))
            return encoded
        }() else { return nil }
        cache.store(data, for: path)
        return VoiceImage(path: path, mediaType: "image/jpeg", base64: data.base64EncodedString(), caption: caption)
    }

    private static func jpegData(_ source: CGImageSource, maxEdge: Int) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
    #endif

    /// The images a turn's attachments carry, each under its rendered line.
    public static func images(of attachments: [TurnAttachment]) -> [VoiceImage] {
        #if canImport(ImageIO)
        return attachments.flatMap(\.voiceParts).compactMap { part in
            part.image.flatMap { downscaled(fileAt: $0, caption: part.line) }
        }
        #else
        return []  // downscaling needs ImageIO
        #endif
    }

    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: Data] = [:]
        func value(for path: String) -> Data? {
            lock.lock(); defer { lock.unlock() }
            return entries[path]
        }
        func store(_ data: Data, for path: String) {
            lock.lock(); defer { lock.unlock() }
            if entries.count > 32, entries[path] == nil { entries.removeAll() }
            entries[path] = data
        }
    }
}

public enum VoiceImageModels {
    public static func ids(_ list: String) -> [String] {
        list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func contains(_ list: String, model: String) -> Bool {
        !model.isEmpty && ids(list).contains(model)
    }

    public static func setting(_ list: String, model: String, seesImages: Bool) -> String {
        var models = ids(list).filter { $0 != model }
        if seesImages, !model.isEmpty { models.append(model) }
        return models.joined(separator: ",")
    }
}

extension VoiceImageModels {
    // Bicycle Cloud's voice sees images unless it declares no.
    public static func voiceSeesImages(onBicycleCloud: Bool, bicycleDeclares: Bool?, list: String, model: String) -> Bool {
        onBicycleCloud ? bicycleDeclares != false : contains(list, model: model)
    }
}

/// Read every turn, so a conversation started before the first answer picks it up next turn.
public enum BicycleVoiceCapabilities {
    /// `nil` when the key is missing or malformed, which callers read as yes.
    public static func voiceImages(fromHealth data: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let capabilities = object["capabilities"] as? [String: Any] else { return nil }
        return capabilities["voice_images"] as? Bool
    }

    public static var declaredVoiceImages: Bool? { store.value }

    #if !os(WASI)
    /// Any HTTP answer means reachable; only a transport failure is not.
    @discardableResult
    public static func probe(baseURL: String = FastMode.baseURL,
                             timeout: TimeInterval = 3) async -> (reachable: Bool, voiceImages: Bool?) {
        guard let url = URL(string: baseURL) else {
            store.set(nil)
            return (false, nil)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        do {
            let (data, _) = try await BicycleAuthorization.data(for: request)
            let declared = voiceImages(fromHealth: data)
            store.set(declared)
            return (true, declared)
        } catch {
            store.set(nil)
            return (false, nil)
        }
    }
    #endif

    private static let store = Store()

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var declared: Bool?
        var value: Bool? {
            lock.lock(); defer { lock.unlock() }
            return declared
        }
        func set(_ newValue: Bool?) {
            lock.lock(); defer { lock.unlock() }
            declared = newValue
        }
    }
}
