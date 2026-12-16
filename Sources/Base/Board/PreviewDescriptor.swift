import Foundation

/// A persisted local preview. No readiness or process state: the WebKit surface probes at display time and never restarts a server.
public struct PreviewDescriptor: Codable, Equatable, Sendable {
    public let url: URL
    public var title: String
    public var projectPath: String?
    /// A string: task providers do not share Canvas's UUID namespace.
    public var taskID: String?
    public var viewport: PreviewViewport
    /// Older boards have no key and decode as `.local`.
    public var trust: PreviewTrust
    /// nil for a preview opened from a URL (and older islands): Canvas runs nothing for it.
    public var recipe: ServeRecipe?

    public init(
        url: URL,
        title: String,
        projectPath: String? = nil,
        taskID: String? = nil,
        viewport: PreviewViewport = .desktop,
        trust: PreviewTrust = .local,
        recipe: ServeRecipe? = nil
    ) throws {
        self.url = try trust.validatedURL(url)
        self.title = title
        self.projectPath = projectPath
        self.taskID = taskID
        self.viewport = viewport
        self.trust = trust
        self.recipe = recipe
    }

    public init(
        url: String,
        title: String,
        projectPath: String? = nil,
        taskID: String? = nil,
        viewport: PreviewViewport = .desktop,
        trust: PreviewTrust = .local,
        recipe: ServeRecipe? = nil
    ) throws {
        try self.init(
            url: trust.validatedURL(url), title: title,
            projectPath: projectPath, taskID: taskID, viewport: viewport, trust: trust, recipe: recipe
        )
    }

    private enum CodingKeys: String, CodingKey {
        case url, title, projectPath, taskID, viewport, trust, recipe
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            url: try container.decode(URL.self, forKey: .url),
            title: try container.decode(String.self, forKey: .title),
            projectPath: try container.decodeIfPresent(String.self, forKey: .projectPath),
            taskID: try container.decodeIfPresent(String.self, forKey: .taskID),
            viewport: try container.decodeIfPresent(PreviewViewport.self, forKey: .viewport) ?? .desktop,
            trust: try container.decodeIfPresent(PreviewTrust.self, forKey: .trust) ?? .local,
            recipe: try container.decodeIfPresent(ServeRecipe.self, forKey: .recipe)
        )
    }
}

/// `.local`: localhost only. `.web`: a public https page. `.browser`: a user-driven tab with a persistent login.
public enum PreviewTrust: String, Codable, Equatable, Sendable {
    case local
    case web
    case browser

    /// Loopback hosts get `.local`, web pages `.web`. A rejected local URL never falls through to `.web` (e.g. localhost without a port).
    public static func forUserEnteredURL(_ raw: String) throws -> PreviewTrust {
        let components = try PreviewURLPolicy.wellFormedComponents(raw)
        let trust: PreviewTrust
        switch components.host?.lowercased() {
        case "localhost", "127.0.0.1", "::1", "[::1]": trust = .local
        default: trust = .web
        }
        _ = try trust.validatedURL(raw)
        return trust
    }

    public func validatedURL(_ url: URL) throws -> URL {
        switch self {
        case .local: try PreviewURLPolicy.validatedURL(url)
        case .web: try PreviewWebURLPolicy.validatedURL(url)
        case .browser: try PreviewBrowserURLPolicy.validatedURL(url)
        }
    }

    public func validatedURL(_ raw: String) throws -> URL {
        switch self {
        case .local: try PreviewURLPolicy.validatedURL(raw)
        case .web: try PreviewWebURLPolicy.validatedURL(raw)
        case .browser: try PreviewBrowserURLPolicy.validatedURL(raw)
        }
    }

    public func allowsNavigation(from origin: URL, to destination: URL) -> Bool {
        switch self {
        case .local: PreviewURLPolicy.allowsNavigation(from: origin, to: destination)
        case .web: PreviewWebURLPolicy.allowsNavigation(from: origin, to: destination)
        // A browser tab follows links anywhere a real browser would.
        case .browser: (try? PreviewBrowserURLPolicy.validatedURL(destination)) != nil
        }
    }
}

public enum PreviewViewport: String, Codable, Equatable, Sendable {
    case desktop
    case mobile
}

public enum PreviewCoordinatorError: Error, Equatable, Sendable {
    case previewNotFound(String)
    case identifierCollision(String)
}

/// The sole trust boundary between a local Preview island and arbitrary URLs, for loads and navigation alike.
public enum PreviewURLPolicy {
    public enum ValidationError: Error, Equatable, Sendable {
        case malformed
        case unsupportedScheme
        case userInfo
        case untrustedHost
        case missingOrPrivilegedPort
    }

    public static func validatedURL(_ raw: String) throws -> URL {
        try validatedURL(wellFormedComponents(raw))
    }

    /// No empty string, backslash, whitespace or control characters, and a parseable URL.
    static func wellFormedComponents(_ raw: String) throws -> URLComponents {
        guard !raw.isEmpty,
              !raw.contains("\\"),
              !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: raw)
        else {
            throw ValidationError.malformed
        }
        return components
    }

    public static func validatedURL(_ url: URL) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ValidationError.malformed
        }
        return try validatedURL(components)
    }

    /// Both trusted, same scheme, canonical loopback host and explicit port.
    public static func allowsNavigation(from origin: URL, to destination: URL) -> Bool {
        guard let source = try? originComponents(origin),
              let target = try? originComponents(destination)
        else { return false }
        return source == target
    }

    private static func validatedURL(_ input: URLComponents) throws -> URL {
        var components = input
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ValidationError.unsupportedScheme
        }
        guard components.user == nil, components.password == nil else {
            throw ValidationError.userInfo
        }
        guard let host = canonicalLoopbackHost(components.host) else {
            throw ValidationError.untrustedHost
        }
        guard let port = components.port, (1024...65_535).contains(port) else {
            throw ValidationError.missingOrPrivilegedPort
        }
        components.scheme = scheme
        components.host = host
        guard let url = components.url else { throw ValidationError.malformed }
        return url
    }

    private static func originComponents(_ url: URL) throws -> Origin {
        let validated = try validatedURL(url)
        guard let components = URLComponents(url: validated, resolvingAgainstBaseURL: false),
              let scheme = components.scheme,
              let host = canonicalLoopbackHost(components.host),
              let port = components.port
        else { throw ValidationError.malformed }
        return Origin(scheme: scheme, host: host, port: port)
    }

    private static func canonicalLoopbackHost(_ host: String?) -> String? {
        switch host?.lowercased() {
        case "localhost": "localhost"
        case "127.0.0.1": "127.0.0.1"
        // Foundation may give an IPv6 host with or without brackets; store the bracketed form URLComponents needs.
        case "::1", "[::1]": "[::1]"
        default: nil
        }
    }

    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int
    }
}

/// Kept separate from the localhost-only `PreviewURLPolicy`: https only, and the island stays on its site.
public enum PreviewWebURLPolicy {
    public static func validatedURL(_ raw: String) throws -> URL {
        try validatedURL(PreviewURLPolicy.wellFormedComponents(raw))
    }

    public static func validatedURL(_ url: URL) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PreviewURLPolicy.ValidationError.malformed
        }
        return try validatedURL(components)
    }

    /// Same scheme, host and port.
    public static func allowsNavigation(from origin: URL, to destination: URL) -> Bool {
        guard let source = try? originComponents(origin),
              let target = try? originComponents(destination)
        else { return false }
        return source == target
    }

    private static func validatedURL(_ input: URLComponents) throws -> URL {
        var components = input
        guard let scheme = components.scheme?.lowercased(), scheme == "https" else {
            throw PreviewURLPolicy.ValidationError.unsupportedScheme
        }
        guard components.user == nil, components.password == nil else {
            throw PreviewURLPolicy.ValidationError.userInfo
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw PreviewURLPolicy.ValidationError.untrustedHost
        }
        components.scheme = scheme
        components.host = host
        guard let url = components.url else { throw PreviewURLPolicy.ValidationError.malformed }
        return url
    }

    private static func originComponents(_ url: URL) throws -> Origin {
        let validated = try validatedURL(url)
        guard let components = URLComponents(url: validated, resolvingAgainstBaseURL: false),
              let scheme = components.scheme, let host = components.host
        else { throw PreviewURLPolicy.ValidationError.malformed }
        return Origin(scheme: scheme, host: host, port: components.port)
    }

    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int?
    }
}

/// The widest boundary: http(s) to any host, no embedded credentials. Every other scheme is barred.
public enum PreviewBrowserURLPolicy {
    public static func validatedURL(_ raw: String) throws -> URL {
        try validatedURL(PreviewURLPolicy.wellFormedComponents(raw))
    }

    public static func validatedURL(_ url: URL) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PreviewURLPolicy.ValidationError.malformed
        }
        return try validatedURL(components)
    }

    private static func validatedURL(_ input: URLComponents) throws -> URL {
        var components = input
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw PreviewURLPolicy.ValidationError.unsupportedScheme
        }
        guard components.user == nil, components.password == nil else {
            throw PreviewURLPolicy.ValidationError.userInfo
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw PreviewURLPolicy.ValidationError.untrustedHost
        }
        components.scheme = scheme
        components.host = host
        guard let url = components.url else { throw PreviewURLPolicy.ValidationError.malformed }
        return url
    }

    /// Where a browser tab opens with no destination of its own.
    public static let home = URL(string: "https://www.google.com/")!

    /// An http(s) URL as itself, or a single dotted token with no space gaining `https://`; otherwise `nil`.
    public static func address(forInput raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = try? validatedURL(trimmed) { return url }
        if !trimmed.contains(" "), trimmed.contains("."), let url = try? validatedURL("https://" + trimmed) {
            return url
        }
        return nil
    }

    /// Omnibox rules: a URL as itself, a bare host gains `https://`, anything else is a Google search.
    public static func destination(forInput raw: String) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return home }
        if let url = address(forInput: trimmed) { return url }
        // URLQueryItem escapes `&` and `#` but not `+`, which Google reads as a space, so `+` is escaped by hand.
        guard var components = URLComponents(string: "https://www.google.com/search") else { return home }
        components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        let query = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components.percentEncodedQuery = query
        return components.url ?? home
    }
}
