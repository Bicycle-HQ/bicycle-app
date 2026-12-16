import Foundation

// One way to point at anything on a board: a surface plus an optional part, opaque to everything but its surface.

/// Today every surface is an island, so this is an island id.
public typealias SurfaceID = String

public struct Address: Hashable, Codable, Sendable {
    public var surface: SurfaceID
    /// `nil` addresses the whole surface.
    public var part: String?

    public init(surface: SurfaceID, part: String? = nil) {
        self.surface = surface
        self.part = part
    }
}

/// An island button's `@ToAssistant` words that move the view to an address; read by the app, never a turn.
public enum ShowPress {
    private static let prefix = "show:"

    public static func wire(_ address: Address) -> String {
        prefix + address.surface + (address.part.map { "#" + $0 } ?? "")
    }

    /// `nil` for any other words.
    public static func read(_ message: String) -> Address? {
        let words = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.hasPrefix(prefix) else { return nil }
        let parts = words.dropFirst(prefix.count).split(separator: "#", maxSplits: 1).map(String.init)
        guard let surface = parts.first, !surface.isEmpty else { return nil }
        return Address(surface: surface, part: parts.count > 1 ? parts[1] : nil)
    }
}

/// Raw values are the page's wire contract (`web/openui-island/src/show.js`).
public enum Emphasis: String, Codable, Sendable {
    case highlight
    case pulse
    case none
}

/// One write to one address. `base` is the revision it was computed against, so a silent overwrite can be told apart.
public struct Patch: Equatable, Codable, Sendable {
    /// The person's name, or the authoring model.
    public enum Actor: Equatable, Codable, Sendable {
        case person(String)
        case agent(String)
    }

    public var address: Address
    public var by: Actor
    public var base: Int
    /// The version this write undid; nil otherwise and on older rows.
    public var undoes: Int?

    public init(address: Address, by: Actor, base: Int, undoes: Int? = nil) {
        self.address = address
        self.by = by
        self.base = base
        self.undoes = undoes
    }
}

// Files and web pages each get a reserved surface, with the path or URL as the part.
extension Address {
    public static let fileSurface: SurfaceID = "file"
    public static let urlSurface: SurfaceID = "url"

    public static func file(_ path: String) -> Address { Address(surface: fileSurface, part: path) }
    public static func url(_ url: String) -> Address { Address(surface: urlSurface, part: url) }

    public var filePath: String? { surface == Self.fileSurface ? part : nil }
    public var url: String? { surface == Self.urlSurface ? part : nil }
}
