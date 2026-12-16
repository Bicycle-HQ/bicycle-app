import Base
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Saves a source's figures with their captions so the model sees them, not only captions.
/// PDFKit gives no figure boxes, so a PDF figure is the page region above its "Figure N" caption. Blocking or async.
public enum DocumentFigures {

    public static let maxFigures = 12
    /// An image smaller than this on either side is an icon or a glyph.
    public static let minPixels = 200
    /// The long side of a saved PNG.
    public static let maxEdge = 1024
    static let maxFetches = 20

    public struct Found: Sendable {
        public var number: Int?
        public var caption: String
        public var location: String
        public var png: Data
        public var width: Int
        public var height: Int
    }

    // MARK: Saving

    /// Empties `folder` first.
    public static func save(_ found: [Found], in folder: URL) -> [DocumentFigure] {
        guard !found.isEmpty else { return [] }
        let manager = FileManager.default
        try? manager.removeItem(at: folder)
        do { try manager.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return [] }
        var saved: [DocumentFigure] = []
        var unnumbered = 0
        for (index, figure) in found.enumerated() {
            let name = figure.number.map { "figure-\($0).png" } ?? "figure-x\(index + 1).png"
            let file = folder.appendingPathComponent(name)
            guard (try? figure.png.write(to: file, options: .atomic)) != nil else { continue }
            let label: String
            if let number = figure.number {
                label = "Figure \(number)"
            } else {
                unnumbered += 1
                label = "Figure (unnumbered \(unnumbered))"
            }
            saved.append(DocumentFigure(number: figure.number, label: label, caption: figure.caption,
                                        location: figure.location, path: file.path, width: figure.width,
                                        height: figure.height))
        }
        return saved
    }

    // MARK: Links

    /// An arXiv paper tries its HTML version first and falls back to its PDF.
    public static func article(at url: URL, read: DocumentReader.Read,
                               fetch: @escaping SourceFetching = LiveSourceFetcher.fetch) async -> (found: [Found], via: String) {
        if let id = arxivID(url), let html = URL(string: "https://arxiv.org/html/" + id),
           let page = try? await fetch(html),
           let text = String(data: page.data, encoding: .utf8),
           text.range(of: "<figure", options: .caseInsensitive) != nil {
            let found = await self.html(text, base: html, fetch: fetch)
            if !found.isEmpty { return (found, "html") }
        }
        if let page = read.html, let base = read.url {
            let found = await self.html(page, base: base, fetch: fetch)
            if !found.isEmpty { return (found, "html") }
        }
        if let data = read.pdfData, let document = PDFDocument(data: data) {
            return (pdf(document), "pdf")
        }
        return ([], "none")
    }

    /// The paper id of an arXiv `abs`, `pdf` or `html` link ("2401.12345v2").
    public static func arxivID(_ url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        guard host == "arxiv.org" || host.hasSuffix(".arxiv.org") else { return nil }
        for prefix in ["/abs/", "/pdf/", "/html/"] where url.path.hasPrefix(prefix) {
            var id = String(url.path.dropFirst(prefix.count))
            while id.hasSuffix("/") { id.removeLast() }
            if id.lowercased().hasSuffix(".pdf") { id.removeLast(4) }
            return id.isEmpty ? nil : id
        }
        return nil
    }

    // MARK: HTML

    /// A sub-figure's own caption ("(a) …") is not a figure.
    public static func html(_ html: String, base: URL, fetch: @escaping SourceFetching) async -> [Found] {
        let ns = html as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let baseURL = baseHref(html, page: base)
        guard let captionRegex = try? NSRegularExpression(pattern: #"<figcaption\b[^>]*>(.*?)</figcaption\s*>"#,
                                                          options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let figureTags = try? NSRegularExpression(pattern: #"<(/?)figure\b[^>]*>"#, options: [.caseInsensitive]),
              let imgRegex = try? NSRegularExpression(pattern: #"<img\b[^>]*?\bsrc\s*=\s*["']([^"']+)["'][^>]*>"#,
                                                      options: [.caseInsensitive]),
              let headingRegex = try? NSRegularExpression(pattern: #"<h([1-4])\b[^>]*>(.*?)</h\1\s*>"#,
                                                          options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return [] }
        let tags = figureTags.matches(in: html, range: whole)
        let headings = headingRegex.matches(in: html, range: whole)

        struct Candidate { var number: Int?; var caption: String; var location: String; var src: URL }
        var candidates: [Candidate] = []
        var seenNumbers = Set<Int>()
        for match in captionRegex.matches(in: html, range: whole) {
            let caption = plain(ns.substring(with: match.range(at: 1)))
            guard !caption.isEmpty, !isSubfigureCaption(caption) else { continue }
            let number = figureNumber(caption)
            if let number, seenNumbers.contains(number) { continue }
            // Walk back over the figure tags before the caption, skipping closed nested ones.
            var depth = 0
            var opener: Int?
            for tag in tags.reversed() where tag.range.location < match.range.location {
                let closing = ns.substring(with: tag.range(at: 1)) == "/"
                if closing { depth += 1 } else if depth > 0 { depth -= 1 } else { opener = tag.range.location; break }
            }
            guard let opener else { continue }
            let body = NSRange(location: opener, length: match.range.location - opener)
            guard let img = imgRegex.firstMatch(in: html, range: body),
                  let src = resolve(ns.substring(with: img.range(at: 1)),
                                    base: arxivImageBase(ns.substring(with: img.range(at: 1)), page: base,
                                                         base: baseURL)) else { continue }
            let heading = headings.last { $0.range.location < opener }
                .map { plain(ns.substring(with: $0.range(at: 2))) } ?? ""
            if let number { seenNumbers.insert(number) }
            candidates.append(Candidate(number: number, caption: caption,
                                        location: heading.isEmpty ? "" : "section " + heading, src: src))
            if candidates.count >= maxFetches { break }
        }
        guard !candidates.isEmpty else { return [] }
        let images = await withTaskGroup(of: (Int, (Data, Int, Int)?).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    let data: Data?
                    if candidate.src.scheme == "data" {
                        data = dataURI(candidate.src.absoluteString)
                    } else {
                        data = try? await fetch(candidate.src).data
                    }
                    return (index, data.flatMap { pngScaled(imageData: $0) })
                }
            }
            var all: [Int: (Data, Int, Int)] = [:]
            for await (index, image) in group { if let image { all[index] = image } }
            return all
        }
        var found: [Found] = []
        for (index, candidate) in candidates.enumerated() {
            guard let (png, width, height) = images[index] else { continue }
            found.append(Found(number: candidate.number, caption: candidate.caption, location: candidate.location,
                               png: png, width: width, height: height))
            if found.count >= maxFigures { break }
        }
        return found
    }

    /// An arXiv HTML page with no trailing slash resolves its images under its own path.
    static func baseHref(_ html: String, page: URL) -> URL {
        if let regex = try? NSRegularExpression(pattern: #"<base\b[^>]*\bhref\s*=\s*["']([^"']+)["']"#,
                                                options: [.caseInsensitive]),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html),
           let base = URL(string: String(html[range]), relativeTo: page)?.absoluteURL {
            return base
        }
        if arxivID(page) != nil, page.path.hasPrefix("/html/"), !page.path.hasSuffix("/") {
            return page.appendingPathComponent("", isDirectory: true)
        }
        return page
    }

    /// arXiv names images under the versioned id (`1706.03762v7/Figures/x.png`), which resolves under `/html/`;
    /// the slashed page base gives a 404. Any other relative src keeps `base`.
    static func arxivImageBase(_ src: String, page: URL, base: URL) -> URL {
        guard let id = arxivID(page), page.path.hasPrefix("/html/"), base.host == page.host,
              let html = URL(string: "/html/", relativeTo: page)?.absoluteURL else { return base }
        let paper = id.replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression)
        let src = SourceText.decodeEntities(src).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.hasPrefix("/"), !src.contains("://"), !paper.isEmpty,
              let first = src.split(separator: "/").first, first.hasPrefix(paper) else { return base }
        return html
    }

    static func resolve(_ src: String, base: URL) -> URL? {
        let src = SourceText.decodeEntities(src).trimmingCharacters(in: .whitespacesAndNewlines)
        if src.hasPrefix("data:") { return URL(string: src) }
        guard let url = URL(string: src, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    static func dataURI(_ uri: String) -> Data? {
        guard let comma = uri.firstIndex(of: ","), uri[..<comma].contains(";base64") else { return nil }
        return Data(base64Encoded: String(uri[uri.index(after: comma)...]))
    }

    static func plain(_ fragment: String) -> String {
        SourceText.html(fragment).text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func isSubfigureCaption(_ caption: String) -> Bool {
        caption.range(of: #"^\(?[a-z]\)"#, options: .regularExpression) != nil
    }

    static func figureNumber(_ caption: String) -> Int? {
        guard let range = caption.range(of: #"^(Figure|Fig\.?)\s*\d+"#, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        return Int(caption[range].filter(\.isNumber))
    }

    /// `nil` when it is not an image or is under `minPixels`.
    static func pngScaled(imageData: Data) -> (Data, Int, Int)? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width >= minPixels, height >= minPixels else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxEdge, max(width, height)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let png = png(image) else { return nil }
        return (png, image.width, image.height)
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: PDF

    /// Reads inside the file's security scope.
    public static func pdf(at url: URL) -> [Found] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let document = PDFDocument(url: url) else { return [] }
        return pdf(document)
    }

    /// The first caption of each number is kept. A region under `minRegionShare` means the figure sits below
    /// its caption, so the whole page is rendered.
    public static func pdf(_ document: PDFDocument) -> [Found] {
        // ICU needs `\u00A0` in the pattern; `\u{00A0}` never compiled, so every PDF gave no figures.
        guard let caption = try? NSRegularExpression(
            pattern: #"^[ \t]*(Figure|Fig\.)[ \t\u00A0]*(\d+)[ \t]*[:.|]"#, options: [.anchorsMatchLines]) else { return [] }
        var found: [Found] = []
        var seen = Set<Int>()
        pages: for index in 0..<min(document.pageCount, DocumentReader.maxPDFPages) {
            guard let page = document.page(at: index), let text = page.string, !text.isEmpty else { continue }
            let ns = text as NSString
            let media = page.bounds(for: .mediaBox)
            var above: CGFloat = media.maxY
            // Captions top to bottom in reading order; PDF space runs bottom up.
            let matches = caption.matches(in: text, range: NSRange(location: 0, length: ns.length))
            var captions: [(number: Int, text: String, bounds: CGRect)] = []
            for match in matches {
                guard let number = Int(ns.substring(with: match.range(at: 2))), !seen.contains(number) else { continue }
                let end = captionEnd(ns, from: match.range.location)
                let range = NSRange(location: match.range.location, length: end - match.range.location)
                // The caption's first line places it: a longer selection can
                // run into the next column and stretch the box.
                let lineEnd = ns.range(of: "\n", options: [], range: range)
                let firstLine = lineEnd.location == NSNotFound ? range
                    : NSRange(location: range.location, length: lineEnd.location - range.location)
                guard let bounds = page.selection(for: firstLine)?.bounds(for: page), !bounds.isEmpty else { continue }
                captions.append((number, captionText(ns.substring(with: range)), bounds))
                seen.insert(number)
            }
            for item in captions.sorted(by: { $0.bounds.maxY > $1.bounds.maxY }) {
                let top = min(above, media.maxY)
                // The region keeps the caption's first line, so the picture
                // reads with its label.
                var region = CGRect(x: media.minX, y: item.bounds.minY - 4, width: media.width,
                                    height: top - (item.bounds.minY - 4))
                if region.height < media.height * minRegionShare { region = media }
                above = item.bounds.minY
                guard let (png, width, height) = render(page, region: region) else { continue }
                found.append(Found(number: item.number, caption: item.text,
                                   location: "page \(index + 1)", png: png, width: width, height: height))
                if found.count >= maxFigures { break pages }
            }
        }
        return found.sorted { ($0.number ?? .max) < ($1.number ?? .max) }
    }

    static let minRegionShare: CGFloat = 0.15
    static let captionLimit = 600

    /// A blank line, or `captionLimit` characters.
    static func captionEnd(_ text: NSString, from start: Int) -> Int {
        let limit = min(text.length, start + captionLimit)
        let blank = text.range(of: "\n\n", options: [], range: NSRange(location: start, length: limit - start))
        return blank.location == NSNotFound ? limit : blank.location
    }

    /// Ends at the last full stop when the cut ran into the body text.
    static func captionText(_ raw: String) -> String {
        var text = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if text.count >= captionLimit - 20, let stop = text.range(of: ". ", options: .backwards),
           text.distance(from: text.startIndex, to: stop.lowerBound) > 40 {
            text = String(text[...stop.lowerBound])
        }
        return text
    }

    static func render(_ page: PDFPage, region: CGRect) -> (Data, Int, Int)? {
        guard region.width > 0, region.height > 0 else { return nil }
        let scale = min(CGFloat(maxEdge) / max(region.width, region.height), 4)
        let width = Int((region.width * scale).rounded())
        let height = Int((region.height * scale).rounded())
        guard width >= minPixels, height >= minPixels,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -region.minX, y: -region.minY)
        page.draw(with: .mediaBox, to: context)
        guard let image = context.makeImage(), let png = png(image) else { return nil }
        return (png, width, height)
    }
}
