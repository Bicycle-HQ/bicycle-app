import AppKit
import BrowserKit
import Foundation
import WebKit

// Page tools from offscreen web views, with no app. Each tab has a non-persistent store, so no Bicycle data or sign-ins are touched.
//   swift run BrowserProbe [--consent allow|deny] [--port N] [--token T]

/// Placed off every screen so it lays out and renders like a visible page.
@MainActor
final class ProbeTabs: NSObject, BrowserTabSource, WKUIDelegate {
    private let registry = BrowserTabRegistry()
    private var windows: [String: NSWindow] = [:]
    private var opened = 0

    func tabs(in scope: String) -> [BrowserPageDriver] { registry.drivers(in: scope) }

    func openTab(at url: URL, in scope: String) async throws -> BrowserPageDriver {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        BrowserPageDriver.install(in: configuration.userContentController)
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 900)
        let webView = WKWebView(frame: frame, configuration: configuration)
        webView.customUserAgent = BrowserPageDriver.safariUserAgent
        webView.uiDelegate = self
        let window = NSWindow(contentRect: frame.offsetBy(dx: -20_000, dy: -20_000), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.orderFrontRegardless()
        opened += 1
        let id = "tab-\(opened)"
        windows[id] = window
        let driver = BrowserPageDriver(id: id, webView: webView)
        registry.register(driver, scope: scope)
        webView.load(URLRequest(url: url))
        return driver
    }

    /// A link that asks for a new window opens in the same tab, as a board tab does.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }
}

@MainActor
final class ProbeConsent: SubmitConsent {
    let allow: Bool
    init(allow: Bool) { self.allow = allow }

    func approveSubmit(_ request: SubmitRequest, scope: String) async -> Bool {
        print("consent asked: \"\(request.question)\" -> \(allow ? "allow" : "deny")")
        return allow
    }
}

@main
@MainActor
enum BrowserProbeMain {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        let consentMode = value("--consent") ?? "deny"
        guard consentMode == "allow" || consentMode == "deny" else {
            FileHandle.standardError.write(Data("--consent takes allow or deny\n".utf8))
            exit(2)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let tabs = ProbeTabs()
        let consent = ProbeConsent(allow: consentMode == "allow")
        let toolbox = BrowserToolbox(tabs: tabs, consent: consent)
        toolbox.log = { print($0) }
        let endpoint = BrowserMCPEndpoint(toolbox: toolbox)
        let server = BrowserMCPServer(handler: endpoint.handler(), log: { print($0) })
        do {
            try server.start(port: value("--port").flatMap(Int.init))
        } catch {
            FileHandle.standardError.write(Data("BrowserProbe could not listen: \(error)\n".utf8))
            exit(1)
        }
        let token = server.issueToken(scope: "probe", token: value("--token"))
        print("BrowserProbe listening url=\(server.url?.absoluteString ?? "-") token=\(token) consent=\(consentMode)")
        withExtendedLifetime((tabs, consent, toolbox, endpoint, server)) {
            app.run()
        }
    }
}
