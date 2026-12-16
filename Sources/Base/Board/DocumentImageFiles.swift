#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Image blocks hold the path of a Canvas-owned copy (`![](path)`), so the brief works after the original moves.
public enum DocumentImageFiles {
    /// Pixels.
    public static let previewMaxEdge: Double = 1024
    public static let previewJPEGQuality = 0.8

    /// ~/Library/Application Support/Canvas/images
    public static var defaultRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Canvas/images", isDirectory: true)
    }

    /// The one folder a board's images live in (pasted, laser, island); agents may read it.
    public static func boardFolder(_ boardID: UUID, root: URL = DocumentImageFiles.defaultRoot) -> URL {
        root.appendingPathComponent(boardID.uuidString, isDirectory: true)
    }

    /// Writes `<root>/<board>/<island>-<8 hex>.<ext>` plus a `.preview.jpg`; a new file per save. Decodes the image: call off main.
    public static func save(_ data: Data, mediaType: String, islandID: SurfaceID, boardID: UUID,
                            root: URL = DocumentImageFiles.defaultRoot) throws -> URL {
        let directory = boardFolder(boardID, root: root)
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let file = directory.appendingPathComponent("\(islandID)-\(suffix).\(fileExtension(for: mediaType))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomicWhereSupported)
        writePreview(for: file)
        return file
    }

    public static func previewURL(for image: URL) -> URL {
        image.deletingPathExtension().appendingPathExtension("preview.jpg")
    }

    /// `nil` when not an image. Off the main actor.
    @discardableResult
    public static func writePreview(for image: URL) -> Data? {
        guard let jpeg = previewJPEG(fileAt: image) else { return nil }
        try? jpeg.write(to: previewURL(for: image), options: .atomicWhereSupported)
        return jpeg
    }

    /// Reads the sidecar bytes with no decode; `nil` when there is none.
    public static func storedPreviewDataURL(for image: URL) -> String? {
        guard let jpeg = try? Data(contentsOf: previewURL(for: image)), !jpeg.isEmpty else { return nil }
        return dataURL(jpeg: jpeg)
    }

    public static func dataURL(jpeg: Data) -> String {
        "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }

    /// Never enlarges. Decodes the image: call off the main actor.
    public static func previewDataURL(fileAt url: URL, maxEdge: Double = 1024) -> String? {
        previewJPEG(fileAt: url, maxEdge: maxEdge).map { dataURL(jpeg: $0) }
    }

    public static func previewJPEG(fileAt url: URL, maxEdge: Double = 1024) -> Data? {
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxEdge),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: previewJPEGQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
        #else
        // No image decoder on WASI.
        return nil
        #endif
    }

    /// Paths may hold spaces ("Application Support"), so a path runs to the closing parenthesis. `![](<path>)` is read too.
    public static func imagePaths(in markdown: String) -> [String] {
        markdown.matches(of: imagePattern).compactMap { match in
            guard let raw = match.output.1 ?? match.output.2 else { return nil }
            let path = raw.trimmingCharacters(in: .whitespaces)
            return path.hasPrefix("/") ? path : nil
        }
    }

    nonisolated(unsafe) private static let imagePattern = /!\[[^\]\n]*\]\([ \t]*(?:<([^>\n]+)>|([^\n]+))[ \t]*\)/

    private static func fileExtension(for mediaType: String) -> String {
        switch mediaType.lowercased() {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/tiff": return "tiff"
        default:
            #if canImport(UniformTypeIdentifiers)
            return UTType(mimeType: mediaType)?.preferredFilenameExtension ?? "png"
            #else
            return "png"
            #endif
        }
    }
}
