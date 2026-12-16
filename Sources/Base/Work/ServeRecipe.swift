import Foundation

/// Canvas, not the agent, runs the server. This only checks shape; whether a command may run is decided elsewhere.
public struct ServeRecipe: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable, CaseIterable {
        case code
        case devServer = "dev_server"
        case openSlide = "open_slide"
        case mockup
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case missingCommand, unexpectedCommand, cwdEscapesProject, badPortHint, badReadyPath, emptyTitle
    }

    public var kind: Kind
    /// Shell command. Required for devServer, optional for openSlide, nil for mockup and code.
    public var command: String?
    /// Relative to the run's project root; "" means the root.
    public var cwd: String
    public var portHint: Int?
    public var readyPath: String
    public var title: String

    public init(kind: Kind, command: String? = nil, cwd: String = "", portHint: Int? = nil,
                readyPath: String = "/", title: String) {
        self.kind = kind
        self.command = command
        self.cwd = cwd
        self.portHint = portHint
        self.readyPath = readyPath
        self.title = title
    }

    private enum CodingKeys: String, CodingKey {
        case kind, command, cwd, title
        case portHint = "port_hint"
        case readyPath = "ready_path"
    }

    /// nil when kind or title is missing or unknown.
    public static func fromWire(_ object: [String: Any]) -> ServeRecipe? {
        guard let raw = object["kind"] as? String, let kind = Kind(rawValue: raw),
              let title = object["title"] as? String else { return nil }
        let command = (object["command"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        return ServeRecipe(kind: kind, command: command,
                           cwd: object["cwd"] as? String ?? "",
                           portHint: (object["port_hint"] as? NSNumber)?.intValue,
                           readyPath: object["ready_path"] as? String ?? "/",
                           title: title)
    }

    /// Validates and makes `cwd` absolute, standardized, symlinks resolved.
    public func resolved(projectRoot: String) throws -> ResolvedServeRecipe {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyTitle
        }
        switch kind {
        case .devServer:
            guard command != nil else { throw ValidationError.missingCommand }
        case .mockup, .code:
            guard command == nil else { throw ValidationError.unexpectedCommand }
        case .openSlide:
            break
        }
        if let portHint, !(1024...65_535).contains(portHint) { throw ValidationError.badPortHint }
        guard readyPath.hasPrefix("/"), !readyPath.hasPrefix("//"),
              URLComponents(string: readyPath)?.host == nil else { throw ValidationError.badReadyPath }
        let root = URL(fileURLWithPath: projectRoot).resolvingSymlinksInPath().standardizedFileURL
        let candidate = (cwd.hasPrefix("/") ? URL(fileURLWithPath: cwd) : root.appendingPathComponent(cwd))
            .resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path == root.path || candidate.path.hasPrefix(rootPath) else {
            throw ValidationError.cwdEscapesProject
        }
        return ResolvedServeRecipe(kind: kind, command: command, folder: candidate.path,
                                   portHint: portHint, readyPath: readyPath, title: title)
    }
}

/// Two recipes with the same key share a server.
public struct ServeKey: Hashable, Sendable, CustomStringConvertible {
    /// Standardized absolute path.
    public let folder: String
    /// "" for mockup, "px0" for code.
    public let command: String

    public init(folder: String, command: String) {
        self.folder = folder
        self.command = command
    }

    public var description: String { "\(command.isEmpty ? "(static)" : command) @ \(folder)" }
}

public struct ResolvedServeRecipe: Sendable, Equatable {
    public let kind: ServeRecipe.Kind
    public let command: String?
    public let folder: String
    public let portHint: Int?
    public let readyPath: String
    public let title: String

    public init(kind: ServeRecipe.Kind, command: String?, folder: String, portHint: Int?,
                readyPath: String, title: String) {
        self.kind = kind
        self.command = command
        self.folder = folder
        self.portHint = portHint
        self.readyPath = readyPath
        self.title = title
    }

    public var key: ServeKey { ServeKey(folder: folder, command: command ?? (kind == .code ? "px0" : "")) }
}
