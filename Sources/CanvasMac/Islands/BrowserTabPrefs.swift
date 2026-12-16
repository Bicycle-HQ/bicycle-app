import AppKit
import Base
import Foundation
import WebKit

/// Glue between Base's WebKit-free `BrowserCookieImport` and AppKit/WebKit.
enum BrowserTabPrefs {
    /// Off by default: reading another app's sign-ins is opt-in.
    static let importsCookiesKey = "importBrowserCookies"

    static var importsCookies: Bool {
        UserDefaults.standard.bool(forKey: importsCookiesKey)
    }

    /// Kept across launches so a later tab never re-imports over a sign-in made inside Bicycle.
    static let importedHostsKey = "importedBrowserCookieHosts"

    @MainActor
    static func clearImportedHosts() {
        UserDefaults.standard.removeObject(forKey: importedHostsKey)
        cachedDefaultBrowserReadable = nil
    }

    @MainActor private static var cachedDefaultBrowserReadable: Bool?

    @MainActor
    private static var defaultBrowserReadable: Bool {
        if let cached = cachedDefaultBrowserReadable { return cached }
        let readable = BrowserCookieImport().defaultBrowser().autoReadable
        cachedDefaultBrowserReadable = readable
        return readable
    }

    private static var importedHosts: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: importedHostsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: importedHostsKey) }
    }

    /// Two tabs opening the same site wait on one read rather than racing.
    @MainActor private static var inFlight: [String: Task<Void, Never>] = [:]

    @MainActor
    static func importPending(forHost rawHost: String) -> Bool {
        let host = rawHost.lowercased()
        if inFlight[host] != nil { return true }
        return importsCookies && !importedHosts.contains(host) && defaultBrowserReadable
    }

    /// Only Firefox is read automatically; Chrome and Safari import from a file in Settings. Existing cookies are never replaced.
    @MainActor
    static func importDefaultBrowserCookiesIfNeeded(forHost rawHost: String) async {
        let host = rawHost.lowercased()
        if let running = inFlight[host] { await running.value; return }
        guard importsCookies, !host.isEmpty, !importedHosts.contains(host) else { return }
        guard defaultBrowserReadable else { return }
        let importer = BrowserCookieImport()
        let task = Task { @MainActor in
            // nil means no store was read, so a later navigation tries again.
            guard let cookies = await Task.detached(operation: { importer.firefoxCookies(forHost: host) }).value
            else { return }
            importedHosts.insert(host)
            guard !cookies.isEmpty else { return }
            let store = CanvasWebDataStore.shared.httpCookieStore
            let existing = Set(await store.allCookies().map(cookieKey))
            var imported = 0
            for cookie in cookies {
                guard let http = httpCookie(from: cookie), !existing.contains(cookieKey(http)) else { continue }
                await store.setCookie(http)
                imported += 1
            }
            Trace.line("browser tab: imported \(imported) of \(cookies.count) Firefox cookie(s) for \(host)")
        }
        inFlight[host] = task
        await task.value
        inFlight[host] = nil
    }

    private static func cookieKey(_ cookie: HTTPCookie) -> String {
        "\(cookie.name)\u{1F}\(cookie.domain.lowercased())\u{1F}\(cookie.path)"
    }

    /// Call once at launch, so Base can name the default browser without importing AppKit.
    static func install() {
        BrowserCookieImport.systemHTTPSHandlerBundleID = {
            guard let appURL = NSWorkspace.shared.urlForApplication(
                toOpen: URL(string: "https://example.com")!) else { return nil }
            return Bundle(url: appURL)?.bundleIdentifier
        }
    }

    static func httpCookie(from cookie: BrowserCookieImport.Cookie) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: cookie.name,
            .value: cookie.value,
            .domain: cookie.domain,
            .path: cookie.path.isEmpty ? "/" : cookie.path,
        ]
        if let expires = cookie.expires { properties[.expires] = expires }
        if cookie.isSecure { properties[.secure] = "TRUE" }
        if cookie.isHTTPOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "YES" }
        return HTTPCookie(properties: properties)
    }

    @MainActor
    static func importCookies(fromFile url: URL) async throws -> Int {
        let cookies = try BrowserCookieImport().cookies(fromFile: url)
        let store = CanvasWebDataStore.shared.httpCookieStore
        var imported = 0
        for cookie in cookies {
            guard let http = httpCookie(from: cookie) else { continue }
            await store.setCookie(http)
            imported += 1
        }
        return imported
    }
}
