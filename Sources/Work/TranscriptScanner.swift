import Base
import Runtime
import KnowledgeBase
import Foundation

/// A trailer match proves the record carries this dispatch's token, not an authenticated binding:
/// any local process as this user could forge one. The token only rules out accidental collision.
public enum TranscriptScanner {

    /// Scanned forward from the offset: the turn is written right after it.
    public static let scanLimit = 8 * 1024 * 1024

    /// Larger briefs could not be found inside `scanLimit` after JSON escaping and would sit pending.
    public static let maxBriefBytes = 256 * 1024

    /// Offset and `uuid` let a `TurnWindow` reread exactly this turn later.
    public struct TurnLocation: Sendable, Equatable {
        public let promptID: String
        public let recordOffset: UInt64
        public let uuid: String
    }

    /// Nil until the turn is in the transcript.
    public static func promptID(inTranscriptAt path: String,
                                matchingToken token: String,
                                after offset: UInt64) -> String? {
        locateTurn(inTranscriptAt: path, matchingToken: token, after: offset)?.promptID
    }

    /// Also returns the turn's start offset and root `uuid`; assistant records have no promptId,
    /// so the uuid/parentUuid chain is the only exact turn identity.
    public static func locateTurn(inTranscriptAt path: String,
                                  matchingToken token: String,
                                  after offset: UInt64) -> TurnLocation? {
        guard !path.isEmpty, !token.isEmpty,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return nil }
        defer { try? handle.close() }
        // Bounded read: this runs on the main actor on every Stop event and poll.
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: scanLimit), !data.isEmpty
        else { return nil }

        return locateTurn(inWindow: data, windowOffset: offset, matchingToken: token)
    }

    /// Byte-accurate twin of `promptID(inJSONL:)`; `String.split` drops blank lines and would skew offsets.
    private static func locateTurn(inWindow data: Data, windowOffset: UInt64,
                                   matchingToken token: String) -> TurnLocation? {
        guard !token.isEmpty else { return nil }
        let newline: UInt8 = 0x0A
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: newline) ?? data.endIndex
            let relativeStart = data.distance(from: data.startIndex, to: lineStart)
            let lineData = data[lineStart..<lineEnd]
            lineStart = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex

            guard !lineData.isEmpty else { continue }
            let line = String(decoding: lineData, as: UTF8.self)
            guard line.contains("\"type\":\"user\"") || line.contains("\"type\": \"user\"") else { continue }
            // Same guard chain as `promptID(inJSONL:)`; matching must not depend on `uuid`.
            guard let object = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any],
                  object["type"] as? String == "user",
                  let promptID = object["promptId"] as? String,
                  let content = object["message"] as? [String: Any]
            else { continue }

            guard wasInjected(object) else { continue }

            if decodedText(content["content"]).contains(Dispatcher.trailer(token: token)) {
                // An absent uuid narrows what TurnWindow recovers; it never changes which record matches.
                let uuid = object["uuid"] as? String ?? ""
                return TurnLocation(promptID: promptID,
                                    recordOffset: windowOffset + UInt64(relativeStart),
                                    uuid: uuid)
            }
        }
        return nil
    }

    /// Split out so matching is testable without disk.
    public static func promptID(inJSONL text: String, matchingToken token: String) -> String? {
        guard !token.isEmpty else { return nil }
        for line in text.split(separator: "\n") {
            guard line.contains("\"type\":\"user\"") || line.contains("\"type\": \"user\"") else { continue }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String == "user",
                  let promptID = object["promptId"] as? String,
                  let content = object["message"] as? [String: Any]
            else { continue }

            guard wasInjected(object) else { continue }

            // The exact trailer, not the brief text (other peers can send the same words)
            // and not a bare token (a record quoting it would match).
            if decodedText(content["content"]).contains(Dispatcher.trailer(token: token)) {
                return promptID
            }
        }
        return nil
    }

    /// True when the record came from the messaging socket rather than a person.
    public static func wasInjected(_ record: [String: Any]) -> Bool {
        if let origin = record["origin"] as? [String: Any],
           let kind = origin["kind"] as? String {
            return kind == "peer"
        }
        // `claude -p` turns carry `promptSource: "sdk"` and no `origin`. `sdk` and `system` are programmatic;
        // a person can paste a trailer, so provenance is what separates them.
        if let source = record["promptSource"] as? String {
            return source == "system" || source == "sdk"
        }
        return false
    }

    private static func decodedText(_ content: Any?) -> String {
        if let string = content as? String { return string }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }
}
