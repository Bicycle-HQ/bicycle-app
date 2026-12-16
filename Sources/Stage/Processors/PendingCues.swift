import Foundation
import Base

/// Placed at the chunker's held-character count, never by `CueFrame.offset`, which counts from the
/// last response start. Offsets are `Character`s.
struct PendingCues: Sendable {
    private var items: [(remaining: Int, address: Address, walk: Bool)] = []

    mutating func add(_ address: Address, held: Int, walk: Bool = false) {
        items.append((remaining: max(0, held), address: address, walk: walk))
    }

    /// A cue `remaining < L` away lands at offset `remaining`; others move on by `L + 1` (the trimmed space).
    mutating func attach(to chunk: String) -> [Cue] {
        guard !items.isEmpty else { return [] }
        let length = chunk.count
        var attached: [Cue] = []
        var rest: [(remaining: Int, address: Address, walk: Bool)] = []
        for item in items {
            if item.remaining < length {
                attached.append(Cue(offset: item.remaining, address: item.address, walk: item.walk))
            } else {
                rest.append((remaining: max(0, item.remaining - (length + 1)), address: item.address, walk: item.walk))
            }
        }
        items = rest
        return attached
    }

    mutating func dropAll() -> Int {
        let count = items.count
        items.removeAll()
        return count
    }
}
