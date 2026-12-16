// Disposable go/no-go probe: can Swift drive the bundled Excalidraw page through WKWebView. Do not extend.

import AppKit
import WebKit

// MARK: - small helpers

func now() -> Double { CFAbsoluteTimeGetCurrent() }

func ms(_ from: Double, _ to: Double) -> Double { (to - from) * 1000.0 }

func shell(_ cmd: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", cmd]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        return "shell error: \(error)"
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8) ?? ""
}

func webkitPIDs() -> Set<Int> {
    let out = shell("pgrep -f 'com.apple.WebKit' || true")
    return Set(out.split(separator: "\n").compactMap { Int($0) })
}

// MARK: - probe controller

@MainActor
final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let window: NSWindow
    let webView: WKWebView
    var results: [String] = []
    var consoleLines: [String] = []
    var changeMessages: [[String: Any]] = []
    let preexistingWebKitPIDs: Set<Int>
    var helperPIDs: [Int] = []

    var tLoadStart: Double = 0
    var tDidFinish: Double = 0

    // Held Swift-side: islandAPI has no scene getter.
    var elementX: Double = 100

    let bundleDir: URL
    let indexURL: URL

    override init() {
        // Run via `swift run` from the worktree root.
        let cwd = FileManager.default.currentDirectoryPath
        bundleDir = URL(fileURLWithPath: cwd)
            .appendingPathComponent("Sources/CanvasMac/Resources/ExcalidrawIsland")
        indexURL = bundleDir.appendingPathComponent("index.html")

        preexistingWebKitPIDs = webkitPIDs()

        let config = WKWebViewConfiguration()
        if ProcessInfo.processInfo.environment["PROBE_FILE_ACCESS"] == "1" {
            config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        }
        // Safe Browsing on makes WebKit phone home even for a file:// load; PROBE_SAFEBROWSING=1 reproduces it.
        if ProcessInfo.processInfo.environment["PROBE_SAFEBROWSING"] != "1" {
            config.preferences.isFraudulentWebsiteWarningEnabled = false
        }

        let consoleJS = """
        (function() {
          function send(level, args) {
            try {
              window.webkit.messageHandlers.probeConsole.postMessage(
                level + ": " + args.map(a => { try { return typeof a === "string" ? a : JSON.stringify(a); } catch (e) { return String(a); } }).join(" "));
            } catch (e) {}
          }
          ["log","warn","error"].forEach(l => {
            const orig = console[l].bind(console);
            console[l] = function(...args) { send(l, args); orig(...args); };
          });
          window.addEventListener("error", e => send("uncaught", [e.message + " @ " + e.filename + ":" + e.lineno]));
          window.addEventListener("unhandledrejection", e => send("rejection", [String(e.reason)]));
        })();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: consoleJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700), configuration: config)

        window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 1000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = "IslandProbe (VOI-87)"

        super.init()

        config.userContentController.add(self, name: "island")
        config.userContentController.add(self, name: "probeConsole")
        webView.navigationDelegate = self
        window.contentView = webView
        window.makeKeyAndOrderFront(nil)
    }

    func record(_ line: String) {
        results.append(line)
        print("PROBE| \(line)")
    }

    func fail(_ line: String) {
        record("FAILED: \(line)")
        finish(exitCode: 1)
    }

    // MARK: message handling

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        let name = message.name
        let body = message.body
        if name == "probeConsole" {
            let line = String(describing: body)
            consoleLines.append(line)
            print("CONSOLE| \(line)")
        } else if name == "island" {
            if let dict = body as? [String: Any] {
                dict_received(dict)
            }
        }
    }

    var onChange: (([String: Any]) -> Void)?

    func dict_received(_ dict: [String: Any]) {
        changeMessages.append(dict)
        onChange?(dict)
    }

    // MARK: navigation

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        tDidFinish = now()
        record("step1.loadMs=\(String(format: "%.1f", ms(tLoadStart, tDidFinish)))")
        pollForAPI(deadline: now() + 15)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail("navigation didFail: \(error)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail("provisional navigation failed: \(error)")
    }

    // MARK: steps

    func start() {
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            fail("bundle missing at \(indexURL.path)")
            return
        }
        tLoadStart = now()
        webView.loadFileURL(indexURL, allowingReadAccessTo: bundleDir)
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
            self?.fail("watchdog: probe did not complete in 90s")
        }
    }

    func pollForAPI(deadline: Double) {
        webView.evaluateJavaScript("typeof window.islandAPI") { [weak self] value, _ in
            guard let self else { return }
            if let s = value as? String, s == "object" {
                let t = now()
                self.record("step1.apiReadyMs=\(String(format: "%.1f", ms(self.tLoadStart, t))) (load start -> islandAPI === \"object\")")
                self.record("step1.typeofIslandAPI=object VERIFIED")
                self.step2()
            } else if now() > deadline {
                self.fail("islandAPI never became object (last typeof: \(String(describing: value)))")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.pollForAPI(deadline: deadline)
                }
            }
        }
    }

    func elementJSON(x: Double, version: Int) -> String {
        // Fractional `index` is normalized by updateScene's syncInvalidIndices.
        """
        {
          "id": "probe-node-1",
          "type": "rectangle",
          "x": \(x), "y": 120, "width": 220, "height": 140,
          "angle": 0,
          "strokeColor": "#1e1e1e", "backgroundColor": "#a5d8ff",
          "fillStyle": "solid", "strokeWidth": 2, "strokeStyle": "solid",
          "roughness": 1, "opacity": 100,
          "groupIds": [], "frameId": null,
          "index": "a0",
          "roundness": {"type": 3},
          "seed": 123456789,
          "version": \(version), "versionNonce": \(version * 7919),
          "isDeleted": false,
          "boundElements": null,
          "updated": 1, "link": null, "locked": false,
          "customData": {"id": "probe-node-1", "kind": "node", "author": "model"}
        },
        {
          "id": "probe-label-1",
          "type": "text",
          "x": \(x + 20), "y": 160, "width": 160, "height": 25,
          "angle": 0,
          "strokeColor": "#1e1e1e", "backgroundColor": "transparent",
          "fillStyle": "solid", "strokeWidth": 2, "strokeStyle": "solid",
          "roughness": 1, "opacity": 100,
          "groupIds": [], "frameId": null,
          "index": "a1",
          "roundness": null,
          "seed": 987654321,
          "version": \(version), "versionNonce": \(version * 104729),
          "isDeleted": false,
          "boundElements": null,
          "updated": 1, "link": null, "locked": false,
          "text": "probe node", "originalText": "probe node",
          "fontSize": 20, "fontFamily": 5,
          "textAlign": "left", "verticalAlign": "top",
          "containerId": null, "lineHeight": 1.25, "autoResize": true,
          "customData": {"id": "probe-label-1", "kind": "label", "author": "model"}
        }
        """
    }

    func step2(attempt: Int = 1) {
        // islandAPI exists before Excalidraw hands over its API ref, and updateScene is a silent no-op until then; retry.
        guard attempt <= 5 else {
            fail("step2: updateScene never took effect after 5 attempts")
            return
        }
        let t0 = now()
        let js = "window.islandAPI.updateScene({elements: [\(elementJSON(x: elementX, version: 1))]}); \"ok\""
        var callDoneMs: Double = 0
        var timedOut = false
        let timeout = DispatchWorkItem { [weak self] in
            timedOut = true
            self?.onChange = nil
            self?.record("step2.attempt\(attempt): no change within 1.5s (updateScene likely no-op'd — apiRef not ready); retrying")
            self?.step2(attempt: attempt + 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timeout)
        onChange = { [weak self] dict in
            guard let self, !timedOut else { return }
            let tMsg = now()
            guard let elements = dict["elements"] as? [[String: Any]],
                  let el = elements.first(where: { ($0["id"] as? String) == "probe-node-1" }) else {
                // Stale flush through the 300 ms debounce; keep waiting.
                return
            }
            timeout.cancel()
            self.onChange = nil
            guard let cd = el["customData"] as? [String: Any],
                  cd["id"] as? String == "probe-node-1",
                  cd["kind"] as? String == "node",
                  cd["author"] as? String == "model" else {
                self.fail("step2: customData did not round-trip: \(String(describing: el["customData"]))")
                return
            }
            let x = (el["x"] as? Double) ?? -1
            self.record("step2.updateSceneCallMs=\(String(format: "%.1f", callDoneMs)) (evaluateJavaScript wall time, attempt \(attempt))")
            self.record("step2.readbackViaOnChangeMs=\(String(format: "%.1f", ms(t0, tMsg))) (call start -> change message with element, incl. 300ms page debounce)")
            self.record("step2.elementRoundTrip=VERIFIED id=probe-node-1 x=\(x) customData intact (read back from Excalidraw's own onChange element array)")
            self.step3()
        }
        webView.evaluateJavaScript(js) { [weak self] _, error in
            guard let self else { return }
            callDoneMs = ms(t0, now())
            if let error {
                self.fail("step2 updateScene threw: \(error)")
            }
        }
    }

    func step3() {
        elementX += 50
        let t0 = now()
        let js = "window.islandAPI.updateScene({elements: [\(elementJSON(x: elementX, version: 2))]}); \"ok\""
        let expectedX = elementX
        var timedOut = false
        let timeout = DispatchWorkItem { [weak self] in
            timedOut = true
            self?.fail("step3: no change message within 2s of mutation (debounce is 300ms)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: timeout)
        onChange = { [weak self] dict in
            guard let self, !timedOut else { return }
            guard let elements = dict["elements"] as? [[String: Any]],
                  let el = elements.first(where: { ($0["id"] as? String) == "probe-node-1" }),
                  let x = el["x"] as? Double, abs(x - expectedX) < 0.001 else {
                return // stale debounce flush from step2; keep waiting
            }
            timeout.cancel()
            self.onChange = nil
            let tMsg = now()
            guard let cd = el["customData"] as? [String: Any], cd["author"] as? String == "model" else {
                self.fail("step3: customData lost in change payload")
                return
            }
            self.record("step3.mutateToMessageMs=\(String(format: "%.1f", ms(t0, tMsg))) (JS mutation -> Swift handler, incl. 300ms debounce)")
            self.record("step3.canvasToSwift=VERIFIED type=change x=\(x) customData intact appStateVersion=\(String(describing: dict["appStateVersion"]))")
            self.step4()
        }
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error { self?.fail("step3 mutation threw: \(error)") }
        }
    }

    func step4() {
        let t0 = now()
        webView.callAsyncJavaScript(
            "return await window.islandAPI.exportSnapshot();",
            arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            let t1 = now()
            switch result {
            case .failure(let error):
                self.fail("step4 exportSnapshot threw: \(error)")
            case .success(let value):
                guard let dataURL = value as? String, dataURL.hasPrefix("data:image/png;base64,") else {
                    self.fail("step4: not a PNG data URL: \(String(describing: value).prefix(80))")
                    return
                }
                let b64 = String(dataURL.dropFirst("data:image/png;base64,".count))
                guard let png = Data(base64Encoded: b64), png.count > 0 else {
                    self.fail("step4: base64 decode failed")
                    return
                }
                let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
                guard png.count > 8, Array(png.prefix(4)) == magic else {
                    self.fail("step4: PNG magic bytes missing")
                    return
                }
                let outPath = FileManager.default.currentDirectoryPath
                    + "/docs/superpowers/probes/2026-09-01-island-probe-snapshot.png"
                try? FileManager.default.createDirectory(
                    atPath: (outPath as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true)
                do { try png.write(to: URL(fileURLWithPath: outPath)) }
                catch { self.record("step4: PNG write failed: \(error)") }
                self.record("step4.exportMs=\(String(format: "%.1f", ms(t0, t1)))")
                self.record("step4.pngBytes=\(png.count) dataURLBytes=\(dataURL.utf8.count) savedTo=\(outPath)")
                self.record("step4.snapshot=VERIFIED (PNG magic bytes present, nonzero size)")
                self.step5()
            }
        }
    }

    func step5() {
        let selfPID = Int(getpid())
        helperPIDs = Array(webkitPIDs().subtracting(preexistingWebKitPIDs)).sorted()
        let selfRSS = shell("ps -o rss= -p \(selfPID)").trimmingCharacters(in: .whitespacesAndNewlines)
        var total = Int(selfRSS) ?? 0
        var lines = ["app pid \(selfPID): \(selfRSS) KB"]
        for pid in helperPIDs {
            let rss = shell("ps -o rss= -p \(pid)").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = shell("ps -o comm= -p \(pid)").trimmingCharacters(in: .whitespacesAndNewlines)
            total += Int(rss) ?? 0
            lines.append("helper pid \(pid) (\((name as NSString).lastPathComponent)): \(rss) KB")
        }
        record("step5.memory: " + lines.joined(separator: " | "))
        record("step5.totalRSSKB=\(total) (~\(String(format: "%.1f", Double(total) / 1024.0)) MB, app + WebKit helpers spawned since launch)")
        step6()
    }

    func step6() {
        let selfPID = Int(getpid())
        var pidArgs = "-p \(selfPID)"
        for pid in helperPIDs { pidArgs += " -p \(pid)" }
        let lsofOut = shell("lsof -i -a \(pidArgs) 2>&1")
        record("step6.lsof (app+helpers, internet sockets): \(lsofOut.isEmpty ? "EMPTY — no sockets" : lsofOut)")
        let netOut = shell("nettop \(pidArgs) -l 2 -x 2>&1 | head -40")
        record("step6.nettop (per-connection): \(netOut.isEmpty ? "EMPTY" : netOut)")
        finish(exitCode: 0)
    }

    func finish(exitCode: Int32) {
        print("PROBE| ---- console lines captured: \(consoleLines.count) ----")
        print("PROBE| ---- DONE exit=\(exitCode) ----")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            exit(exitCode)
        }
    }
}

// MARK: - app bootstrap

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let probe = Probe()
probe.start()
app.activate(ignoringOtherApps: true)
app.run()
