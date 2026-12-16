import Base
import BrowserKit
import Foundation
import Stage
import Work

/// Every form submit goes to the person through `ConsentCoordinator`; no answer in a minute is no.
@MainActor
final class AppBrowserLane: BrowserTabSource, SubmitConsent, BrowserTabVoicing {
    /// `answerPermission` is wrapped so these come back here instead of to the permission broker.
    static let consentPrefix = "browser-submit-"

    private let canvasRegistry: CanvasCoordinatorRegistry
    private let consents: ConsentCoordinator
    private let tabRegistry = BrowserTabRegistry.shared
    private lazy var toolbox: BrowserToolbox = {
        let toolbox = BrowserToolbox(tabs: self, consent: self)
        toolbox.log = { Trace.line($0) }
        return toolbox
    }()
    private lazy var endpoint = BrowserMCPEndpoint(toolbox: toolbox)
    private var server: BrowserMCPServer?
    private var waiting: [String: CheckedContinuation<Bool, Never>] = [:]

    static let voiceStepFailedLine = "That didn't work on the page."
    var voiceStepFailed: ((String) -> Void)?

    init(canvasRegistry: CanvasCoordinatorRegistry, consents: ConsentCoordinator) {
        self.canvasRegistry = canvasRegistry
        self.consents = consents
    }

    /// Call after the consent wiring is installed.
    func install() {
        let previous = consents.answerPermission
        consents.answerPermission = { [weak self] id, verdict in
            guard id.hasPrefix(Self.consentPrefix) else { return previous(id, verdict) }
            return self?.resolve(id, granted: verdict == .allow || verdict == .allowAll) ?? false
        }
    }

    // MARK: - Dispatch

    /// Nil when the server cannot start.
    func endpoint(for boardID: UUID) -> BrowserToolsEndpoint? {
        guard let server = startedServer(), let url = server.url else { return nil }
        let scope = boardID.uuidString
        let token = server.issueToken(scope: scope)
        let islands = canvasRegistry.coordinator(for: boardID)?.canvas.islands ?? []
        let hasTab = !tabRegistry.drivers(in: scope).isEmpty
            || islands.contains { $0.island?.preview?.trust == .browser }
        return BrowserToolsEndpoint(url: url.absoluteString, token: token, boardHasTab: hasTab)
    }

    private func startedServer() -> BrowserMCPServer? {
        if let server, server.isRunning { return server }
        let server = BrowserMCPServer(handler: endpoint.handler(), log: { Trace.line($0) })
        do {
            try server.start()
        } catch {
            Trace.line("browser tools server did not start: \(error)")
            return nil
        }
        Trace.line("browser tools server listening url=\(server.url?.absoluteString ?? "-")")
        self.server = server
        return server
    }

    // MARK: - BrowserTabSource

    func tabs(in scope: String) -> [BrowserPageDriver] {
        tabRegistry.drivers(in: scope)
    }

    /// The web view exists only once the canvas has drawn the island.
    func openTab(at url: URL, in scope: String) async throws -> BrowserPageDriver {
        guard let boardID = UUID(uuidString: scope), let coordinator = canvasRegistry.coordinator(for: boardID) else {
            throw BrowserToolError("The board is not open on screen, so no tab can be opened on it.")
        }
        let island: CanvasObject
        do {
            island = try coordinator.revealBrowserTab(url: url, author: .user)
        } catch {
            throw BrowserToolError("The tab could not be opened: \(error.localizedDescription)")
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let driver = tabRegistry.driver(id: island.id) { return driver }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BrowserToolError("The tab was opened but is not on screen yet. Call browser_tabs in a moment.")
    }

    // MARK: - BrowserTabVoicing

    func latestSnapshot(tabID: String) -> String? {
        guard let driver = tabRegistry.driver(id: tabID), driver.webView != nil else { return nil }
        return driver.latestSnapshot
    }

    /// On the tab's own board, so the submit gate asks the person as it does for an agent.
    func runVoiceTool(_ name: String, arguments: [String: String], tabID: String) async -> (text: String, isError: Bool) {
        guard let scope = tabRegistry.scope(of: tabID) else {
            return ("The tab is not open on screen.", true)
        }
        var forwarded: [String: Any] = arguments
        forwarded["tab"] = tabID
        let result = await toolbox.call(name, arguments: forwarded, scope: scope)
        if result.isError { voiceStepFailed?(Self.voiceStepFailedLine) }
        return (result.text, result.isError)
    }

    func liveTabs(among ids: [String]) -> [BrowserTabSummary] {
        var seen: Set<String> = []
        return ids.compactMap { id in
            guard seen.insert(id).inserted, let driver = tabRegistry.driver(id: id), driver.webView != nil
            else { return nil }
            return BrowserTabSummary(id: id, title: driver.title, url: driver.url?.absoluteString ?? "")
        }
    }

    func load(_ url: URL, inTab tabID: String) -> Bool {
        guard let driver = tabRegistry.driver(id: tabID), driver.webView != nil,
              let scope = tabRegistry.scope(of: tabID), let boardID = UUID(uuidString: scope),
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return false }
        do {
            try driver.navigate(to: url)
        } catch {
            return false
        }
        _ = coordinator.revealIsland(tabID)
        return true
    }

    // MARK: - SubmitConsent

    func approveSubmit(_ request: SubmitRequest, scope: String) async -> Bool {
        let id = Self.consentPrefix + UUID().uuidString.lowercased()
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            consents.open(.permission(requestID: id), task: nil, effect: .send, question: request.question,
                          asker: "Browser")
        }
    }

    /// A late answer finds nothing and changes nothing.
    private func resolve(_ id: String, granted: Bool) -> Bool {
        guard let continuation = waiting.removeValue(forKey: id) else { return false }
        Trace.line("browser submit consent id=\(id) granted=\(granted)")
        continuation.resume(returning: granted)
        return true
    }
}
