import AppKit
import Base
import Compose
import Stage
import SwiftUI
import WebKit

/// Narrower than granting WebKit file access: an island may read only its bundled page directory.
final class CanvasMediaSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        if let url = urlSchemeTask.request.url, url.scheme == "canvas-media", url.host == "figure" {
            serveFigure(url, urlSchemeTask)
            return
        }
        guard let url = urlSchemeTask.request.url,
              url.scheme == "canvas-media",
              let jobID = url.host,
              let asset = CanvasVideoRenderer.assetURL(jobID: jobID, name: url.lastPathComponent)
        else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        do {
            let data = try Data(contentsOf: asset)
            let response = URLResponse(url: url, mimeType: "video/mp4", expectedContentLength: data.count,
                                       textEncodingName: nil)
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    /// Accepts only a board id, one figures folder and one `.png`, each a single path component; refuses anything else.
    static func figureFile(_ url: URL) -> URL? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 3, UUID(uuidString: parts[0]) != nil,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }),
              parts[2].lowercased().hasSuffix(".png"),
              let root = DocumentSourceStore.defaultRoot else { return nil }
        let file = root.appendingPathComponent(parts[0], isDirectory: true)
            .appendingPathComponent("figures", isDirectory: true)
            .appendingPathComponent(parts[1], isDirectory: true)
            .appendingPathComponent(parts[2])
        return file.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path) ? file : nil
    }

    private func serveFigure(_ url: URL, _ task: WKURLSchemeTask) {
        guard let file = Self.figureFile(url), let data = try? Data(contentsOf: file) else {
            Trace.line("source figure not served url=\(url.absoluteString)")
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "image/png",
                                                      "Content-Length": String(data.count),
                                                      "Access-Control-Allow-Origin": "*"])
            ?? URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil)
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
}

/// WKWebView host for every web island. Lifecycle lives in `IslandHostModel`; outbound messages go through an `IslandPageBridge` because the model is built before any web view exists.
struct IslandWebHost: NSViewRepresentable {
    var zoom: CGFloat
    var focused: Bool
    /// Owned by the caller so its queue, readiness and last snapshot survive a mount/unmount cycle.
    var host: IslandHostModel
    var bridge: IslandPageBridge
    var label: String
    var about: String
    var islandID: String
    var descriptor: WebIslandDescriptor
    var webURL: URL?
    var onURLChange: ((String) -> Void)?
    var replayBoard = false

    /// SwiftUI re-runs `updateNSView` when this changes; `IslandHostModel.send` queues the theme until the page is ready.
    @Environment(\.colorScheme) private var colorScheme
    /// A Settings change re-runs `updateNSView`, so islands already open switch layout too.
    @AppStorage(DiagramComparisonLayout.storageKey) private var comparisonLayout = DiagramComparisonLayout.split

    func makeCoordinator() -> Coordinator {
        Coordinator(
            model: host, bridge: bridge, islandID: islandID, descriptor: descriptor,
            webURL: webURL, onURLChange: onURLChange, replayBoard: replayBoard
        )
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.apply(
            zoom: zoom, focused: focused, dark: colorScheme == .dark, layout: comparisonLayout,
            label: label, about: about
        )
    }

    /// Release the bridge and reset the model together, so the next `send` queues instead of posting at a dead web view.
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.releaseFromViewTree()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let container = NSView()

        let model: IslandHostModel

        private let bridge: IslandPageBridge
        private let islandID: String
        private let descriptor: WebIslandDescriptor
        private let webURL: URL?
        private let onURLChange: ((String) -> Void)?
        private var lastReportedURL: String?
        /// The wrapper page's own URL is never reported.
        private var playsYouTubeEmbed = false
        private var webView: WKWebView?
        private let imageView: NSImageView = {
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyUpOrDown
            return view
        }()
        private lazy var placardView: NSHostingView<IslandPlacardView> = {
            let view = NSHostingView(rootView: IslandPlacardView(
                label: "", about: "", zoom: 1, canvasSize: .zero
            ))
            return view
        }()

        private var placardLabel = ""
        private var placardAbout = ""
        private var placardZoom: CGFloat = 1

        private var wantsLive = false
        /// Without it the first cold `apply` short-circuits on `live != wantsLive` and the container stays empty.
        private var applied = false
        private var snapshotCounter = 0
        private var lastSentLook: (dark: Bool, layout: DiagramComparisonLayout)?
        private let replayBoard: Bool

        init(
            model: IslandHostModel,
            bridge: IslandPageBridge,
            islandID: String,
            descriptor: WebIslandDescriptor,
            webURL: URL?,
            onURLChange: ((String) -> Void)?,
            replayBoard: Bool = false
        ) {
            self.replayBoard = replayBoard
            self.model = model
            self.bridge = bridge
            self.islandID = islandID
            self.descriptor = descriptor
            self.webURL = webURL
            self.onURLChange = onURLChange
            super.init()
            bridge.attach(self)
        }

        func releaseFromViewTree() {
            bridge.detach(self)
            teardownWebView()
        }

        // MARK: Mount policy

        func apply(zoom: CGFloat, focused: Bool, dark: Bool, layout: DiagramComparisonLayout, label: String, about: String) {
            applyLook(dark: dark, layout: layout)
            let placardChanged = placardLabel != label || placardAbout != about || placardZoom != zoom
            placardLabel = label
            placardAbout = about
            placardZoom = zoom

            let level = IslandHostModel.detailLevel(
                zoom: zoom, focused: focused, hasSnapshot: model.lastSnapshotDataURL != nil
            )
            let live = level == .live
            // The placard/snapshot split can flip while `live` stays false, so a cold re-apply still redraws.
            let coldViewChanged = !live && level != lastColdLevel
            if placardChanged, !live, level == lastColdLevel, level == .placard {
                updatePlacardContent()
            }
            guard !applied || live != wantsLive || coldViewChanged
                    || (live && webView == nil) else { return }
            applied = true
            wantsLive = live
            lastColdLevel = live ? nil : level
            if live {
                Trace.line("island page: mount live (focused=\(focused) zoom=\(zoom))")
                mountLive()
            } else {
                Trace.line("island page: go cold as \(level) (zoom=\(zoom))")
                goCold(showingPlacard: level == .placard)
            }
        }

        private var lastColdLevel: IslandDetailLevel?

        /// The theme message also carries the comparison layout, so either change resends it.
        private func applyLook(dark: Bool, layout: DiagramComparisonLayout) {
            guard lastSentLook?.dark != dark || lastSentLook?.layout != layout else { return }
            lastSentLook = (dark, layout)
            model.send(.setTheme(dark: dark))
        }

        private func mountLive() {
            imageView.removeFromSuperview()
            placardView.removeFromSuperview()
            let webView = ensureWebView()
            if webView.superview !== container {
                webView.frame = container.bounds
                webView.autoresizingMask = [.width, .height]
                container.addSubview(webView)
            }
            if model.state == .unloaded {
                switch descriptor.source {
                case .bundle:
                    loadBundle(into: webView)
                case .externalURL:
                    loadExternalURL(into: webView)
                }
            }
        }

        /// Snapshot while the page is alive, then destroy the WKWebView (~65–95 MB back per island).
        private func goCold(showingPlacard: Bool) {
            guard webView != nil else {
                showCold(placard: showingPlacard)
                return
            }
            snapshotCounter += 1
            let requestID = "cold-\(snapshotCounter)"
            Trace.line(
                "island page: go cold, snapshot requested id=\(requestID) state=\(model.state)"
            )
            model.requestSnapshot(requestID: requestID) { [weak self] _ in
                guard let self, !self.wantsLive else { return }
                self.showCold(placard: showingPlacard)
                self.teardownWebView()
            }
            // A page that never became ready cannot answer a snapshot request; tear down now.
            if model.state != .ready && model.state != .snapshotted {
                showCold(placard: showingPlacard)
                teardownWebView()
            }
        }

        /// The placard also stands in when no snapshot has ever resolved; an empty rectangle would look like a bug.
        private func showCold(placard: Bool) {
            guard !placard, let dataURL = model.lastSnapshotDataURL else {
                imageView.removeFromSuperview()
                updatePlacardContent()
                if placardView.superview !== container {
                    placardView.frame = container.bounds
                    placardView.autoresizingMask = [.width, .height]
                    container.addSubview(placardView)
                }
                return
            }
            placardView.removeFromSuperview()
            imageView.image = Self.image(fromDataURL: dataURL)
            if imageView.superview !== container {
                imageView.frame = container.bounds
                imageView.autoresizingMask = [.width, .height]
                container.addSubview(imageView)
            }
        }

        /// The host is never told the island's canvas frame, so it divides the screen frame by the zoom.
        private func updatePlacardContent() {
            let width = placardZoom > 0 ? container.bounds.width / placardZoom : container.bounds.width
            let height = placardZoom > 0 ? container.bounds.height / placardZoom : container.bounds.height
            placardView.rootView = IslandPlacardView(
                label: placardLabel,
                about: placardAbout,
                zoom: placardZoom,
                canvasSize: CGSize(width: width, height: height)
            )
        }

        private func teardownWebView() {
            guard let webView else { return }
            webView.configuration.userContentController
                .removeScriptMessageHandler(forName: descriptor.handlerName)
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
            self.webView = nil
            model.reset()
        }

        // MARK: WKWebView construction (the probe's spec, verbatim)

        private func ensureWebView() -> WKWebView {
            if let webView { return webView }

            let configuration = WKWebViewConfiguration()
            // Without this WebKit's Networking process fetches the Safe Browsing dataset even for a file:// load.
            configuration.preferences.isFraudulentWebsiteWarningEnabled = false
            // Only the browser-tab island uses the persistent store, so logins survive restarts.
            if descriptor.source == .externalURL {
                configuration.websiteDataStore = CanvasWebDataStore.shared
            }
            configuration.setURLSchemeHandler(CanvasMediaSchemeHandler(), forURLScheme: "canvas-media")
            // The proxy breaks the content controller's retain cycle on this coordinator.
            configuration.userContentController.add(
                WeakScriptMessageHandler(target: self), name: descriptor.handlerName
            )

            let webView = WKWebView(frame: container.bounds, configuration: configuration)
            webView.navigationDelegate = self
            webView.uiDelegate = self
            // The page draws no background so the glass card shows through; `drawsBackground` has no public setter on macOS.
            webView.setValue(false, forKey: "drawsBackground")
            webView.underPageBackgroundColor = .clear
            self.webView = webView
            #if DEBUG
            ScenarioWebViews.register(webView, islandID: islandID)
            #endif
            return webView
        }

        private func loadBundle(into webView: WKWebView) {
            // Package.swift `.copy("Resources/<bundleName>")` ships this directory intact.
            let name = descriptor.bundleName
            guard let bundleDirectory = CanvasResources.bundle.url(
                forResource: name, withExtension: nil
            ) else {
                model.handleLoadFailed(reason: "\(name) bundle missing from \(CanvasResources.bundleName)")
                return
            }
            let indexURL = bundleDirectory.appendingPathComponent("index.html")
            Trace.line("island page: loading \(indexURL.path)")
            model.beginLoad()
            // Read access to the bundle directory is the only file-access provision needed.
            webView.loadFileURL(indexURL, allowingReadAccessTo: bundleDirectory)
        }

        /// Only `http`/`https`; any other scheme is refused, as the navigation delegate does.
        private func loadExternalURL(into webView: WKWebView) {
            guard let url = webURL, Self.isWebScheme(url) else {
                model.handleLoadFailed(
                    reason: "web-view island has no http/https URL (\(webURL?.absoluteString ?? "nil"))"
                )
                return
            }
            Trace.line("island page: loading web view id=\(islandID) \(url.absoluteString)")
            model.beginLoad()
            // A YouTube embed plays only with a referrer, so it loads inside a wrapper page with an https base URL.
            if let html = YouTubeEmbed.wrapperHTML(for: url) {
                playsYouTubeEmbed = true
                webView.loadHTMLString(html, baseURL: YouTubeEmbed.origin)
                return
            }
            reportURL(url.absoluteString)
            webView.load(URLRequest(url: url))
        }

        static func isWebScheme(_ url: URL) -> Bool {
            switch url.scheme?.lowercased() {
            case "http", "https": return true
            default: return false
            }
        }

        private func reportURL(_ urlString: String) {
            guard lastReportedURL != urlString else { return }
            lastReportedURL = urlString
            onURLChange?(urlString)
        }

        // MARK: Outbound (model → page)

        /// Called by the model only after the page says ready, except `exportSnapshot`, which awaits a Promise via `callAsyncJavaScript`.
        fileprivate func deliver(_ message: IslandOutbound) {
            guard let webView else { return }
            switch message {
            case .updateScene(let elementsJSON, let appState):
                // User text is never spliced in as code: encode once more as a JSON string literal (U+2028/9 escaped too).
                guard let literal = Self.javaScriptStringLiteral(elementsJSON) else { return }
                Trace.line("island page: deliver updateScene \(elementsJSON.utf8.count) byte(s)")
                let appStateLiteral = (appState.flatMap { try? JSONEncoder().encode($0) })
                    .flatMap { String(data: $0, encoding: .utf8) }
                    .flatMap { Self.javaScriptStringLiteral($0) } ?? "null"
                // Excalidraw's `updateScene` wants `{ elements }`; wrap a bare elements array here, pass an object through.
                webView.evaluateJavaScript(
                    """
                    (function () {
                      var scene = JSON.parse(\(literal));
                      var appStateJSON = \(appStateLiteral);
                      var payload = Array.isArray(scene) ? { elements: scene } : scene;
                      if (appStateJSON) {
                        payload.appState = JSON.parse(appStateJSON);
                      }
                      window.islandAPI.updateScene(payload);
                    })();
                    """,
                    completionHandler: { _, error in
                        if let error {
                            Trace.line(
                                "island page: updateScene evaluateJavaScript error — \(error.localizedDescription)"
                            )
                        }
                    }
                )

            case .exportSnapshot(let requestID):
                webView.callAsyncJavaScript(
                    "return await window.islandAPI.exportSnapshot();",
                    arguments: [:],
                    in: nil,
                    in: .page
                ) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let value):
                        guard let dataURL = value as? String else {
                            Trace.line(
                                "island page: snapshot failed id=\(requestID) — page returned a non-string"
                            )
                            return
                        }
                        Trace.line(
                            "island page: snapshot received id=\(requestID) bytes=\(dataURL.utf8.count)"
                        )
                        self.model.handle(inbound: .snapshot(requestID: requestID, dataURL: dataURL))
                    case .failure(let error):
                        Trace.line(
                            "island page: snapshot failed id=\(requestID) — \(error.localizedDescription)"
                        )
                    }
                }

            case .setDocument(let text, let streaming):
                guard let literal = Self.javaScriptStringLiteral(text) else { return }
                Trace.line(
                    "island page: setDocument id=\(islandID) bytes=\(text.utf8.count)"
                        + " streaming=\(streaming)"
                )
                webView.evaluateJavaScript(
                    "window.islandAPI.setDocument(\(literal), \(streaming ? "true" : "false"));",
                    completionHandler: { _, error in
                        if let error {
                            Trace.line(
                                "island page: setDocument evaluateJavaScript error — \(error.localizedDescription)"
                            )
                        }
                    }
                )

            case .setScenarioValues(let states):
                guard let data = try? JSONEncoder().encode(states),
                      let json = String(data: data, encoding: .utf8) else { return }
                webView.evaluateJavaScript("window.islandAPI.setScenarioValues?.(\(json));")

            case .setFrame(let statementID, let index):
                guard let literal = Self.javaScriptStringLiteral(statementID) else { return }
                webView.evaluateJavaScript(
                    "window.islandAPI.setFrame?.(\(literal), \(index));",
                    completionHandler: { _, error in
                        if let error {
                            Trace.line(
                                "island page: setFrame evaluateJavaScript error — \(error.localizedDescription)"
                            )
                        }
                    }
                )

            case .holdLoop(let statementID):
                guard let literal = Self.javaScriptStringLiteral(statementID) else { return }
                webView.evaluateJavaScript(
                    "window.islandAPI.holdLoop?.(\(literal));",
                    completionHandler: { _, error in
                        if let error {
                            Trace.line(
                                "island page: holdLoop evaluateJavaScript error — \(error.localizedDescription)"
                            )
                        }
                    }
                )

            case .revealAnchor(let id):
                guard let literal = Self.javaScriptStringLiteral(id) else { return }
                webView.evaluateJavaScript(
                    "window.islandAPI.revealAnchor?.(\(literal));",
                    completionHandler: { result, error in
                        let found = (result as? Bool) ?? ((result as? NSNumber)?.boolValue ?? false)
                        Trace.line("presentation-skills: reveal anchor=\(id) found=\(found)"
                                   + (error.map { " error=\($0.localizedDescription)" } ?? ""))
                    }
                )

            case .show(let blockID, let emphasis, let keep, let label):
                // A separate call from any setDocument: React renders asynchronously, so a show in the same tick finds no block.
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else {
                    Trace.line("island page: show dropped id=\(islandID) — block id would not encode")
                    return
                }
                Trace.line(
                    "island page: show id=\(islandID) block=\(blockID) emphasis=\(emphasis.rawValue)"
                        + (keep ? " keep=true" : "") + (label.map { " label_chars=\($0.count)" } ?? "")
                )
                webView.evaluateJavaScript(
                    script,
                    completionHandler: { [islandID] result, error in
                        // true = shown, false = the page holds it (show.js), nil = no `islandAPI.show`.
                        if let error {
                            Trace.line(
                                "island page: show result id=\(islandID) block=\(blockID) error — \(error.localizedDescription)"
                            )
                        } else {
                            Trace.line(
                                "island page: show result id=\(islandID) block=\(blockID) returned=\(result.map { "\($0)" } ?? "nil")"
                            )
                        }
                    }
                )

            case .showMany(let blockIDs, let emphasis, let keep, let label):
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else {
                    Trace.line("island page: show dropped id=\(islandID) — block ids would not encode")
                    return
                }
                Trace.line(
                    "island page: show id=\(islandID) blocks=\(blockIDs.joined(separator: ",")) emphasis=\(emphasis.rawValue)"
                        + (keep ? " keep=true" : "") + (label.map { " label_chars=\($0.count)" } ?? "")
                )
                webView.evaluateJavaScript(
                    script,
                    completionHandler: { [islandID] result, error in
                        Trace.line(
                            "island page: show result id=\(islandID) blocks=\(blockIDs.count)"
                                + (error.map { " error — \($0.localizedDescription)" }
                                   ?? " returned=\(result.map { "\($0)" } ?? "nil")")
                        )
                    }
                )

            case .showInPlace(let blockID):
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else {
                    Trace.line("island page: show dropped id=\(islandID) — block id would not encode")
                    return
                }
                Trace.line("island page: show in place id=\(islandID) block=\(blockID) glow=true")
                webView.evaluateJavaScript(script, completionHandler: nil)

            case .codeLine(let line):
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else { return }
                Trace.line("island page: codeLine id=\(islandID) line=\(line.map(String.init) ?? "none")")
                webView.evaluateJavaScript(script, completionHandler: nil)

            case .walkCamera(let hold, let blockIDs):
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else { return }
                Trace.line("island page: walkCamera id=\(islandID) hold=\(hold) blocks=\(blockIDs.count)")
                webView.evaluateJavaScript(script, completionHandler: nil)

            case .markFrame(let mark):
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else {
                    Trace.line("island page: markFrame dropped id=\(islandID) — would not encode")
                    return
                }
                Trace.line("island page: markFrame id=\(islandID) statement=\(mark.statementID) frame=\(mark.frame + 1)"
                           + " nodes=\(mark.nodes.count) edges=\(mark.edges.count) readouts=\(mark.readouts.count)"
                           + " carries=\(mark.carries) label=\(mark.label != nil) adds=\(mark.adds)")
                webView.evaluateJavaScript(script, completionHandler: { [islandID] result, error in
                    if let error {
                        Trace.line("island page: markFrame id=\(islandID) error — \(error.localizedDescription)")
                    } else if (result as? Bool) == false {
                        Trace.line("island page: markFrame id=\(islandID) refused by the page")
                    }
                })

            case .clearFrameMarks(let statementID):
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else { return }
                Trace.line("island page: clearFrameMarks id=\(islandID) statement=\(statementID ?? "all")")
                webView.evaluateJavaScript(script, completionHandler: nil)

            case .clearShow:
                Trace.line("island page: clearShow id=\(islandID)")
                webView.evaluateJavaScript(
                    message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) ?? "window.islandAPI.clearShow?.();",
                    completionHandler: { [islandID] _, error in
                        if let error {
                            Trace.line(
                                "island page: clearShow id=\(islandID) error — \(error.localizedDescription)"
                            )
                        }
                    }
                )

            case .readAlong, .clearReadAlong, .readAlongElement:
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else {
                    Trace.line("island page: read-along dropped id=\(islandID) — would not encode")
                    return
                }
                let lights: Bool
                if case .readAlong = message { lights = true } else { lights = false }
                webView.evaluateJavaScript(script, completionHandler: { [islandID] result, error in
                    if let error {
                        Trace.line("island page: read-along id=\(islandID) error — \(error.localizedDescription)")
                    } else if lights, (result as? Bool) == false {
                        Trace.line("island page: read-along id=\(islandID) block not on the page")
                    }
                })

            case .decision(let id, _, _, _, _), .closeDecision(let id):
                // `showDecision`/`closeDecision` may be absent on the page; the optional-chained call then does nothing.
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else {
                    Trace.line("island page: decision dropped id=\(islandID) — would not encode")
                    return
                }
                Trace.line("island page: decision id=\(islandID) consent=\(id)")
                webView.evaluateJavaScript(script, completionHandler: nil)

            case .scrollBy:
                // Sixty steps a second, so not traced per call.
                guard let script = message.pageScript(literal: { Self.javaScriptStringLiteral($0) }) else { return }
                webView.evaluateJavaScript(script, completionHandler: nil)
            case .loadDocument, .applyBlock, .removeBlock, .setVersion, .insertPending, .settlePending,
                 .setStrip, .setFocus, .setStatus, .setActions, .clearMarks, .commitDocumentAction, .imageFailed, .setExampleExperiment:
                // The document page's validators read `v` and every field, so the whole encoded message is the argument.
                guard let function = message.documentPageFunction,
                      let data = try? JSONEncoder().encode(message),
                      let json = String(data: data, encoding: .utf8) else {
                    Trace.line("island page: document message dropped id=\(islandID) — would not encode")
                    return
                }
                Trace.line("island page: \(function) id=\(islandID) bytes=\(data.count)")
                webView.evaluateJavaScript(
                    "window.islandAPI.\(function)?.(\(json));",
                    completionHandler: { [islandID] _, error in
                        if let error {
                            Trace.line(
                                "island page: \(function) id=\(islandID) error — \(error.localizedDescription)"
                            )
                        }
                    }
                )

            case .setTheme(let dark):
                // Optional-chained: the page may not ship setTheme.
                let replay = replayBoard ? "window.islandAPI.setReplay?.(true);" : ""
                let layout = "window.islandAPI.setVariantsLayout?.(\"\(DiagramComparisonLayout.current.rawValue)\");"
                webView.evaluateJavaScript(
                    "window.islandAPI.setTheme?.(\(dark ? "true" : "false"));" + replay + layout,
                    completionHandler: nil
                )
            }
        }

        // MARK: WKScriptMessageHandler (page → model)

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            // message.body arrives as a plist object; round-trip through JSONSerialization.
            let rawBody = message.body
            // Every hop is traced so a run can tell "never posted" from "decode dropped it" from "filed as decoration".
            let type = (rawBody as? [String: Any])?["type"] as? String ?? "?"
            // A `change` body can carry NaN/Infinity leaves that make `isValidJSONObject` reject the whole body; sanitise first.
            let (body, sanitizeReports) = JSONBodySanitizer.sanitize(rawBody)
            if !sanitizeReports.isEmpty {
                let summary = sanitizeReports.prefix(3)
                    .map { "\($0.path) (\($0.reason))" }
                    .joined(separator: ", ")
                Trace.line(
                    "island inbound: sanitised \(sanitizeReports.count) value(s) in type \(type): \(summary)"
                )
            }
            guard JSONSerialization.isValidJSONObject(body) else {
                Trace.line("island inbound: body is not JSON-representable (type \(type))")
                return
            }
            guard let data = try? JSONSerialization.data(withJSONObject: body) else {
                Trace.line("island inbound: body failed to serialize (type \(type))")
                return
            }
            let inbound: IslandInbound
            do {
                inbound = try JSONDecoder().decode(IslandInbound.self, from: data)
            } catch {
                Trace.line(
                    "island inbound: decode failed for type \(type), \(data.count) bytes — \(error)"
                )
                return
            }
            switch inbound {
            case .change(let elements, let version, _, _):
                Trace.line(
                    "island inbound: change v\(version.map(String.init) ?? "-") with \(elements.count) element(s)"
                )
            case .snapshot:
                Trace.line("island inbound: snapshot")
            case .debug(let text):
                Trace.line("island page: \(text)")
            case .action(let actionType, _, _):
                Trace.line("island inbound: action \(actionType) (id=\(islandID))")
            case .documentError(let errors):
                Trace.line(
                    "island inbound: documentError (id=\(islandID)) — \(errors.joined(separator: "; "))"
                )
            case .selection(let blockID, _):
                // The highlighted text is not traced.
                Trace.line(
                    "island inbound: selection block=\(blockID ?? "none") (id=\(islandID))"
                )
            case .sketchSelection(let ids, let elementIDs):
                Trace.line("island inbound: sketch selection \(ids.count) elements=\(elementIDs.count) (id=\(islandID))")
            case .scenarioChanged(let statementID, let schemaKey, let values, _):
                Trace.line(
                    "island inbound: scenarioChanged statement=\(statementID) schemaBytes=\(schemaKey.utf8.count) values=\(values.count) (id=\(islandID))"
                )
            case .docSaved(let base, let blocks, let changed, let reason, _):
                Trace.line(
                    "island inbound: docSaved base=\(base) blocks=\(blocks.count) changed=\(changed.count)"
                        + " reason=\(reason.rawValue) (id=\(islandID))"
                )
            case .docCaret(let blockID, let selectedText):
                Trace.line(
                    "island inbound: docCaret block=\(blockID ?? "none") highlight=\(selectedText != nil) (id=\(islandID))"
                )
            case .docUndoBlock(let blockID):
                Trace.line("island inbound: docUndoBlock block=\(blockID) (id=\(islandID))")
            case .docAction(let action):
                Trace.line("island inbound: docAction \(action) (id=\(islandID))")
            case .docEscape:
                Trace.line("island inbound: docEscape (id=\(islandID))")
            case .docTyping(let blockID):
                Trace.line("island inbound: docTyping block=\(blockID) (id=\(islandID))")
            case .docImage(_, _, let mediaType, let base64):
                Trace.line("island inbound: docImage \(mediaType) bytes=\(base64.utf8.count) (id=\(islandID))")
            case .contentSize:
                break
            case .unknown(let type, _):
                Trace.line("island inbound: \(type)")
            }
            model.handle(inbound: inbound)
        }

        // MARK: WKNavigationDelegate

        /// Bundle islands allow everything; the `.externalURL` island stays on http/https and hands other schemes to the system.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard descriptor.source == .externalURL else {
                // A clicked link would replace a bundle island's page, so it opens in the browser.
                if navigationAction.navigationType == .linkActivated,
                   let url = navigationAction.request.url, url.scheme?.lowercased() != "file",
                   url.scheme?.lowercased() != "canvas-media" {
                    decisionHandler(.cancel)
                    ExternalLinkOpener.open(url, surface: "island", via: "link", detail: "island=\(islandID)")
                    return
                }
                decisionHandler(.allow)
                return
            }
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if Self.isWebScheme(url) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                NSWorkspace.shared.open(url)
            }
        }

        /// Without a UI delegate WebKit drops `target="_blank"` clicks; a browser-tab island loads in place, others open the browser.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard let url = navigationAction.request.url else { return nil }
            if descriptor.source == .externalURL, Self.isWebScheme(url) {
                Trace.line("island link opened in island island=\(islandID) via=new-window url=\(url.absoluteString)")
                webView.load(navigationAction.request)
                return nil
            }
            ExternalLinkOpener.open(url, surface: "island", via: "new-window", detail: "island=\(islandID)")
            return nil
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if !playsYouTubeEmbed, let urlString = webView.url?.absoluteString { reportURL(urlString) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Not readiness: the model buffers until the page posts {type:"ready"}.
            Trace.line("island page: navigation finished (not yet ready)")
            model.handleLoadFinished()
            if !playsYouTubeEmbed, let urlString = webView.url?.absoluteString { reportURL(urlString) }
            if onURLChange != nil, let title = webView.title {
                IslandPageTitles.shared.set(title, for: islandID)
            }
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: any Error
        ) {
            Trace.line("island page: load failed — \(error.localizedDescription)")
            model.handleLoadFailed(reason: error.localizedDescription)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: any Error
        ) {
            Trace.line("island page: provisional load failed — \(error.localizedDescription)")
            model.handleLoadFailed(reason: error.localizedDescription)
        }

        // MARK: JavaScript escaping

        /// Encoded inside a one-element array because top-level JSON fragments are not encodable everywhere.
        static func javaScriptStringLiteral(_ string: String) -> String? {
            guard let data = try? JSONEncoder().encode([string]),
                  let array = String(data: data, encoding: .utf8),
                  array.count >= 2
            else { return nil }
            return String(array.dropFirst().dropLast())
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        }

        // MARK: Snapshot decoding

        static func image(fromDataURL dataURL: String) -> NSImage? {
            guard let comma = dataURL.firstIndex(of: ","),
                  dataURL.hasPrefix("data:"),
                  let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...]))
            else { return nil }
            return NSImage(data: data)
        }
    }
}

// MARK: - IslandPageBridge

/// Detached sends are dropped; safe only because detaching also resets the model, which then queues until the next `ready`.
@MainActor
final class IslandPageBridge {
    /// Weak and compared by identity: SwiftUI can build the next coordinator before dismantling the previous one.
    private weak var attached: IslandWebHost.Coordinator?

    func send(_ message: IslandOutbound) {
        attached?.deliver(message)
    }

    fileprivate func attach(_ coordinator: IslandWebHost.Coordinator) {
        attached = coordinator
    }

    fileprivate func detach(_ coordinator: IslandWebHost.Coordinator) {
        if attached === coordinator { attached = nil }
    }
}

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler & AnyObject)?

    init(target: any WKScriptMessageHandler & AnyObject) {
        self.target = target
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
