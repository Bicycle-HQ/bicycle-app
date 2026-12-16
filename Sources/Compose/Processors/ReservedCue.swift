import Base
import Foundation

// The reply reads the voice's reserved cues.

public enum ReservedCue {
    static let wordLimit = 6

    /// Markers naming no table row and no board element, once each, with up to six words after. Nothing without a reserving table.
    public static func extract(from spoken: String, table: CueTable?) -> [ReservedPart] {
        guard let table, table.reservedSurface != nil else { return [] }
        // A key naming a row or a board element is a plain cue, not a reservation.
        let rowKeys = Set(table.rows.map(\.key)).union(table.elementIDs)
        var parser = CueParser()
        var parts: [ReservedPart] = []
        var open: (id: String, words: [String])?
        func close() {
            guard let current = open else { return }
            open = nil
            guard !parts.contains(where: { $0.id == current.id }) else { return }
            parts.append(ReservedPart(id: current.id, words: current.words.joined(separator: " ")))
        }
        for piece in parser.feed(spoken) + parser.finish() {
            switch piece {
            case let .text(value):
                guard open != nil else { continue }
                for word in value.split(whereSeparator: \.isWhitespace) where open!.words.count < wordLimit {
                    open!.words.append(String(word))
                }
            case let .marker(.show(key, _)):
                close()
                if !rowKeys.contains(key), CueTable.isOfferableKey(key) { open = (key, []) }
            case .marker, .malformed:
                close()
            }
        }
        close()
        return parts
    }
}
