import Foundation
#if canImport(SQLite3)
import SQLite3
#endif

/// Reads cookies from the user's default browser so a Bicycle tab opens signed in. Only on explicit opt-in, per host.
/// Firefox's plain SQLite is read directly; Keychain-encrypted stores are never touched: the user imports a `cookies.txt`.
public struct BrowserCookieImport: Sendable {
    /// Foundation terms; the UI layer makes the WebKit cookie so Base stays free of WebKit.
    public struct Cookie: Equatable, Sendable {
        public let name: String
        public let value: String
        public let domain: String
        public let path: String
        public let expires: Date?
        public let isSecure: Bool
        public let isHTTPOnly: Bool

        public init(name: String, value: String, domain: String, path: String,
                    expires: Date?, isSecure: Bool, isHTTPOnly: Bool) {
            self.name = name
            self.value = value
            self.domain = domain
            self.path = path
            self.expires = expires
            self.isSecure = isSecure
            self.isHTTPOnly = isHTTPOnly
        }
    }

    public enum DefaultBrowser: Equatable, Sendable {
        case firefox
        /// Chromium browsers or Safari: encrypted store, file import only.
        case needsFileImport(name: String)
        case unknown

        public var autoReadable: Bool { self == .firefox }
    }

    public init() {}

    // MARK: Default browser

    public func defaultBrowser(bundleID override: String? = nil) -> DefaultBrowser {
        guard let bundleID = (override ?? Self.systemHTTPSHandlerBundleID())?.lowercased() else {
            return .unknown
        }
        if bundleID.contains("firefox") { return .firefox }
        let known: [(String, String)] = [
            ("com.google.chrome", "Chrome"),
            ("com.brave.browser", "Brave"),
            ("company.thebrowser.browser", "Arc"),
            ("com.microsoft.edgemac", "Edge"),
            ("com.apple.safari", "Safari"),
        ]
        for (id, name) in known where bundleID.hasPrefix(id) {
            return .needsFileImport(name: name)
        }
        return .needsFileImport(name: "your browser")
    }

    /// Injected by the UI layer (AppKit); keeps Base free of AppKit.
    nonisolated(unsafe) public static var systemHTTPSHandlerBundleID: @Sendable () -> String? = { nil }

    // MARK: Firefox (automatic, unencrypted)

    /// nil when no store could be found, copied or opened; empty when it has nothing for `host`. Reads a file: call off the main actor.
    public func firefoxCookies(forHost host: String, profilesRoot: URL? = nil) -> [Cookie]? {
        let target = host.lowercased()
        guard let store = Self.firefoxCookieStore(profilesRoot: profilesRoot) else { return nil }
        // Firefox holds an exclusive WAL lock, so copy the db, WAL and shm into a fresh directory and let SQLite replay it.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("bicycle-ff-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        let copy = dir.appendingPathComponent("cookies.sqlite")
        guard (try? fm.copyItem(at: store, to: copy)) != nil else { return nil }
        for suffix in ["-wal", "-shm"] {
            let side = URL(fileURLWithPath: store.path + suffix)
            if fm.fileExists(atPath: side.path) {
                try? fm.copyItem(at: side, to: URL(fileURLWithPath: copy.path + suffix))
            }
        }
        return Self.readFirefoxStore(copy, domains: Self.candidateDomains(forHost: target))?
            .filter { Self.cookieDomain($0.domain, appliesTo: target) }
    }

    /// The host and each parent domain, with and without a leading dot.
    static func candidateDomains(forHost host: String) -> [String] {
        var labels = host.split(separator: ".").map(String.init)
        var domains: [String] = []
        while !labels.isEmpty {
            let domain = labels.joined(separator: ".")
            domains.append(domain)
            domains.append("." + domain)
            labels.removeFirst()
        }
        return domains
    }

    /// Resolved through `profiles.ini`: the `[Install<hash>]` `Default=` profile first, then a `[ProfileN]` with
    /// `Default=1` (often stale), then any other. The first with a `cookies.sqlite` wins.
    static func firefoxCookieStore(profilesRoot: URL?) -> URL? {
        let root = profilesRoot ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Firefox")
        let ini = root.appendingPathComponent("profiles.ini")
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else { return nil }
        var sections: [(name: String, keys: [String: String])] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                sections.append((String(trimmed.dropFirst().dropLast()), [:]))
            } else if let eq = trimmed.firstIndex(of: "="), !sections.isEmpty {
                sections[sections.count - 1].keys[String(trimmed[..<eq])] = String(trimmed[trimmed.index(after: eq)...])
            }
        }
        let profiles = sections.filter { $0.name.hasPrefix("Profile") }.map(\.keys)
        // A Profile path is relative unless IsRelative=0.
        func profileDir(_ keys: [String: String]) -> URL? {
            guard let path = keys["Path"] else { return nil }
            return keys["IsRelative"] == "0"
                ? URL(fileURLWithPath: path, isDirectory: true)
                : root.appendingPathComponent(path)
        }
        var candidates: [URL] = sections
            .filter { $0.name.hasPrefix("Install") }
            .compactMap { $0.keys["Default"].map { root.appendingPathComponent($0) } }
        candidates += profiles.filter { $0["Default"] == "1" }.compactMap(profileDir)
        candidates += profiles.compactMap(profileDir)
        let fm = FileManager.default
        return candidates
            .map { $0.appendingPathComponent("cookies.sqlite") }
            .first { fm.fileExists(atPath: $0.path) }
    }

    /// Opened read-write: the copy is ours, and a read-only WAL open without a writable shm file fails.
    private static func readFirefoxStore(_ file: URL, domains: [String]) -> [Cookie]? {
        guard !domains.isEmpty else { return [] }
        #if canImport(SQLite3)
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db); return nil
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let placeholders = Array(repeating: "?", count: domains.count).joined(separator: ", ")
        let base = "SELECT name, value, host, path, expiry, isSecure, isHttpOnly FROM moz_cookies "
            + "WHERE host IN (\(placeholders))"
        // Empty originAttributes is the normal session; container cookies would overwrite it. Old schemas lack the column.
        if sqlite3_prepare_v2(db, base + " AND originAttributes = ''", -1, &statement, nil) != SQLITE_OK {
            sqlite3_finalize(statement); statement = nil
            guard sqlite3_prepare_v2(db, base, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement); return nil
            }
        }
        defer { sqlite3_finalize(statement) }
        // SQLITE_TRANSIENT: SQLite copies each bound string.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, domain) in domains.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), domain, -1, transient)
        }
        var cookies: [Cookie] = []
        let now = Date().timeIntervalSince1970
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let nameC = sqlite3_column_text(statement, 0),
                  let valueC = sqlite3_column_text(statement, 1),
                  let hostC = sqlite3_column_text(statement, 2) else { continue }
            let pathC = sqlite3_column_text(statement, 3)
            // Seconds since 1970; newer Firefox writes milliseconds, detectable by size.
            var expiry = TimeInterval(sqlite3_column_int64(statement, 4))
            if expiry > 100_000_000_000 { expiry /= 1000 }
            if expiry > 0, expiry < now { continue }
            cookies.append(Cookie(
                name: String(cString: nameC),
                value: String(cString: valueC),
                domain: String(cString: hostC),
                path: pathC.map { String(cString: $0) } ?? "/",
                expires: expiry > 0 ? Date(timeIntervalSince1970: expiry) : nil,
                isSecure: sqlite3_column_int(statement, 5) != 0,
                isHTTPOnly: sqlite3_column_int(statement, 6) != 0
            ))
        }
        return cookies
        #else
        // No SQLite here (WASI): the store cannot be read.
        return nil
        #endif
    }

    // MARK: File import (Chrome / Safari / anything)

    public enum ImportError: Error, Equatable, Sendable {
        case unreadable
        case noCookies
    }

    /// Accepts Netscape `cookies.txt` and a flat JSON array of cookies. All cookies when `host` is nil.
    public func cookies(fromFile url: URL, host: String? = nil) throws -> [Cookie] {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            throw ImportError.unreadable
        }
        let parsed = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[")
            ? Self.parseJSONCookies(data)
            : Self.parseNetscapeCookies(text)
        let scoped = host.map { h in parsed.filter { Self.cookieDomain($0.domain, appliesTo: h.lowercased()) } } ?? parsed
        guard !scoped.isEmpty else { throw ImportError.noCookies }
        return scoped
    }

    static func parseNetscapeCookies(_ text: String) -> [Cookie] {
        var cookies: [Cookie] = []
        for line in text.components(separatedBy: .newlines) {
            // "#HttpOnly_" is a real prefix some exporters add; keep its flag.
            var raw = line
            var forcedHTTPOnly = false
            if raw.hasPrefix("#HttpOnly_") {
                raw = String(raw.dropFirst("#HttpOnly_".count)); forcedHTTPOnly = true
            }
            if raw.hasPrefix("#") || raw.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let f = raw.components(separatedBy: "\t")
            guard f.count >= 7 else { continue }
            let expiry = Double(f[4]) ?? 0
            cookies.append(Cookie(
                name: f[5], value: f[6], domain: f[0], path: f[2].isEmpty ? "/" : f[2],
                expires: expiry > 0 ? Date(timeIntervalSince1970: expiry) : nil,
                isSecure: f[3].uppercased() == "TRUE",
                isHTTPOnly: forcedHTTPOnly
            ))
        }
        return cookies
    }

    static func parseJSONCookies(_ data: Data) -> [Cookie] {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let name = row["name"] as? String,
                  let value = row["value"] as? String,
                  let domain = (row["domain"] as? String) ?? (row["host"] as? String) else { return nil }
            let expires: Date?
            if let seconds = row["expirationDate"] as? Double { expires = Date(timeIntervalSince1970: seconds) }
            else if let seconds = row["expires"] as? Double, seconds > 0 { expires = Date(timeIntervalSince1970: seconds) }
            else { expires = nil }
            return Cookie(
                name: name, value: value, domain: domain,
                path: (row["path"] as? String) ?? "/", expires: expires,
                isSecure: (row["secure"] as? Bool) ?? false,
                isHTTPOnly: (row["httpOnly"] as? Bool) ?? false
            )
        }
    }

    // MARK: Domain scoping

    /// Browser scoping: `.github.com` covers `api.github.com`.
    static func cookieDomain(_ cookieDomain: String, appliesTo host: String) -> Bool {
        let bare = cookieDomain.hasPrefix(".") ? String(cookieDomain.dropFirst()) : cookieDomain
        let bareLower = bare.lowercased()
        return host == bareLower || host.hasSuffix("." + bareLower)
    }

    // MARK: Export instructions

    /// Shown next to the file picker for browsers Bicycle cannot read.
    public static func exportSteps(for browser: DefaultBrowser) -> String {
        switch browser {
        case .firefox:
            return "Firefox cookies are imported automatically when Firefox is your default browser."
        case .needsFileImport(let name):
            return """
                To bring your \(name) sign-ins into a browser tab:
                1. Install a \"cookies.txt\" export extension in \(name) (for example \"Get cookies.txt LOCALLY\").
                2. Open the site you want signed in (for example github.com) in \(name).
                3. Click the extension and export this site's cookies to a file.
                4. Come back here and choose that file.
                Bicycle only reads the file you pick. It never opens \(name)'s own cookie store.
                """
        case .unknown:
            return "Choose a cookies.txt file exported from your browser."
        }
    }
}
