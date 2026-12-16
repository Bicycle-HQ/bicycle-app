import Foundation

/// The guide tour circles the window's own controls, timed to the words naming them (`⟨pt:KEY⟩`).
@MainActor
public enum ControlPointer {
    public nonisolated static let browserButton = "browser_button"
    public nonisolated static let docButton = "doc_button"
    public nonisolated static let laserButton = "laser_button"
    /// Wider than tall, so the ring is a capsule.
    public nonisolated static let minimap = "minimap"
    public nonisolated static let recordButton = "record_button"
    public nonisolated static let emailFoundersButton = "email_founders"

    public nonisolated static let controls: [(key: String, name: String)] = [
        (browserButton, "the New browser tab button (a globe) at the top right"),
        (docButton, "the New doc button at the top right"),
        (laserButton, "the Laser button at the top right"),
        (minimap, "the map at the bottom right of the board"),
        (recordButton, "the Record demo button at the top right"),
        (emailFoundersButton, "the Email founders button at the top right"),
    ]

    /// Never a board surface.
    public nonisolated static let surfacePrefix = "control-pointer:"

    public nonisolated static func isControl(_ key: String) -> Bool {
        controls.contains { $0.key == key }
    }

    public nonisolated static func address(_ key: String) -> Address {
        Address(surface: surfacePrefix + key)
    }

    public nonisolated static func isPointer(_ address: Address) -> Bool {
        address.surface.hasPrefix(surfacePrefix)
    }

    public nonisolated static func key(of address: Address) -> String? {
        guard isPointer(address) else { return nil }
        return String(address.surface.dropFirst(surfacePrefix.count))
    }

    /// Set by the app. Returns whether that control is on screen.
    public static var point: ((String) -> Bool)?
}
