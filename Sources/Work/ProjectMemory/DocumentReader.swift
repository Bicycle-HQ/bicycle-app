import Base
import Foundation
import PDFKit

/// Blocking or async work: call it off the main actor.
public enum DocumentReader {
    public struct Read: Sendable {
        public var title: String?
        public var text: String
        /// Kept so `DocumentFigures.article` reads the figures without a second fetch.
        public var url: URL? = nil
        public var html: String? = nil
        public var pdfData: Data? = nil
    }

    public static let maxPDFBytes = 200 * 1024 * 1024
    public static let maxPDFPages = 2_000

    /// Reads inside the file's security scope; a file over `maxPDFBytes` is not read.
    public static func pdf(at url: URL) -> Read? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxPDFBytes else {
            Trace.line("document: pdf too large file=\(url.lastPathComponent) bytes=\(size)")
            return nil
        }
        guard let document = PDFDocument(url: url) else { return nil }
        let text = pages(of: document)
        guard !text.isEmpty else { return nil }
        let title = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        return Read(title: title ?? url.deletingPathExtension().lastPathComponent, text: text)
    }

    static func pages(of document: PDFDocument) -> String {
        var text = ""
        for index in 0..<min(document.pageCount, maxPDFPages) {
            guard let page = document.page(at: index)?.string else { continue }
            text += page + "\n\n"
            if text.count >= DocumentSource.keptLimit { break }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static var minArticleCharacters: Int { DocumentText.minArticleCharacters }
    static var appHosts: [String] { DocumentText.appHosts }
    static func mainElement(of html: String) -> String? { DocumentText.mainElement(of: html) }
    public static func kept(_ text: String) -> String { DocumentText.kept(text) }
    public static func passOne(title: String?, text: String) -> String { DocumentText.passOne(title: title, text: text) }
    static func isHeading(_ line: String) -> Bool { DocumentText.isHeading(line) }

    /// `nil` for anything that is not a document (an app's page, a video, a landing page).
    public static func article(at url: URL, fetch: SourceFetching = LiveSourceFetcher.fetch) async -> Read? {
        let host = (url.host ?? "").lowercased()
        if appHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return nil }
        let arxiv = host == "arxiv.org" || host.hasSuffix(".arxiv.org")
        // An arXiv abstract page: the paper is its PDF.
        var target = url
        if arxiv, url.path.hasPrefix("/abs/") {
            target = URL(string: "https://arxiv.org/pdf/" + url.path.dropFirst("/abs/".count)) ?? url
        }
        guard let fetched = try? await fetch(target) else { return nil }
        let mime = (fetched.mimeType ?? "").lowercased()
        let isPDF = mime.contains("pdf") || target.pathExtension.lowercased() == "pdf"
            || fetched.data.starts(with: Data("%PDF".utf8))
        if isPDF {
            guard let document = PDFDocument(data: fetched.data) else { return nil }
            let text = pages(of: document)
            guard !text.isEmpty else { return nil }
            let title = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)
                .flatMap { $0.isEmpty ? nil : $0 }
            return Read(title: title, text: text, url: target, pdfData: fetched.data)
        }
        guard let html = String(data: fetched.data, encoding: .utf8) ?? String(data: fetched.data, encoding: .isoLatin1),
              mime.contains("html") || html.prefix(512).lowercased().contains("<html") else { return nil }
        let title = SourceText.html(html).title
        if let main = mainElement(of: html) {
            let body = SourceText.html(main).text
            if body.count >= minArticleCharacters { return Read(title: title, text: body, url: target, html: html) }
        }
        // An arXiv page with no article element is still the paper's page.
        guard arxiv else { return nil }
        let body = SourceText.html(html).text
        return body.isEmpty ? nil : Read(title: title, text: body, url: target, html: html)
    }

    public static func save(_ text: String, id: String, boardID: UUID) -> URL? {
        guard let directory = DocumentSourceStore.shared.folder(board: boardID) else { return nil }
        let file = directory.appendingPathComponent("\(id).txt")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
            return file
        } catch {
            return nil
        }
    }


}
