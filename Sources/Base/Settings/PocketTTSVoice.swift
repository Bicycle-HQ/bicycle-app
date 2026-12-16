import Foundation

/// A PocketTTS voice. Ids are filenames in FluidAudio's pack, so a pack update needs no code change.
public struct PocketTTSVoice: Sendable, Equatable, Hashable, Identifiable {
    /// The pack filename without extension, passed to `PocketTtsManager(defaultVoice:)`.
    public let id: String
    /// Capitalised name only: the packs document no gender, accent or age.
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    /// FluidAudio's own default; any other value changes how the app sounds unasked.
    public static let defaultID = "alba"

    public static let samplePhrase = "Here's what I found, and here's the part that matters."

    public static let all: [PocketTTSVoice] = [
        "alba", "anna", "azelma", "bill_boerst", "caro_davy", "charles", "cosette",
        "eponine", "estelle", "eve", "fantine", "george", "giovanni", "jane",
        "javert", "jean", "juergen", "lola", "marius", "mary", "michael", "paul",
        "peter_yearsley", "rafael", "stuart_bell", "vera",
    ].map { PocketTTSVoice(id: $0, displayName: readable($0)) }

    private static func readable(_ id: String) -> String {
        id.split(separator: "_").map(\.capitalized).joined(separator: " ")
    }

    /// Empty or unknown ids resolve to the default: sending one would silently fall back to the system voice.
    public static func resolve(_ stored: String) -> String {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.contains { $0.id == trimmed } ? trimmed : defaultID
    }
}
