import Foundation

/// A per-dispatch token correlates a brief to its completion; matching on text collides with peers quoting it.
public enum Dispatcher {

    /// Also states provenance: receiving agents have declined unattributed briefs as possible injection.
    public static func trailer(token: String) -> String {
        "\n\n— sent by the user's Canvas app · dispatch \(token)"
    }

    /// Full 128-bit UUID: a short prefix can collide or be guessed.
    public static func newToken() -> String {
        UUID().uuidString.lowercased()
    }
}
