import Foundation

public struct BrowserToolResult: Sendable {
    public var text: String
    public var imagePNG: Data?
    public var isError: Bool

    public init(text: String, imagePNG: Data? = nil, isError: Bool = false) {
        self.text = text
        self.imagePNG = imagePNG
        self.isError = isError
    }
}

/// Both lanes go through here, so neither can submit a form without the person's yes.
@MainActor
public final class BrowserToolbox {
    private let tabs: BrowserTabSource
    private let consent: SubmitConsent
    public var log: (String) -> Void = { _ in }

    public init(tabs: BrowserTabSource, consent: SubmitConsent) {
        self.tabs = tabs
        self.consent = consent
    }

    // MARK: - Definitions

    static let tabProperty: [String: Any] = [
        "type": "string",
        "description": "The tab id from browser_tabs. Defaults to the tab used last.",
    ]

    static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:],
                     required: [String] = [], readOnly: Bool = false) -> [String: Any] {
        var all = properties
        if name != "browser_tabs" && name != "browser_open" { all["tab"] = tabProperty }
        var schema: [String: Any] = ["type": "object", "properties": all]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": description, "inputSchema": schema,
                "annotations": ["readOnlyHint": readOnly]]
    }

    public static var definitions: [[String: Any]] {
        let refProperty: [String: Any] = ["type": "string", "description": "An element ref such as e12, from the latest snapshot."]
        let urlProperty: [String: Any] = ["type": "string", "description": "An http or https address."]
        return [
            tool("browser_tabs",
                 "List the browser tabs open on the person's board, with id, title and address. The person is signed in to sites in these tabs.",
                 readOnly: true),
            tool("browser_open",
                 "Open a new browser tab on the person's board at an address and return its snapshot.",
                 ["url": urlProperty], required: ["url"]),
            tool("browser_snapshot",
                 "List the page's interactive elements and headings, one per line, each with a ref (e1, e2, ...). Take a snapshot before acting; act by ref. Refs change after every action, and every action returns a fresh snapshot.",
                 readOnly: true),
            tool("browser_read_page",
                 "Read the page's main text as markdown-like text, capped at 40,000 characters.",
                 readOnly: true),
            tool("browser_click",
                 "Click an element by ref. Returns a fresh snapshot. Clicking a button that submits a form asks the person first; if they decline, nothing is submitted.",
                 ["ref": refProperty], required: ["ref"]),
            tool("browser_type",
                 "Type text into a field by ref, replacing what is there. With submit true, presses Enter after typing; in a field inside a form that submits it, which asks the person first. Returns a fresh snapshot.",
                 ["ref": refProperty,
                  "text": ["type": "string", "description": "The text to put in the field."],
                  "submit": ["type": "boolean", "description": "Press Enter after typing. Default false."]],
                 required: ["ref", "text"]),
            tool("browser_select",
                 "Choose an option in a list box by ref, by the option's value or visible text. Returns a fresh snapshot.",
                 ["ref": refProperty, "value": ["type": "string", "description": "The option's value or visible text."]],
                 required: ["ref", "value"]),
            tool("browser_scroll",
                 "Scroll the page, or bring one element into view with ref. Returns a fresh snapshot.",
                 ["direction": ["type": "string", "enum": ["down", "up", "top", "bottom", "left", "right"],
                                "description": "Default down."],
                  "amount": ["type": "number", "description": "How many screens to scroll. Default 1."],
                  "ref": ["type": "string", "description": "Scroll this element into view instead."]]),
            tool("browser_drag",
                 "Press at one point, move to another and release, as a mouse drag. Each end is a ref or x and y in CSS pixels from the top left of the visible page (a screenshot is the same size up to 1280 px wide). Use it to draw on a canvas, move a slider or drag an item. Returns a fresh snapshot.",
                 ["from_ref": ["type": "string", "description": "Start at the centre of this element."],
                  "from_x": ["type": "number"], "from_y": ["type": "number"],
                  "to_ref": ["type": "string", "description": "End at the centre of this element."],
                  "to_x": ["type": "number"], "to_y": ["type": "number"],
                  "steps": ["type": "integer", "description": "Moves between press and release, 2 to 50. Default 10."]]),
            tool("browser_back", "Go back one page in the tab's history. Returns a fresh snapshot."),
            tool("browser_forward", "Go forward one page in the tab's history. Returns a fresh snapshot."),
            tool("browser_navigate", "Load an address in an existing tab. Returns a fresh snapshot.",
                 ["url": urlProperty], required: ["url"]),
            tool("browser_screenshot",
                 "A PNG of the visible part of the page. Use it for pages drawn on a canvas, where a snapshot lists little.",
                 readOnly: true),
        ]
    }

    // MARK: - Calls

    public func call(_ name: String, arguments: [String: Any], scope: String) async -> BrowserToolResult {
        let started = Date()
        let result: BrowserToolResult
        do {
            result = try await run(name, arguments, scope: scope)
        } catch let error as BrowserToolError {
            result = BrowserToolResult(text: error.description, isError: true)
        } catch let error as BrowserPageDriver.DriverError {
            result = BrowserToolResult(text: error.description, isError: true)
        } catch {
            result = BrowserToolResult(text: "The tool failed: \(error.localizedDescription)", isError: true)
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        log("browser tool \(name) scope=\(scope.prefix(8)) ms=\(ms) error=\(result.isError) chars=\(result.text.count)")
        return result
    }

    private func run(_ name: String, _ arguments: [String: Any], scope: String) async throws -> BrowserToolResult {
        switch name {
        case "browser_tabs":
            let list = tabs.tabs(in: scope)
            guard !list.isEmpty else {
                return BrowserToolResult(text: "No browser tab is open on the board. Use browser_open.")
            }
            let lines = list.map { "\($0.id)  \($0.title.isEmpty ? "(untitled)" : $0.title)  \($0.url?.absoluteString ?? "-")" }
            return BrowserToolResult(text: lines.joined(separator: "\n"))
        case "browser_open":
            let url = try Self.webURL(arguments["url"])
            let driver = try await tabs.openTab(at: url, in: scope)
            driver.lastUsed = Date()
            await driver.settle(navigating: true)
            return BrowserToolResult(text: "Opened tab \(driver.id).\n\n" + (try await driver.snapshot()))
        case "browser_snapshot":
            let driver = try tab(arguments, scope: scope)
            return BrowserToolResult(text: "Tab \(driver.id)\n" + (try await driver.snapshot()))
        case "browser_read_page":
            let driver = try tab(arguments, scope: scope)
            return BrowserToolResult(text: try await driver.readPage())
        case "browser_click":
            let driver = try tab(arguments, scope: scope)
            let ref = try Self.ref(arguments)
            return try await gated(driver, scope: scope, verb: "Clicked \(ref)") { approved in
                try await driver.click(ref: ref, approved: approved)
            }
        case "browser_type":
            let driver = try tab(arguments, scope: scope)
            let ref = try Self.ref(arguments)
            guard let text = arguments["text"] as? String else { throw BrowserToolError("text is required.") }
            let submit = arguments["submit"] as? Bool ?? false
            return try await gated(driver, scope: scope, verb: "Typed into \(ref)\(submit ? " and pressed Enter" : "")") { approved in
                try await driver.type(ref: ref, text: text, submit: submit, approved: approved)
            }
        case "browser_select":
            let driver = try tab(arguments, scope: scope)
            let ref = try Self.ref(arguments)
            guard let value = arguments["value"] as? String else { throw BrowserToolError("value is required.") }
            return try await gated(driver, scope: scope, verb: "Selected in \(ref)") { approved in
                try await driver.select(ref: ref, value: value, approved: approved)
            }
        case "browser_scroll":
            let driver = try tab(arguments, scope: scope)
            let outcome: BrowserPageDriver.ActionOutcome
            if let ref = arguments["ref"] as? String, !ref.isEmpty {
                outcome = try await driver.scrollTo(ref: ref)
            } else {
                let direction = arguments["direction"] as? String ?? "down"
                let amount = (arguments["amount"] as? NSNumber)?.doubleValue ?? 1
                outcome = try await driver.scroll(direction: direction, amount: amount)
            }
            if let error = outcome.error { throw BrowserToolError(error) }
            await driver.settle(from: driver.url)
            return try await after(driver, "Scrolled\(outcome.detail.map { ", \($0)" } ?? "").")
        case "browser_back":
            let driver = try tab(arguments, scope: scope)
            guard try driver.back() else { throw BrowserToolError("The tab has no page to go back to.") }
            await driver.settle(navigating: true)
            return try await after(driver, "Went back.")
        case "browser_forward":
            let driver = try tab(arguments, scope: scope)
            guard try driver.forward() else { throw BrowserToolError("The tab has no page to go forward to.") }
            await driver.settle(navigating: true)
            return try await after(driver, "Went forward.")
        case "browser_navigate":
            let driver = try tab(arguments, scope: scope)
            try driver.navigate(to: try Self.webURL(arguments["url"]))
            await driver.settle(navigating: true)
            return try await after(driver, "Loaded the address.")
        case "browser_drag":
            let driver = try tab(arguments, scope: scope)
            func text(_ key: String) -> String? {
                (arguments[key] as? String).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")) }
                    .flatMap { $0.isEmpty ? nil : $0 }
            }
            func number(_ key: String) -> Double? { (arguments[key] as? NSNumber)?.doubleValue }
            let fromRef = text("from_ref"), toRef = text("to_ref")
            guard fromRef != nil || (number("from_x") != nil && number("from_y") != nil),
                  toRef != nil || (number("to_x") != nil && number("to_y") != nil) else {
                throw BrowserToolError("Give from_ref or from_x and from_y, and to_ref or to_x and to_y.")
            }
            let steps = (arguments["steps"] as? NSNumber)?.intValue ?? 10
            return try await gated(driver, scope: scope, verb: "Dragged") { approved in
                try await driver.drag(fromRef: fromRef, fromX: number("from_x"), fromY: number("from_y"),
                                      toRef: toRef, toX: number("to_x"), toY: number("to_y"),
                                      steps: steps, approved: approved)
            }
        case "browser_screenshot":
            let driver = try tab(arguments, scope: scope)
            let png = try await driver.screenshot()
            return BrowserToolResult(text: "Screenshot of \(driver.url?.absoluteString ?? "the page").", imagePNG: png)
        default:
            throw BrowserToolError("No tool named \(name).")
        }
    }

    // MARK: - The submit gate

    /// A known submit asks first; one the page tried on its own is blocked and asked about after.
    private func gated(_ driver: BrowserPageDriver, scope: String, verb: String,
                       action: (Bool) async throws -> BrowserPageDriver.ActionOutcome) async throws -> BrowserToolResult {
        let before = driver.url
        var outcome = try await action(false)
        if let error = outcome.error { throw BrowserToolError(error) }
        var asked: String? = outcome.needsApproval ? (outcome.control ?? "submit") : outcome.blockedControl
        if asked == nil {
            await driver.settle(from: before)
            asked = await driver.takeBlocked()
        }
        guard let control = asked else {
            return try await after(driver, "\(verb).\(outcome.detail.map { " \($0)." } ?? "")")
        }
        let request = SubmitRequest(page: driver.url, control: control)
        log("browser submit asked: \(request.question)")
        guard await consent.approveSubmit(request, scope: scope) else {
            log("browser submit declined")
            return try await after(driver, "The person declined: '\(control)' was not submitted.")
        }
        log("browser submit approved")
        let approvedFrom = driver.url
        outcome = try await action(true)
        if let error = outcome.error { throw BrowserToolError(error) }
        await driver.settle(from: approvedFrom)
        return try await after(driver, "\(verb). The person approved the submit.")
    }

    // MARK: - Helpers

    private func after(_ driver: BrowserPageDriver, _ line: String) async throws -> BrowserToolResult {
        driver.lastUsed = Date()
        return BrowserToolResult(text: line + "\n\n" + (try await driver.snapshot()))
    }

    private func tab(_ arguments: [String: Any], scope: String) throws -> BrowserPageDriver {
        let open = tabs.tabs(in: scope)
        if let id = arguments["tab"] as? String, !id.isEmpty {
            guard let match = open.first(where: { $0.id == id }) else {
                throw BrowserToolError("No open tab has id \(id). Call browser_tabs.")
            }
            return match
        }
        guard let latest = open.first else {
            throw BrowserToolError("No browser tab is open on the board. Use browser_open.")
        }
        return latest
    }

    static func ref(_ arguments: [String: Any]) throws -> String {
        guard let ref = arguments["ref"] as? String, !ref.isEmpty else { throw BrowserToolError("ref is required.") }
        return ref.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
    }

    /// A bare host gets https.
    static func webURL(_ value: Any?) throws -> URL {
        guard var text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw BrowserToolError("url is required.")
        }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else {
            throw BrowserToolError("Only http and https addresses can be opened.")
        }
        return url
    }
}
