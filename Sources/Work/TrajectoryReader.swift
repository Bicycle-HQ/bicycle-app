import Base
import Runtime
import KnowledgeBase
import Foundation

/// Why `TrajectoryReader.read(window:)` produced no text; a card states each case differently.
public enum TrajectoryError: Error, Equatable, LocalizedError {
    case unreadable(path: String, detail: String)

    /// Nothing survived flattening: a quiet turn, not a broken one.
    case empty(path: String)

    /// The file is shorter than `endOffset` or its root record changed; digesting it would describe another turn.
    case sourceWindowLost(path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let path, let detail):
            return "Could not read the transcript at \(path): \(detail)"
        case .empty(let path):
            return "This turn's transcript window in \(path) had nothing to extract — every record in range was meta, or empty once system-reminder text and thinking blocks were removed."
        case .sourceWindowLost(let path, let detail):
            return "The recorded transcript window in \(path) is no longer valid: \(detail)"
        }
    }
}

public enum TrajectoryReader {

    /// Hard memory and cost bound, not a tuning knob.
    static let windowBytes: UInt64 = 1 << 20

    /// Validation needs only the root record's first line.
    static let probeBytes: UInt64 = 64 * 1024

    /// Total read per call is bounded by `probeCeiling + windowBytes`.
    static let probeCeiling: UInt64 = 1 << 20

    /// Keeps the end, where the most recent activity is.
    static let characterCap = 60_000

    static let toolInputCap = 400

    static let toolResultCap = 600

    /// `archivist` writes a detailed job record, so it reads far more than `standard`.
    public struct Limits: Sendable, Equatable {
        public var toolInput: Int
        public var toolResult: Int
        public var characters: Int

        public init(toolInput: Int, toolResult: Int, characters: Int) {
            self.toolInput = toolInput
            self.toolResult = toolResult
            self.characters = characters
        }

        public static let standard = Limits(toolInput: toolInputCap, toolResult: toolResultCap,
                                            characters: characterCap)
        public static let archivist = Limits(toolInput: 2_000, toolResult: 4_000, characters: 200_000)
    }

    private static let instrumentationLock = NSLock()

    /// Total bytes read by the last `read(window:)`, probe included, so tests can check the bound.
    /// Written only under `instrumentationLock` through `recordReadByteCount(_:)`.
    nonisolated(unsafe) public private(set) static var lastReadByteCount: Int = 0

    private static func resetReadByteCount() {
        instrumentationLock.lock()
        lastReadByteCount = 0
        instrumentationLock.unlock()
    }

    private static func recordReadByteCount(_ count: Int) {
        instrumentationLock.lock()
        lastReadByteCount += count
        instrumentationLock.unlock()
    }

    /// Only a `user` record with a different promptId counts; assistant records carry no promptId.
    private static func isForeignTurnRoot(_ object: [String: Any], uuid: String,
                                          rootUUID: String, promptID: String?) -> Bool {
        guard let promptID, !promptID.isEmpty else { return false }
        guard uuid != rootUUID else { return false }
        guard let type = object["type"] as? String, type == "user" else { return false }
        guard let theirs = object["promptId"] as? String, !theirs.isEmpty else { return false }
        return theirs != promptID
    }

    private static let newline: UInt8 = 0x0A

    /// Reads only the turn `window` names; throws `.sourceWindowLost` when the file was truncated or rewritten.
    public static func read(window: TurnWindow, limits: Limits = .standard) throws -> String {
        let path = window.transcriptPath

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        } catch {
            throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
        }
        defer { try? handle.close() }

        let size: UInt64
        do {
            size = try handle.seekToEnd()
        } catch {
            throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
        }

        guard size >= window.endOffset else {
            throw TrajectoryError.sourceWindowLost(
                path: path,
                detail: "the transcript is now \(size) bytes, shorter than the recorded end offset \(window.endOffset) — it was likely truncated, compacted or rotated")
        }

        guard window.endOffset > window.startOffset else {
            // The Stop event was stamped before the root record was flushed.
            throw TrajectoryError.empty(path: path)
        }

        let span = window.endOffset - window.startOffset
        resetReadByteCount()

        do {
            try handle.seek(toOffset: window.startOffset)
        } catch {
            throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
        }
        var probe: Data
        do {
            probe = try handle.read(upToCount: Int(min(span, probeBytes))) ?? Data()
        } catch {
            throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
        }
        recordReadByteCount(probe.count)

        // Extend the probe forward; re-reading the prefix would break the read bound.
        while probe.firstIndex(of: newline) == nil && UInt64(probe.count) < min(span, probeCeiling) {
            let want = Int(min(span, probeCeiling) - UInt64(probe.count))
            let more: Data
            do {
                more = try handle.read(upToCount: want) ?? Data()
            } catch {
                throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
            }
            if more.isEmpty { break }
            recordReadByteCount(more.count)
            probe.append(more)
        }

        guard let rootLine = firstLine(of: probe), isRootRecord(rootLine, uuid: window.rootUUID) else {
            throw TrajectoryError.sourceWindowLost(
                path: path,
                detail: "the record at offset \(window.startOffset) is no longer this turn's root — the transcript was rewritten")
        }

        let headTruncated = span > windowBytes
        let readStart = headTruncated ? window.endOffset - windowBytes : window.startOffset
        let toRead = headTruncated ? windowBytes : span

        var raw: Data
        if !headTruncated && UInt64(probe.count) >= span {
            // The probe already holds the whole span; do not read it twice.
            raw = probe.prefix(Int(span))
        } else {
            do {
                try handle.seek(toOffset: readStart)
            } catch {
                throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
            }
            do {
                raw = try handle.read(upToCount: Int(toRead)) ?? Data()
            } catch {
                throw TrajectoryError.unreadable(path: path, detail: error.localizedDescription)
            }
            recordReadByteCount(raw.count)
        }

        if headTruncated {
            // readStart landed mid-line; drop the partial line.
            if let nl = raw.firstIndex(of: newline) {
                raw = raw[raw.index(after: nl)...]
            } else {
                raw = Data()
            }
        }

        guard !raw.isEmpty else {
            throw TrajectoryError.empty(path: path)
        }

        let jsonl = String(decoding: raw, as: UTF8.self)
        let flattened = flatten(jsonl: jsonl, rootUUID: window.rootUUID, headTruncated: headTruncated,
                                promptID: window.promptID, limits: limits)

        guard !flattened.isEmpty else {
            throw TrajectoryError.empty(path: path)
        }

        return flattened
    }

    private static func firstLine(of data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        if let idx = data.firstIndex(of: newline) {
            return data[data.startIndex..<idx]
        }
        return data
    }

    private static func isRootRecord(_ lineData: Data, uuid: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return false }
        guard object["type"] as? String == "user" else { return false }
        guard let recordUUID = object["uuid"] as? String else { return false }
        return recordUUID == uuid
    }

    // MARK: - Flattening

    /// Keeps only records chained by `parentUuid` from `rootUUID`; meta records stay in the chain so later links hold.
    /// When `headTruncated`, the root is gone, so the first whole record is the anchor; the byte bound backs this up.
    public static func flatten(jsonl: String, rootUUID: String, headTruncated: Bool,
                               promptID: String? = nil, limits: Limits = .standard) -> String {
        var inTurn: Set<String> = [rootUUID]
        var lines: [String] = []
        var anchoredTruncatedTail = false

        for rawLine in jsonl.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(rawLine.utf8)) as? [String: Any] else { continue }
            guard let uuid = object["uuid"] as? String else { continue }

            // `endOffset` is stamped after the Stop hook, so the next turn's root can fall in range; stop there.
            if isForeignTurnRoot(object, uuid: uuid, rootUUID: rootUUID, promptID: promptID) {
                break
            }

            let parentUUID = object["parentUuid"] as? String
            if uuid == rootUUID {
                inTurn.insert(uuid)
            } else if let parentUUID, inTurn.contains(parentUUID) {
                inTurn.insert(uuid)
            } else if headTruncated && !anchoredTruncatedTail {
                // Its parent is in the dropped head, so it is trusted once as the anchor.
                inTurn.insert(uuid)
            } else {
                continue
            }
            anchoredTruncatedTail = true

            if object["isMeta"] as? Bool == true { continue }
            guard let type = object["type"] as? String, type == "user" || type == "assistant" else { continue }
            guard let message = object["message"] as? [String: Any] else { continue }

            let rendered = renderContent(message["content"], limits: limits)
            guard !rendered.isEmpty else { continue }
            lines.append("\(type): \(rendered)")
        }

        var text = lines.joined(separator: "\n")

        if text.count > limits.characters {
            text = "[earlier turn output omitted]\n" + String(text.suffix(limits.characters))
        }
        if headTruncated {
            text = "[showing only the last 1 MiB of this turn — earlier output, including the brief itself, is not shown]\n" + text
        }

        return text
    }

    private static func renderContent(_ content: Any?, limits: Limits) -> String {
        if let string = content as? String {
            return renderText(string)
        }
        guard let blocks = content as? [[String: Any]] else { return "" }

        var parts: [String] = []
        for block in blocks {
            guard let blockType = block["type"] as? String else { continue }
            switch blockType {
            case "text":
                let rendered = renderText(block["text"] as? String ?? "")
                if !rendered.isEmpty { parts.append(rendered) }
            case "thinking":
                continue
            case "image":
                parts.append("[image]")
            case "tool_use":
                let name = block["name"] as? String ?? "unknown"
                parts.append("[tool: \(name)] " + truncatedJSON(block["input"], cap: limits.toolInput))
            case "tool_result":
                let rendered = renderToolResultContent(block["content"])
                parts.append("[result] " + truncate(rendered, cap: limits.toolResult))
            default:
                continue
            }
        }
        return parts.joined(separator: " ")
    }

    private static func renderToolResultContent(_ content: Any?) -> String {
        if let string = content as? String { return string }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        }
        return ""
    }

    private static let systemReminderPattern = try? NSRegularExpression(
        pattern: "<system-reminder>.*?</system-reminder>",
        options: [.dotMatchesLineSeparators])

    /// System reminders are injected instructions, not something the agent said.
    private static func renderText(_ text: String) -> String {
        guard let systemReminderPattern else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let stripped = systemReminderPattern.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncatedJSON(_ value: Any?, cap: Int) -> String {
        guard let value else { return "{}" }
        let json: String
        if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) {
            json = String(decoding: data, as: UTF8.self)
        } else {
            json = String(describing: value)
        }
        return truncate(json, cap: cap)
    }

    private static func truncate(_ text: String, cap: Int) -> String {
        guard text.count > cap else { return text }
        return String(text.prefix(cap)) + "…(truncated)"
    }
}
