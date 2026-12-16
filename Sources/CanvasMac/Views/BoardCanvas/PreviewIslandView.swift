import AppKit
import Base
import BrowserKit
import Foundation
import Runtime
import SwiftUI
import WebKit

/// Not an `IslandWebHost`: previews get no privileged Canvas API, and storage stays ephemeral.
@MainActor
struct PreviewIslandView: View {
    let descriptor: PreviewDescriptor
    /// nil for a preview with no recipe, which shows the toolbar only.
    var served: ServedPreviewState? = nil
    var islandID: String = ""
    /// A `.browser` tab registers with the page tools under this board.
    var boardID: UUID? = nil
    var isActive: Bool = true
    /// Presented: one-row header; log, URL and project lines hidden so the page gets the height.
    var compact: Bool = false
    var onSelection: @MainActor (PreviewSelection?) -> Void = { _ in }
    /// px0 islands only: repoints at a live px0 when its server is gone. Returns whether it did.
    var reconnect: (@MainActor () async -> Bool)? = nil
    var onNavigate: @MainActor (URL) -> Void = { _ in }
    /// The board keeps the loaded page in its knowledge base. Unused by local previews.
    var onPageLoaded: @MainActor (LoadedPreviewPage) -> Void = { _ in }
    var onPageFailed: @MainActor (String) -> Void = { _ in }
    var onWalkPullRequest: (@MainActor () -> Void)? = nil
    let onViewportChange: @MainActor @Sendable (PreviewViewport) -> Void

    @State private var loadState: PreviewLoadState = .starting
    @State private var reloadToken = 0
    @State private var navigationToken = 0
    @State private var navigationCommand: PreviewNavigationCommand = .none
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var logShown = false
    @State private var selectingElement = false
    @State private var selectedElement: PreviewSelection?
    @State private var clearSelectionToken = 0
    /// So a px0 that will not serve is asked once, not on every failed load.
    @State private var reconnectTried: URL?
    @State private var addressText = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolbar
            Divider()
            if let served, !compact {
                servedStrip(served)
                Divider()
            }
            if !compact { contextLine }
            if let selectedElement {
                HStack {
                    Text("Selected \(selectedElement.tag): \(selectedElement.text)").lineLimit(2)
                    Spacer()
                    Button("Clear") { clearSelectionToken += 1; self.selectedElement = nil; onSelection(nil) }
                }.font(Typography.labelSmall).padding(.horizontal, Space.md)
            }
            Divider()

            PreviewWebHost(
                url: descriptor.url,
                trust: descriptor.trust,
                viewport: descriptor.viewport,
                reloadToken: reloadToken,
                navigationToken: navigationToken,
                navigationCommand: navigationCommand,
                selectingElement: selectingElement,
                clearSelectionToken: clearSelectionToken,
                onSelection: { payload, page in
                    let captured = payload.flatMap { PreviewSelection.capture($0, islandID: islandID,
                        projectPath: descriptor.projectPath, sourceDirectory: descriptor.recipe?.cwd, expectedURL: page, recipe: descriptor.recipe) }
                    selectedElement = captured
                    onSelection(captured)
                },
                onState: { state in
                    loadState = state
                    reconnectIfGone(state)
                    if case let .failed(reason) = state, descriptor.trust != .local { onPageFailed(reason) }
                },
                onHistoryChange: { back, forward in
                    canGoBack = back
                    canGoForward = forward
                },
                onURLChange: { url in
                    // Typing is never overwritten by navigation.
                    if !addressFocused { addressText = url.absoluteString }
                },
                onPageFinished: { url in
                    // No comparison: this closure can outlive its render; the board ignores an unchanged address.
                    if descriptor.trust == .browser { onNavigate(url) }
                },
                onPageText: { page in onPageLoaded(page) },
                islandID: islandID,
                browserScope: boardID?.uuidString
            )
            .frame(maxWidth: descriptor.viewport == .mobile ? 390 : .infinity,
                   maxHeight: .infinity,
                   alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if case let .failed(reason) = loadState, served?.status.isRunning ?? true {
                failurePanel(reason)
            }
        }
        .background(.background)
        .onAppear {
            if addressText.isEmpty { addressText = descriptor.url.absoluteString }
            requestReload()
        }
        .onChange(of: descriptor.url) { _, url in
            if !addressFocused { addressText = url.absoluteString }
        }
        .onChange(of: isActive) { _, active in
            guard !active else { return }
            selectedElement = nil
            clearSelectionToken += 1
            onSelection(nil)
        }
        // A new edit can reuse the same URL; its run identity changes, drags and status ticks do not.
        .onChange(of: descriptor.taskID) { _, _ in requestReload() }
        .onChange(of: served?.status.isRunning ?? false) { _, running in
            if running { requestReload() }
        }
    }

    /// Native SwiftUI only: nothing here reaches the page.
    private func servedStrip(_ served: ServedPreviewState) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                if served.status == .starting {
                    ProgressView().controlSize(.mini)
                }
                Text(served.note ?? served.status.stripText)
                    .font(Typography.labelSmall)
                    .foregroundStyle(served.status.isTrouble ? Palette.danger : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(served.note ?? served.status.stripText)
                Spacer(minLength: Space.md)
                if served.status.offersStop, served.note == nil {
                    Button("Stop", action: served.stop)
                }
                if served.status.offersRestart, served.note == nil {
                    Button("Restart", action: served.restart)
                }
                if let title = served.secondaryTitle, let action = served.secondary {
                    Button(title, action: action)
                }
                if served.status.offersStart {
                    Button(served.startTitle, action: served.start)
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(Typography.labelSmall)
            .accessibilityElement(children: .contain)

            if !served.logTail.isEmpty {
                DisclosureGroup("Recent log", isExpanded: $logShown) {
                    Text(served.logTail.suffix(8).joined(separator: "\n"))
                        .font(Typography.code)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(Typography.labelSmall)
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }

    private var toolbar: some View {
        HStack(spacing: Space.sm) {
            Button(action: { navigate(.back) }) {
                Image(systemName: "chevron.left")
            }
            .disabled(!canGoBack)
            .help("Back")

            Button(action: { navigate(.forward) }) {
                Image(systemName: "chevron.right")
            }
            .disabled(!canGoForward)
            .help("Forward")

            Button(action: requestReload) {
                Image(systemName: "arrow.clockwise")
            }
            .help("Reload preview")

            if descriptor.trust == .browser {
                addressBar
            } else if compact {
                compactTitle
            } else {
                stateLabel
            }
            if loadState.isFailure {
                Button("Retry", action: requestReload)
                    .font(Typography.labelSmall)
            }
            Spacer(minLength: Space.md)

            if let onWalkPullRequest {
                Button(action: onWalkPullRequest) {
                    Label("Walk me through it", systemImage: "figure.walk")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Bicycle walks you through this pull request")
            }

            if descriptor.trust == .local {
                Toggle("Select element", isOn: $selectingElement).toggleStyle(.button)
                    .help("Select a webpage element, then ask Bicycle to change it")
            }
            Picker("Viewport", selection: Binding(
                get: { descriptor.viewport },
                set: { value in onViewportChange(value) }
            )) {
                Text("Desktop").tag(PreviewViewport.desktop)
                Text("Mobile").tag(PreviewViewport.mobile)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 148)
            .help("Preview viewport")

            if compact, let served {
                if served.status.offersStop { Button("Stop", action: served.stop) }
                if served.status.offersRestart { Button("Restart", action: served.restart) }
                if served.status.offersStart { Button("Start", action: served.start) }
            }

            Button(action: openExternally) {
                Image(systemName: "safari")
            }
            .help("Open preview in browser")
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private var addressBar: some View {
        HStack(spacing: Space.xs) {
            if loadState.showsProgress {
                ProgressView().controlSize(.mini)
            } else if loadState.isFailure {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(Palette.danger)
            } else {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            TextField("Search or enter address", text: $addressText)
                .textFieldStyle(.plain)
                .font(Typography.labelSmall)
                .focused($addressFocused)
                .onSubmit {
                    addressFocused = false
                    onNavigate(PreviewBrowserURLPolicy.destination(forInput: addressText))
                }
        }
        .padding(.horizontal, Space.sm)
        .padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
        .frame(maxWidth: 420)
    }

    private var stateLabel: some View {
        HStack(spacing: Space.xs) {
            if loadState.showsProgress {
                ProgressView().controlSize(.mini)
            }
            Text(loadState.message)
                .font(Typography.labelSmall)
                .foregroundStyle(loadState.isFailure ? Palette.danger : .secondary)
                .lineLimit(1)
        }
        .accessibilityLabel(loadState.message)
    }

    @ViewBuilder
    private var compactTitle: some View {
        if let served, !served.status.isRunning {
            HStack(spacing: Space.xs) {
                if served.status == .starting { ProgressView().controlSize(.mini) }
                Text(served.status.stripText)
                    .font(Typography.labelSmall)
                    .foregroundStyle(served.status.isTrouble ? Palette.danger : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else if loadState == .ready {
            Text(descriptor.url.absoluteString)
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(descriptor.url.absoluteString)
        } else {
            stateLabel
        }
    }

    private var contextLine: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(descriptor.url.absoluteString)
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            if let context = projectContext {
                Text(context)
                    .font(Typography.labelSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
    }

    private var projectContext: String? {
        let project = descriptor.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        switch (project, descriptor.taskID) {
        case let (.some(project), .some(taskID)): return "Project \(project), task \(taskID)"
        case let (.some(project), .none): return project
        case let (.none, .some(taskID)): return taskID
        case (.none, .none): return nil
        }
    }

    private func requestReload() {
        reloadToken &+= 1
    }

    private func reconnectIfGone(_ state: PreviewLoadState) {
        if state == .ready { reconnectTried = nil }
        guard case let .failed(reason) = state, let reconnect, reconnectTried != descriptor.url else { return }
        reconnectTried = descriptor.url
        loadState = .starting
        Task { @MainActor in
            if await reconnect() {
                requestReload()
            } else {
                loadState = .failed(reason)
            }
        }
    }

    private func navigate(_ command: PreviewNavigationCommand) {
        navigationCommand = command
        navigationToken &+= 1
    }

    private func failurePanel(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Palette.danger)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(descriptor.trust == .local ? "Preview unavailable" : "This page didn’t open")
                    .font(Typography.label)
                Text(failureAdvice(reason))
                    .font(Typography.labelSmall)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.sm)
            if descriptor.trust != .local {
                Button("Open in browser", action: openExternally)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button("Retry", action: requestReload)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(Space.md)
        .background(Palette.danger.opacity(0.08))
    }

    private func failureAdvice(_ reason: String) -> String {
        switch descriptor.trust {
        case .local:
            return "\(reason). Start the local server, then retry."
        case .web, .browser:
            return reason.contains("HTTP")
                ? "\(reason). Sign in in the page above, or open it in your browser."
                : "\(reason). The page may need you to sign in — open it in your browser, where you’re already signed in."
        }
    }

    /// Only reachable through an explicit click; the same URL policy as WebKit applies.
    private func openExternally() {
        guard (try? descriptor.trust.validatedURL(descriptor.url)) != nil else { return }
        NSWorkspace.shared.open(descriptor.url)
    }
}

struct ServedPreviewState {
    let status: ServeStatus
    let logTail: [String]
    let stop: @MainActor () -> Void
    let restart: @MainActor () -> Void
    let start: @MainActor () -> Void
    var note: String? = nil
    var startTitle = "Start"
    var secondaryTitle: String? = nil
    var secondary: (@MainActor () -> Void)? = nil
}

extension ServeStatus {
    var stripText: String {
        switch self {
        case .starting: return "Starting…"
        case let .running(readyAfter):
            return "Running · ready in \(String(format: "%.1f", readyAfter)) s"
        case .notReady: return "Not answering yet"
        case .stopped: return "Stopped"
        case let .crashed(exitCode): return "Crashed (exit \(exitCode))"
        case let .failed(reason): return "Couldn't start: \(reason)"
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isTrouble: Bool {
        switch self {
        case .crashed, .failed, .notReady: return true
        default: return false
        }
    }

    var offersStop: Bool {
        switch self {
        case .starting, .running, .notReady: return true
        default: return false
        }
    }

    var offersRestart: Bool {
        switch self {
        case .running, .crashed, .notReady: return true
        default: return false
        }
    }

    var offersStart: Bool {
        switch self {
        case .stopped, .failed: return true
        default: return false
        }
    }
}

enum PreviewNavigationCommand {
    case none
    case back
    case forward
}

enum PreviewLoadState: Equatable {
    case starting
    case loading
    case ready
    case stopped
    case failed(String)

    var message: String {
        switch self {
        case .starting: return "Checking server…"
        case .loading: return "Loading…"
        case .ready: return "Ready"
        case .stopped: return "Stopped"
        case .failed(let reason): return "Couldn’t load: \(reason)"
        }
    }

    var showsProgress: Bool { self == .starting || self == .loading }
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct LoadedPreviewPage: Sendable, Equatable {
    let url: URL
    let title: String
    let text: String
    var status: Int? = nil
}

struct PreviewWebHost: NSViewRepresentable {
    let url: URL
    let trust: PreviewTrust
    let viewport: PreviewViewport
    let reloadToken: Int
    let navigationToken: Int
    let navigationCommand: PreviewNavigationCommand
    var selectingElement: Bool = false
    var clearSelectionToken: Int = 0
    var onSelection: ([String: String]?, URL) -> Void = { _, _ in }
    let onState: (PreviewLoadState) -> Void
    let onHistoryChange: (Bool, Bool) -> Void
    var onURLChange: (URL) -> Void = { _ in }
    var onPageFinished: (URL) -> Void = { _ in }
    var onPageText: (LoadedPreviewPage) -> Void = { _ in }
    var islandID: String = ""
    var browserScope: String? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(trust: trust, onState: onState, onHistoryChange: onHistoryChange,
                    onSelection: onSelection, onURLChange: onURLChange, onPageFinished: onPageFinished,
                    onPageText: onPageText)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // A browser tab keeps a persistent store so sign-ins survive; local and web previews stay ephemeral.
        configuration.websiteDataStore = trust == .browser ? CanvasWebDataStore.shared : .nonPersistent()
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        if trust == .local {
            configuration.userContentController.add(context.coordinator, contentWorld: Coordinator.selectionWorld, name: "previewSelection")
            configuration.userContentController.addUserScript(WKUserScript(source: PreviewSelectionScript.source,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Coordinator.selectionWorld))
            // px0 keeps no setting for its inspector; `right-hidden` is what its ⌘J toggle sets.
            configuration.userContentController.addUserScript(WKUserScript(source: """
                if (document.getElementById('btn-open-right')) document.body.classList.add('right-hidden');
                """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        // Own content world so page scripts cannot see the tools; installed first so the submit gate listens first.
        if trust == .browser {
            BrowserPageDriver.install(in: configuration.userContentController)
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        if trust == .browser, let scope = browserScope, !islandID.isEmpty {
            let driver = BrowserPageDriver(id: islandID, webView: webView)
            BrowserTabRegistry.shared.register(driver, scope: scope)
            context.coordinator.pageDriver = driver
        }
        // Identifies as Safari so sites gating on user agent serve the desktop page; WebKit's default omits the token.
        if trust == .browser {
            webView.customUserAgent = PreviewWebHost.safariUserAgent
        }
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.webView = webView
        return webView
    }

    static var safariUserAgent: String { BrowserPageDriver.safariUserAgent }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onSelection = onSelection
        context.coordinator.onPageFinished = onPageFinished
        context.coordinator.onPageText = onPageText
        context.coordinator.load(url: url, viewport: viewport, token: reloadToken)
        context.coordinator.navigate(navigationCommand, token: navigationToken)
        context.coordinator.setSelectionMode(selectingElement, clearToken: clearSelectionToken)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        if coordinator.trust == .local {
            nsView.configuration.userContentController.removeScriptMessageHandler(forName: "previewSelection", contentWorld: Coordinator.selectionWorld)
        }
        if let driver = coordinator.pageDriver {
            BrowserTabRegistry.shared.unregister(id: driver.id, driver: driver)
            coordinator.pageDriver = nil
        }
        coordinator.stop()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        static let selectionWorld = WKContentWorld.world(name: "CanvasPreviewSelection")
        var onSelection: ([String: String]?, URL) -> Void
        private var selectingElement = false
        private var clearToken: Int?
        weak var webView: WKWebView?
        var pageDriver: BrowserPageDriver?
        private(set) var currentState: PreviewLoadState = .starting

        let trust: PreviewTrust
        private let onState: (PreviewLoadState) -> Void
        private let onHistoryChange: (Bool, Bool) -> Void
        private let onURLChange: (URL) -> Void
        var onPageFinished: (URL) -> Void
        var onPageText: (LoadedPreviewPage) -> Void
        private var generation = 0
        private var lastRequest: (url: URL, token: Int)?
        private var lastNavigationToken: Int?
        private var activeNavigation: WKNavigation?
        private let retiredNavigations = NSHashTable<WKNavigation>.weakObjects()
        private var awaitingPreflight = false
        private var preflight: LocalPreviewProbe?
        private var heartbeat: LocalPreviewProbe?

        init(
            trust: PreviewTrust,
            onState: @escaping (PreviewLoadState) -> Void,
            onHistoryChange: @escaping (Bool, Bool) -> Void,
            onSelection: @escaping ([String: String]?, URL) -> Void = { _, _ in },
            onURLChange: @escaping (URL) -> Void = { _ in },
            onPageFinished: @escaping (URL) -> Void = { _ in },
            onPageText: @escaping (LoadedPreviewPage) -> Void = { _ in }
        ) {
            self.onSelection = onSelection
            self.trust = trust
            self.onState = onState
            self.onHistoryChange = onHistoryChange
            self.onURLChange = onURLChange
            self.onPageFinished = onPageFinished
            self.onPageText = onPageText
        }

        func setSelectionMode(_ enabled: Bool, clearToken: Int) {
            selectingElement = enabled
            guard trust == .local else { return }
            webView?.evaluateJavaScript("globalThis.canvasSelectElement?.(\(enabled ? "true" : "false"))", in: nil, in: Self.selectionWorld, completionHandler: nil)
            if self.clearToken != clearToken {
                self.clearToken = clearToken
                webView?.evaluateJavaScript("globalThis.canvasClearSelection?.()", in: nil, in: Self.selectionWorld, completionHandler: nil)
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard trust == .local, message.name == "previewSelection", message.frameInfo.isMainFrame,
                  let page = webView?.url, (try? PreviewTrust.local.validatedURL(page)) != nil,
                  let body = message.body as? [String: String] else { return }
            onSelection(body["clear"] == "true" ? nil : body, page)
        }

        private func clearSelectedElement() {
            if let page = webView?.url ?? lastRequest?.url { onSelection(nil, page) }
        }

        func load(url: URL, viewport: PreviewViewport, token: Int) {
            guard lastRequest?.url != url || lastRequest?.token != token else { return }
            clearSelectedElement()
            lastRequest = (url, token)
            generation &+= 1
            let requestGeneration = generation
            preflight?.cancel()
            heartbeat?.cancel()
            if let activeNavigation { retiredNavigations.add(activeNavigation) }
            activeNavigation = nil
            awaitingPreflight = true
            webView?.stopLoading()
            activeNavigation = nil
            onHistoryChange(false, false)

            guard (try? trust.validatedURL(url)) != nil else {
                publish(.failed("This preview URL is not approved"), generation: requestGeneration)
                return
            }

            publish(.starting, generation: requestGeneration)
            // The preflight only tells a stopped dev server from a broken page; public sites load straight away.
            guard trust == .local else {
                awaitingPreflight = false
                startLoad(url: url, generation: requestGeneration)
                return
            }
            preflight = LocalPreviewProbe(url: url, trust: trust) { [weak self] result in
                guard let self, self.generation == requestGeneration else { return }
                self.awaitingPreflight = false
                switch result {
                case .success:
                    self.startLoad(url: url, generation: requestGeneration)
                case .failure(let reason):
                    self.publish(.failed(reason), generation: requestGeneration)
                }
            }
            preflight?.start()
        }

        private func startLoad(url: URL, generation requestGeneration: Int) {
            publish(.loading, generation: requestGeneration)
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 8
            )
            request.httpMethod = "GET"
            activeNavigation = webView?.load(request)
        }

        func stop() {
            clearSelectedElement()
            generation &+= 1
            preflight?.cancel()
            heartbeat?.cancel()
            preflight = nil
            heartbeat = nil
            activeNavigation = nil
            awaitingPreflight = false
            webView?.stopLoading()
            currentState = .stopped
            onState(.stopped)
        }

        func navigate(_ command: PreviewNavigationCommand, token: Int) {
            guard lastNavigationToken != token else { return }
            lastNavigationToken = token
            switch command {
            case .none: break
            case .back:
                guard webView?.canGoBack == true else { return }
                heartbeat?.cancel()
                activeNavigation = webView?.goBack()
                publish(.loading, generation: generation)
            case .forward:
                guard webView?.canGoForward == true else { return }
                heartbeat?.cancel()
                activeNavigation = webView?.goForward()
                publish(.loading, generation: generation)
            }
        }

        private func publish(_ state: PreviewLoadState, generation expected: Int) {
            guard generation == expected else { return }
            currentState = state
            onState(state)
        }

        private var rejectedStatus: Int?
        private var mainFrameStatus: Int?

        private static func rejectionReason(_ status: Int) -> String {
            switch status {
            case 401, 403: return "The site needs you to sign in (HTTP \(status))"
            case 404: return "Page not found, or private and needing sign-in (HTTP 404)"
            default: return "The site refused the page (HTTP \(status))"
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageDriver?.pageLoaded()
            guard navigation === activeNavigation else { return }
            if let status = rejectedStatus {
                rejectedStatus = nil
                // The site's error page is not read; the failure line is what a pasted link's content says.
                Trace.line("preview page not read url=\(webView.url?.absoluteString ?? "-") status=\(status)")
                publish(.failed(Self.rejectionReason(status)), generation: generation)
                return
            }
            publish(.ready, generation: generation)
            if trust == .local {
                // Again after load: the document-end script alone left the inspector open.
                webView.evaluateJavaScript("""
                    (() => { if (!document.getElementById('btn-open-right')) return 'not px0';
                      document.body.classList.add('right-hidden'); return document.body.className; })()
                    """) { result, error in
                    Trace.line("preview px0 right panel result=\(String(describing: result)) error=\(String(describing: error))")
                }
            }
            setSelectionMode(selectingElement, clearToken: clearToken ?? 0)
            reportHistory()
            if let url = webView.url { onURLChange(url) }
            followPage(webView.url)
            readPageText(webView)
            scheduleHeartbeat(for: generation)
        }

        /// Read in Canvas's own content world so page scripts cannot see the call. Local previews are not read.
        private func readPageText(_ webView: WKWebView) {
            guard trust != .local, let page = webView.url,
                  (try? trust.validatedURL(page)) != nil else { return }
            let expected = generation
            let status = mainFrameStatus
            webView.evaluateJavaScript(
                "({ title: document.title || '', text: document.body ? document.body.innerText : '' })",
                in: nil, in: .defaultClient
            ) { [weak self] result in
                guard let self, self.generation == expected,
                      case let .success(value) = result, let fields = value as? [String: Any] else { return }
                let text = (fields["text"] as? String) ?? ""
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                self.onPageText(LoadedPreviewPage(url: page, title: (fields["title"] as? String) ?? "", text: text,
                                                  status: status))
            }
        }

        /// Recorded as the last request first, so the following descriptor update is a no-op, not a reload.
        private func followPage(_ page: URL?) {
            guard trust == .browser, let page, let last = lastRequest,
                  let validated = try? trust.validatedURL(page), validated != last.url else { return }
            lastRequest = (validated, last.token)
            onPageFinished(validated)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            clearSelectedElement()
            guard !awaitingPreflight, let navigation,
                  !retiredNavigations.contains(navigation), let target = webView.url,
                  let source = lastRequest?.url,
                  trust.allowsNavigation(from: source, to: target)
            else { return }
            // A same-origin link or form submit is not returned from `load`, so it gets its identity here.
            if let activeNavigation, activeNavigation !== navigation {
                retiredNavigations.add(activeNavigation)
            }
            heartbeat?.cancel()
            activeNavigation = navigation
            publish(.loading, generation: generation)
            onURLChange(target)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard navigation === activeNavigation else { return }
            publish(.failed(error.localizedDescription), generation: generation)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            guard navigation === activeNavigation else { return }
            publish(.failed(error.localizedDescription), generation: generation)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard !navigationAction.shouldPerformDownload,
                  let source = lastRequest?.url,
                  let target = navigationAction.request.url,
                  trust.allowsNavigation(from: source, to: target)
            else {
                // A link that leaves the preview's site opens in the browser.
                if navigationAction.navigationType == .linkActivated,
                   let target = navigationAction.request.url {
                    openOutside(target, via: "link")
                }
                decisionHandler(.cancel)
                return
            }
            // Imports the user's existing sign-in for the host before the first main-frame load (opt-in).
            if trust == .browser, navigationAction.targetFrame?.isMainFrame ?? true,
               let host = target.host, BrowserTabPrefs.importPending(forHost: host) {
                let requestGeneration = generation
                Task { @MainActor [weak self] in
                    await BrowserTabPrefs.importDefaultBrowserCookiesIfNeeded(forHost: host)
                    decisionHandler(self?.generation == requestGeneration ? .allow : .cancel)
                }
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
        ) {
            let response = navigationResponse.response as? HTTPURLResponse
            let disposition = response?.value(forHTTPHeaderField: "Content-Disposition")?.localizedCaseInsensitiveContains("attachment") == true
            let status = response?.statusCode ?? 200
            guard navigationResponse.canShowMIMEType, !disposition else {
                decisionHandler(.cancel); return
            }
            // Only a local dev server's error is a failure; a web page's 4xx/5xx is the site's own page and is rendered.
            if trust == .local && status >= 400 {
                decisionHandler(.cancel); return
            }
            rejectedStatus = trust == .web && (400..<500).contains(status)
                && navigationResponse.isForMainFrame ? status : nil
            if navigationResponse.isForMainFrame { mainFrameStatus = response?.statusCode }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // The island has no second window: show the target in the island if allowed, else open it in the browser.
            guard let target = navigationAction.request.url else { return nil }
            if let source = lastRequest?.url, trust.allowsNavigation(from: source, to: target) {
                Trace.line("preview link opened in island trust=\(trust.rawValue) via=new-window url=\(target.absoluteString)")
                webView.load(navigationAction.request)
                return nil
            }
            openOutside(target, via: "new-window")
            return nil
        }

        private func openOutside(_ target: URL, via: String) {
            ExternalLinkOpener.open(target, surface: "preview", via: via, detail: "trust=\(trust.rawValue)")
        }

        func webView(
            _ webView: WKWebView,
            runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo
        ) async -> [URL]? {
            nil
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo
        ) async {}

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo
        ) async -> Bool {
            false
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo
        ) async -> String? {
            nil
        }

        func webView(
            _ webView: WKWebView,
            respondTo challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            (challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        private func scheduleHeartbeat(for expectedGeneration: Int) {
            heartbeat?.cancel()
            let url = lastRequest?.url
            guard trust == .local, let url else { return }
            let probe = LocalPreviewProbe(url: url, trust: trust) { [weak self] result in
                guard let self, self.generation == expectedGeneration else { return }
                switch result {
                case .success:
                    self.scheduleHeartbeat(for: expectedGeneration)
                case .failure:
                    self.publish(.failed("The local server stopped responding"), generation: expectedGeneration)
                }
            }
            heartbeat = probe
            probe.start(after: 10)
        }

        private func reportHistory() {
            onHistoryChange(webView?.canGoBack == true, webView?.canGoForward == true)
        }
    }
}

/// Redirects are accepted only when the core policy approves their destination.
@MainActor
private final class LocalPreviewProbe: NSObject, URLSessionTaskDelegate {
    enum Result { case success; case failure(String) }

    private let url: URL
    private let trust: PreviewTrust
    private let completion: (Result) -> Void
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completed = false

    init(url: URL, trust: PreviewTrust = .local, completion: @escaping (Result) -> Void) {
        self.url = url
        self.trust = trust
        self.completion = completion
    }

    func start(after delay: TimeInterval = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.completed else { return }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCredentialStorage = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
            self.session = session
            var request = URLRequest(url: self.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            request.httpMethod = "HEAD"
            self.task = session.dataTask(with: request) { [weak self] _, response, error in
                Task { @MainActor in
                    guard let self, !self.completed else { return }
                    guard error == nil, let response = response as? HTTPURLResponse else {
                        self.finish(.failure("The local server is not responding"))
                        return
                    }
                    if (200 ... 399).contains(response.statusCode)
                        || response.statusCode == 405 || response.statusCode == 501 {
                        self.finish(.success)
                    } else {
                        self.finish(.failure("The local server returned HTTP \(response.statusCode)"))
                    }
                }
            }
            self.task?.resume()
        }
    }

    func cancel() {
        completed = true
        task?.cancel()
        session?.invalidateAndCancel()
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        Task { @MainActor in
            guard !completed, let destination = request.url,
                  trust.allowsNavigation(from: url, to: destination)
            else {
                completionHandler(nil)
                finish(.failure("The preview redirected to an unapproved URL"))
                return
            }
            completionHandler(request)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    nonisolated func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    private func finish(_ result: Result) {
        guard !completed else { return }
        completed = true
        task?.cancel()
        session?.finishTasksAndInvalidate()
        completion(result)
    }
}
