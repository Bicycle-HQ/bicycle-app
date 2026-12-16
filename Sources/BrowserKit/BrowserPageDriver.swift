import AppKit
import Foundation
import WebKit

/// Returns a fresh snapshot after every action so a caller never acts on stale refs. Does not own the web view.
@MainActor
public final class BrowserPageDriver {
    /// Never `.page`: the page's own scripts must not see or replace the tools.
    public static let world = WKContentWorld.world(name: "BicyclePageTools")

    /// Includes the "Version/… Safari/…" tokens WebKit omits; without them sites serve a check page or an "unsupported browser" notice.
    public static let safariUserAgent: String = {
        let fallback = "18.0"
        let version = Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let shown = version.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/\(shown) Safari/605.1.15"
    }()

    public let id: String
    public private(set) weak var webView: WKWebView?
    public internal(set) var lastUsed = Date()

    public init(id: String, webView: WKWebView) {
        self.id = id
        self.webView = webView
    }

    /// Installed so the submit listener is in place before the page's scripts run; calls also send the script.
    public static func install(in controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: PageScript.source, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: world))
    }

    public enum DriverError: Error, CustomStringConvertible {
        case closed
        case script(String)

        public var description: String {
            switch self {
            case .closed: "The tab is not open on screen. Use browser_open to open a new one."
            case let .script(message): "The page did not answer: \(message)"
            }
        }
    }

    public var url: URL? { webView?.url }
    public var title: String { webView?.title ?? "" }

    // MARK: - Page script calls

    /// `arguments` are in the function's parameter order.
    func call(_ function: String, _ arguments: KeyValuePairs<String, Any> = [:]) async throws -> Any? {
        guard let webView else { throw DriverError.closed }
        let names = arguments.map(\.key)
        let values = Dictionary(uniqueKeysWithValues: arguments.map { ($0.key, $0.value) })
        let body = PageScript.source + "\nreturn JSON.stringify(await globalThis.__bicyclePageTools.\(function)("
            + names.joined(separator: ", ") + "));"
        do {
            let value = try await webView.callAsyncJavaScript(body, arguments: values, in: nil,
                                                              contentWorld: Self.world)
            guard let text = value as? String, let data = text.data(using: .utf8) else { return value }
            return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw DriverError.script(error.localizedDescription)
        }
    }

    public func snapshot(maxLines: Int = 400) async throws -> String {
        let text = (try await call("snapshot", ["maxLines": maxLines]) as? String) ?? ""
        latestSnapshot = text
        return text
    }

    /// The voice reads this, so a turn pays no call into the page.
    public private(set) var latestSnapshot: String?

    /// A failure leaves no snapshot rather than one of the page before.
    public func pageLoaded() {
        Task { @MainActor [weak self] in
            await self?.settle(navigating: true)
            guard let self else { return }
            do {
                _ = try await self.snapshot()
            } catch {
                self.latestSnapshot = nil
            }
        }
    }

    public func readPage(maxChars: Int = 40_000) async throws -> String {
        (try await call("readPage", ["maxChars": maxChars]) as? String) ?? ""
    }

    public struct ActionOutcome: Sendable {
        public var ok: Bool
        public var error: String?
        public var needsApproval: Bool
        public var control: String?
        public var blockedControl: String?
        public var detail: String?
    }

    static func outcome(_ value: Any?) -> ActionOutcome {
        let fields = value as? [String: Any] ?? [:]
        let blocked = fields["blocked"] as? [String: Any]
        let blockedControl = blocked.map { ($0["control"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "submit" }
        var detail: String?
        if let chosen = fields["chosen"] as? String { detail = "chose \"\(chosen)\"" }
        if let dragged = fields["dragged"] as? String { detail = dragged }
        if let position = fields["position"] as? Int, let height = fields["height"] as? Int {
            detail = "scrolled to \(position) of \(height) px"
        }
        return ActionOutcome(ok: fields["ok"] as? Bool ?? false, error: fields["error"] as? String,
                             needsApproval: fields["needsApproval"] as? Bool ?? false,
                             control: fields["control"] as? String, blockedControl: blockedControl,
                             detail: detail)
    }

    public func click(ref: String, approved: Bool) async throws -> ActionOutcome {
        Self.outcome(try await call("click", ["ref": ref, "approved": approved]))
    }

    public func type(ref: String, text: String, submit: Bool, approved: Bool) async throws -> ActionOutcome {
        Self.outcome(try await call("type", ["ref": ref, "text": text, "submit": submit, "approved": approved]))
    }

    public func select(ref: String, value: String, approved: Bool) async throws -> ActionOutcome {
        Self.outcome(try await call("select", ["ref": ref, "value": value, "approved": approved]))
    }

    public func scroll(direction: String, amount: Double) async throws -> ActionOutcome {
        Self.outcome(try await call("scroll", ["direction": direction, "amount": amount]))
    }

    /// Each end is a ref or viewport x and y in CSS pixels.
    public func drag(fromRef: String?, fromX: Double?, fromY: Double?, toRef: String?, toX: Double?, toY: Double?,
                     steps: Int, approved: Bool) async throws -> ActionOutcome {
        Self.outcome(try await call("drag", ["fromRef": fromRef ?? NSNull(), "fromX": fromX ?? NSNull(),
                                             "fromY": fromY ?? NSNull(), "toRef": toRef ?? NSNull(),
                                             "toX": toX ?? NSNull(), "toY": toY ?? NSNull(), "steps": steps,
                                             "approved": approved]))
    }

    public func scrollTo(ref: String) async throws -> ActionOutcome {
        Self.outcome(try await call("scrollTo", ["ref": ref]))
    }

    public func takeBlocked() async -> String? {
        guard let fields = (try? await call("takeBlocked")) as? [String: Any] else { return nil }
        let control = fields["control"] as? String ?? ""
        return control.isEmpty ? "submit" : control
    }

    // MARK: - Navigation

    /// A load started here reaches the tab's host like a link click, so the tab records its new address.
    public func navigate(to url: URL) throws {
        guard let webView else { throw DriverError.closed }
        webView.load(URLRequest(url: url))
    }

    public func back() throws -> Bool {
        guard let webView else { throw DriverError.closed }
        guard webView.canGoBack else { return false }
        webView.goBack()
        return true
    }

    public func forward() throws -> Bool {
        guard let webView else { throw DriverError.closed }
        guard webView.canGoForward else { return false }
        webView.goForward()
        return true
    }

    public func reload() throws {
        guard let webView else { throw DriverError.closed }
        webView.reload()
    }

    public static let loadSettleCap: TimeInterval = 8
    public static let actionSettleCap: TimeInterval = 2

    /// Waits for loading to end, a quiet window, and a page that is not blank or a holding page; at the cap reads it as it is.
    public func settle(navigating: Bool = false, from before: URL? = nil) async {
        let started = Date()
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard let webView else { return }
        let loading = navigating || webView.isLoading || (before != nil && webView.url != before)
        let cap = loading ? Self.loadSettleCap : Self.actionSettleCap
        let quiet = loading ? 500 : 300
        let deadline = started.addingTimeInterval(cap)
        while Date() < deadline {
            guard let webView = self.webView else { return }
            if !webView.isLoading, let state = try? await call("pageState") as? [String: Any] {
                let ready = (state["ready"] as? String) == "complete"
                let quietFor = (state["quietFor"] as? NSNumber)?.intValue ?? 0
                let waiting = (state["blank"] as? Bool ?? false) || (state["holding"] as? Bool ?? false)
                if ready, quietFor >= quiet, !waiting { return }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - Screenshot

    /// At most 1280 px wide.
    public func screenshot() async throws -> Data {
        guard let webView else { throw DriverError.closed }
        let configuration = WKSnapshotConfiguration()
        let width = webView.bounds.width
        if width > 1280 { configuration.snapshotWidth = NSNumber(value: 1280) }
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw DriverError.script("the screenshot could not be encoded")
        }
        return png
    }
}
