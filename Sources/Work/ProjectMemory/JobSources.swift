import Base
import Runtime
import KnowledgeBase
import CryptoKit
import Foundation
import PDFKit

// Every source a job cited or fetched is kept in full (plain GET, no model call) and indexed as `source`.
// A failed fetch falls back to the longest tool result for that URL in the job's own session.

public struct FetchedSource: Sendable {
    public let data: Data
    public let mimeType: String?

    public init(data: Data, mimeType: String?) {
        self.data = data
        self.mimeType = mimeType
    }
}

public typealias SourceFetching = @Sendable (URL) async throws -> FetchedSource

/// 20-second limit; stops reading past 5 MB.
public enum LiveSourceFetcher {
    public static let timeout: TimeInterval = 20

    public struct Failure: Error, LocalizedError {
        public let reason: String
        public var errorDescription: String? { reason }
    }

    public static func fetch(_ url: URL) async throws -> FetchedSource {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Mozilla/5.0 (Macintosh) Canvas", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await BicycleAuthorization.bytes(for: request, session: session)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure(reason: "HTTP \(http.statusCode)")
        }
        if response.expectedContentLength > Int64(SourceKeeper.maxBytes) {
            throw Failure(reason: "over 5 MB")
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > SourceKeeper.maxBytes { throw Failure(reason: "over 5 MB") }
        }
        return FetchedSource(data: data, mimeType: response.mimeType)
    }
}

// MARK: - Readable text

/// PDF through PDFKit, HTML with markup, scripts and styles removed, anything else as UTF-8.
public enum SourceText {
    public static func readable(_ data: Data, mimeType: String?, url: URL?) -> (title: String?, text: String)? {
        let mime = (mimeType ?? "").lowercased()
        let ext = url?.pathExtension.lowercased() ?? ""
        if mime.contains("pdf") || ext == "pdf" || data.starts(with: Data("%PDF".utf8)) {
            return pdf(data)
        }
        guard let string = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let head = string.prefix(512).lowercased()
        if mime.contains("html") || ext == "html" || ext == "htm"
            || head.contains("<!doctype html") || head.contains("<html") {
            return html(string)
        }
        return (nil, string.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func pdf(_ data: Data) -> (title: String?, text: String)? {
        guard let document = PDFDocument(data: data), let text = document.string else { return nil }
        let title = document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
        return (title.flatMap { $0.isEmpty ? nil : $0 }, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func html(_ html: String) -> (title: String?, text: String) {
        var text = html
        let title = firstMatch(#"<title[^>]*>(.*?)</title>"#, in: text).map { decodeEntities(collapse($0)) }
        for element in ["head", "script", "style", "noscript", "template", "svg", "nav", "footer"] {
            text = replacing(#"<\#(element)\b[^>]*>.*?</\#(element)\s*>"#, in: text, with: " ")
        }
        text = mathAsLatex(text)
        text = replacing(#"<!--.*?-->"#, in: text, with: " ")
        text = replacing(#"<br\s*/?>"#, in: text, with: "\n")
        text = replacing(#"</(p|div|h[1-6]|li|tr|section|article|blockquote|pre|table|ul|ol|header)\s*>"#,
                         in: text, with: "\n\n")
        text = replacing(#"<[^>]+>"#, in: text, with: " ")
        text = decodeEntities(text)
        let lines = text.components(separatedBy: "\n").map(collapse)
        var paragraphs: [String] = []
        var current: [String] = []
        for line in lines {
            if line.isEmpty {
                if !current.isEmpty { paragraphs.append(current.joined(separator: " ")); current = [] }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { paragraphs.append(current.joined(separator: " ")) }
        return (title.flatMap { $0.isEmpty ? nil : $0 }, paragraphs.joined(separator: "\n\n"))
    }

    /// Equations are rendered, not read. Each MathML `<math>` becomes its LaTeX once
    /// (`$$…$$` for display, `$…$` inline); one with neither TeX annotation nor `alttext` keeps its letters.
    static func mathAsLatex(_ html: String) -> String {
        guard html.range(of: "<math", options: .caseInsensitive) != nil,
              let regex = try? NSRegularExpression(pattern: #"<math\b([^>]*)>(.*?)</math\s*>"#,
                                                   options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return html }
        var out = ""
        var last = html.startIndex
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let whole = Range(match.range, in: html), let attrs = Range(match.range(at: 1), in: html),
                  let inner = Range(match.range(at: 2), in: html) else { continue }
            let attributes = String(html[attrs])
            let tex = firstMatch(#"<annotation\b[^>]*encoding\s*=\s*"application/x-tex"[^>]*>(.*?)</annotation>"#,
                                 in: String(html[inner]))
                ?? firstMatch(#"\balttext\s*=\s*"([^"]*)""#, in: attributes)
            out += html[last..<whole.lowerBound]
            last = whole.upperBound
            guard let tex = tex.map(collapse), !tex.isEmpty else {
                out += html[whole]
                continue
            }
            let block = attributes.range(of: #"display\s*=\s*"block""#, options: [.regularExpression, .caseInsensitive]) != nil
            out += block ? "\n\n$$" + tex + "$$\n\n" : " $" + tex + "$ "
        }
        out += html[last...]
        return out
    }

    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\u{00A0}" || $0 == "\n" })
            .joined(separator: " ")
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func replacing(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                              withTemplate: template)
    }

    static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "mdash": "\u{2014}",
        "ndash": "\u{2013}", "hellip": "\u{2026}", "rsquo": "\u{2019}", "lsquo": "\u{2018}",
        "rdquo": "\u{201D}", "ldquo": "\u{201C}", "copy": "\u{00A9}", "middot": "\u{00B7}",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&"),
              let regex = try? NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"#) else { return text }
        var out = ""
        var last = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let body = Range(match.range(at: 1), in: text) else { continue }
            out += text[last..<whole.lowerBound]
            let name = String(text[body])
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
            } else {
                replacement = namedEntities[name.lowercased()]
            }
            out += replacement ?? String(text[whole])
            last = whole.upperBound
        }
        out += text[last...]
        return out
    }
}

// MARK: - Tool calls in a session

public struct TrajectoryToolCall: Sendable, Equatable {
    public let name: String
    public let input: String
    public let url: String?
    public let result: String
}

public enum TrajectoryToolCalls {
    /// Each call paired with its result by `tool_use_id`.
    public static func parse(jsonl: String) -> [TrajectoryToolCall] {
        var order: [String] = []
        var uses: [String: (name: String, input: String, url: String?)] = [:]
        var results: [String: String] = [:]
        for line in jsonl.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let message = object["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { continue }
            for block in blocks {
                switch block["type"] as? String {
                case "tool_use":
                    guard let id = block["id"] as? String else { continue }
                    let input = block["input"] as? [String: Any] ?? [:]
                    let json = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]))
                        .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    if uses[id] == nil { order.append(id) }
                    uses[id] = (block["name"] as? String ?? "unknown", json, input["url"] as? String)
                case "tool_result":
                    guard let id = block["tool_use_id"] as? String else { continue }
                    if let text = block["content"] as? String {
                        results[id] = text
                    } else if let parts = block["content"] as? [[String: Any]] {
                        results[id] = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    }
                default:
                    continue
                }
            }
        }
        return order.compactMap { id in
            uses[id].map { TrajectoryToolCall(name: $0.name, input: $0.input, url: $0.url, result: results[id] ?? "") }
        }
    }
}

// MARK: - What to keep

public enum JobSourceReference: Sendable, Hashable {
    case url(String)
    case file(String)

    public var key: String {
        switch self {
        case let .url(url): url
        case let .file(path): path
        }
    }
}

public enum JobSources {
    /// Files inside the project are left to the project's own index.
    public static func references(memories: [BoardMemory], citations: [String], toolCalls: [TrajectoryToolCall],
                                  projectPath: String?) -> [JobSourceReference] {
        var out: [JobSourceReference] = []
        var seen = Set<JobSourceReference>()
        func add(_ reference: JobSourceReference) {
            if seen.insert(reference).inserted { out.append(reference) }
        }
        func addPath(_ path: String) {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            guard !isInside(standardized, projectPath: projectPath) else { return }
            add(.file(standardized))
        }
        for memory in memories {
            let source = memory.source.trimmingCharacters(in: .whitespacesAndNewlines)
            if isWebURL(source) { add(.url(source)) } else if source.hasPrefix("/") { addPath(source) }
        }
        for citation in citations {
            let urls = self.urls(in: citation)
            urls.forEach { add(.url($0)) }
            let trimmed = citation.trimmingCharacters(in: .whitespaces)
            if urls.isEmpty, trimmed.hasPrefix("/") {
                let path = String(trimmed.prefix { $0 != ":" && !$0.isWhitespace })
                if FileManager.default.fileExists(atPath: path) { addPath(path) }
            }
        }
        for call in toolCalls where call.name == "WebFetch" {
            if let url = call.url, isWebURL(url) { add(.url(url)) }
        }
        return out
    }

    public static func urls(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"'`\)\]\}]+"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }.map { url in
            var url = url
            while let last = url.last, ".,;:!?".contains(last) { url.removeLast() }
            return url
        }.filter(isWebURL)
    }

    static func isWebURL(_ text: String) -> Bool {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    static func isInside(_ path: String, projectPath: String?) -> Bool {
        guard let projectPath, !projectPath.isEmpty else { return false }
        let root = URL(fileURLWithPath: projectPath).standardizedFileURL.path
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

// MARK: - Keeping

/// A source already saved for the board is not fetched again.
public struct SourceKeeper: Sendable {
    public static let maxBytes = 5 * 1_024 * 1_024
    /// A thinner fetched page is script-only when the session holds a longer result; the session's text is kept.
    static let thinPage = 200

    public let directory: URL
    public let index: BoardRetrievalIndex?
    public let fetch: SourceFetching
    public let clock: @Sendable () -> Date
    public let trace: @Sendable (String) -> Void

    public init(directory: URL, index: BoardRetrievalIndex?, fetch: @escaping SourceFetching,
                clock: @escaping @Sendable () -> Date = Date.init,
                trace: @escaping @Sendable (String) -> Void = { _ in }) {
        self.directory = directory
        self.index = index
        self.fetch = fetch
        self.clock = clock
        self.trace = trace
    }

    public static func fileName(for reference: String) -> String {
        SHA256.hash(data: Data(reference.utf8)).map { String(format: "%02x", $0) }.joined() + ".md"
    }

    public func file(boardID: UUID, reference: String) -> URL {
        directory.appendingPathComponent(boardID.uuidString, isDirectory: true)
            .appendingPathComponent("sources", isDirectory: true)
            .appendingPathComponent(Self.fileName(for: reference))
    }

    /// Returns how many were saved or re-indexed.
    @discardableResult
    public func keep(boardID: UUID, references: [JobSourceReference], toolCalls: [TrajectoryToolCall]) async -> Int {
        var kept = 0
        for reference in references {
            let file = file(boardID: boardID, reference: reference.key)
            if let existing = try? String(contentsOf: file, encoding: .utf8) {
                index?.upsert(source(boardID: boardID, reference: reference, markdown: existing, file: file))
                kept += 1
                continue
            }
            let markdown: String?
            switch reference {
            case let .url(url): markdown = await page(url, toolCalls: toolCalls)
            case let .file(path): markdown = localFile(path)
            }
            guard let markdown else { continue }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try markdown.write(to: file, atomically: true, encoding: .utf8)
            } catch {
                trace("[canvas memory] source \(reference.key) not saved: \(error.localizedDescription)")
                continue
            }
            index?.upsert(source(boardID: boardID, reference: reference, markdown: markdown, file: file))
            kept += 1
        }
        return kept
    }

    func source(boardID: UUID, reference: JobSourceReference, markdown: String, file: URL) -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: boardID, sourceID: "source:\(reference.key)", kind: .source,
                             provenance: reference.key, title: Self.title(of: markdown) ?? reference.key,
                             text: markdown, recordedAt: clock())
    }

    static func title(of markdown: String) -> String? {
        guard let first = markdown.split(separator: "\n", maxSplits: 1).first, first.hasPrefix("# ") else { return nil }
        let title = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    private func page(_ address: String, toolCalls: [TrajectoryToolCall]) async -> String? {
        let fromSession = toolCalls.filter { $0.input.contains(address) || $0.url == address }
            .map(\.result).max { $0.count < $1.count }
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        var failure: String
        if let url = URL(string: address) {
            do {
                let fetched = try await fetch(url)
                if fetched.data.count > Self.maxBytes {
                    failure = "over 5 MB"
                } else if let readable = SourceText.readable(fetched.data, mimeType: fetched.mimeType, url: url),
                          !readable.text.isEmpty {
                    if readable.text.count < Self.thinPage, let session = fromSession, session.count > readable.text.count {
                        failure = "the page had almost no readable text"
                    } else {
                        return Self.markdown(title: readable.title ?? Self.fallbackTitle(address),
                                             header: ["URL: \(address)", "Fetched: \(timestamp())"],
                                             text: readable.text)
                    }
                } else {
                    failure = "no readable text"
                }
            } catch {
                failure = error.localizedDescription
            }
        } else {
            failure = "not a valid URL"
        }
        guard let session = fromSession else {
            trace("[canvas memory] source \(address) not kept: \(failure), and the session holds no text for it")
            return nil
        }
        return Self.markdown(title: Self.fallbackTitle(address), header: [
            "URL: \(address)",
            "Fetched: \(timestamp())",
            "Not fetched (\(failure)). The text below is the longest tool result for this URL in the job's session.",
        ], text: session)
    }

    private func localFile(_ path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= Self.maxBytes,
              let data = try? Data(contentsOf: url),
              let readable = SourceText.readable(data, mimeType: nil, url: url), !readable.text.isEmpty else {
            trace("[canvas memory] source \(path) not kept: unreadable, missing or over 5 MB")
            return nil
        }
        return Self.markdown(title: readable.title ?? url.lastPathComponent,
                             header: ["File: \(path)", "Read: \(timestamp())"], text: readable.text)
    }

    static func markdown(title: String, header: [String], text: String) -> String {
        (["# \(title)", ""] + header + ["", "---", "", text.trimmingCharacters(in: .whitespacesAndNewlines)])
            .joined(separator: "\n") + "\n"
    }

    static func fallbackTitle(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host else { return address }
        let last = url.lastPathComponent
        return last.isEmpty || last == "/" ? host : "\(host) — \(last)"
    }

    private func timestamp() -> String {
        ISO8601DateFormatter().string(from: clock())
    }
}
