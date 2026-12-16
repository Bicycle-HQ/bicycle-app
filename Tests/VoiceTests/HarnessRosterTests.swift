import Foundation
import Testing
@testable import Base
@testable import Work

/// `HarnessRoster.current` (Base) is the one list of harness names and departure sentences; the adapters read
/// it, and Decide resolves a spoken or written harness against it.
struct HarnessRosterTests {
    @Test("every registered adapter has a roster entry, and the roster names no other harness")
    func rosterNamesTheRegisteredHarnesses() {
        let registry = HarnessRegistry.current
        let roster = HarnessRoster.current
        #expect(roster.ids == registry.ids)
        #expect(roster.defaultID == registry.defaultID)
        for raw in ["claude", "Codex", "cursor", "Cursor", "OPENCODE", "pi", "code", "", "gemini"] {
            #expect(roster.resolve(raw) == registry.resolve(raw), "\(raw)")
        }
    }
}
