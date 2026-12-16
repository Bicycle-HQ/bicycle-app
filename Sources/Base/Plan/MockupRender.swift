import Foundation

extension Decide {
    /// Two levels: low fidelity sketches each screen on the whiteboard; high fidelity draws it from code, now and with
    /// the change. Also the mockup of a show move in a live loop.
    public struct MockupRender: Sendable, Equatable {
        public enum Fidelity: String, Sendable, Equatable {
            case low, high
        }

        /// The person's words and the topic. The app adds the recent turns.
        public var request: String
        /// This turn's words.
        public var words: String
        /// In view when the turn was planned.
        public var island: SurfaceID?
        /// Jev's `fidelity` against `Thresholds.mockupFidelityCut`.
        public var fidelity: Fidelity
        /// Without one, high fidelity draws the steps and says the real screen needs the folder.
        public var hasProjectFolder: Bool

        public init(request: String, words: String, island: SurfaceID?, fidelity: Fidelity = .low,
                    hasProjectFolder: Bool = true) {
            self.request = request
            self.words = words
            self.island = island
            self.fidelity = fidelity
            self.hasProjectFolder = hasProjectFolder
        }

        public var drawsRealScreen: Bool { fidelity == .high && hasProjectFolder }

        public var traceName: String {
            (island.map { "island:\($0)" } ?? "new") + " fidelity=\(fidelity.rawValue)"
                + (fidelity == .high && !hasProjectFolder ? " project_folder=no" : "")
        }
    }
}

/// Low fidelity is structure only, drawn by `WireframeSketch`. High fidelity goes to a background agent: HTML for
/// native projects, before-and-after screenshots from a worktree for web projects.
public enum ScreenMockup {
    /// A faithful copy of a real screen needs more room than `LoopOption.htmlCap`.
    public static let htmlCap = 40_000

    /// Mockup runs spent half their time on the code graph the repo's instructions ask for.
    public static let skipGraphRule = "Do not run `entire graph` (no index and no search), even when the"
        + " project's agent instructions ask for it: read the files directly with Read and grep."

    /// One description, written once, that the sketch and both HTML states are made from.
    static let descriptionRules = """
        Reply with one JSON object and nothing else:
        {"screen": "<the screen's name as the person knows it, such as New Board sheet>", \
        "view": "<the view type that draws it>", "file": "<its file, relative to the project>", \
        "change": "<the change in a few words, such as a Git URL field>", \
        "state": "<the state the person sees now, in a few words, such as listening, no tour running>", \
        "reach": {"title": "<the screen the person starts from>", "parts": [<its parts, at most 6>], \
        "control": "<the id of the part they use to open the screen>", "action": "<what they do, at most six words>"}, \
        "parts": [{"id": "p1", "kind": "<kind>", "label": "<the part's words>", "labels": ["..."], \
        "style": "<the styling the code uses for it>", "note": "<optional short note>", \
        "when": "<when the code shows it, such as tour paused; empty when it always shows>"}, ...], \
        "edits": [{"op": "add", "after": "<id of the part it follows>", "part": {<the new part, with a new id>}}, \
        {"op": "edit", "target": "<id>", "part": {<the part as it is after the change>}}, \
        {"op": "remove", "target": "<id>"}]}

        Kinds of part: "title" (the heading), "text" (a line of text), "field" (a one-line input; "label" is its \
        label or placeholder; a button in the same row, such as "Choose…", goes in "labels"), "area" (a \
        multi-line input), "button", "buttons" (a row of buttons; each button's words in "labels"), "cards" (a \
        row of selectable cards, each card's title in "labels"), "image", "checkbox", "toggle", "list" (a list \
        of rows).

        Rules:
        - "parts" is the screen as it is now: every part it draws, top to bottom, in its real order, with its \
        real words, word for word. Do not leave a part out and do not invent one. At most \(ScreenDescription.maxParts) parts.
        - "when" is the condition in the code that shows the part (an if, a state, a mode), in a few words, such \
        as "tour paused", "after Send", "muted". Empty when the part always shows. Parts that never show together \
        get different conditions; a part that shows in the "state" above has an empty "when".
        - One control with two looks (a mic button that is Listening or Muted) is one part, with the words it \
        shows in the "state" above.
        - "style" names the styling components, modifiers or design tokens the part uses, as the code names \
        them, such as "Text .system(size: 20, weight: .semibold)", "PillField", "FirstBoardCard", \
        ".borderedProminent .controlSize(.large)". Empty when you do not know.
        - "edits" is the change the person asked for, as operations on those parts and nothing more. Every \
        part no edit names stays as it is.
        - "reach" is the screen and control the person uses to open this screen. Leave it out when the screen \
        is the first thing they see.
        - A note is at most eight words, on at most three parts; put one on what the change adds.
        """

    /// No project folder: from the words alone.
    public static let describeInstructions = """
        Describe the screen the person asked about, as JSON: the screen as it is now, part by part, and the \
        change they asked for as edits. There is no code to read: use the words of the conversation, and short \
        plain words where you do not know the real ones. No lorem ipsum. Leave "view", "file" and "style" empty.

        """ + descriptionRules

    /// Each mockup run's job is one line; the rest is its "How to do this job".
    public static func describeProjectInstructions(folder: String, files: [String] = [],
                                                   images: [String] = []) -> (line: String, howTo: String) {
        let named = files.isEmpty ? ""
            : "\n\nThese files were named while the request was discussed. Read the ones that draw the screen"
                + " first:\n" + files.map { "- " + $0 }.joined(separator: "\n")
        let pictures = images.isEmpty ? ""
            : "\n\nThe person pasted " + (images.count == 1 ? "this image" : "these images") + " in the conversation."
                + " Open it with Read; when it shows the screen, use it to pick the right screen:\n"
                + images.map { "- " + $0 + "\n![](" + $0 + ")" }.joined(separator: "\n")
        let line = "Describe, as JSON, the screen of the project at \(folder) that the person asked to see: which"
            + " screen it is, its parts in order with their real words and styling, and the change they asked for"
            + " as edits on those parts."
        return (line, "Do not change any file, do not run a build, a dev server or tests, and do"
            + " not use any skill or plugin. Be quick: find the code that draws the screen (search for its strings"
            + " and its view or component name), read it and the styling it uses, and list every part it draws,"
            + " in order. Stop searching when you have the screen's parts. " + skipGraphRule
            + named + pictures
            + "\n\nPut the JSON in the `detail` field of your report, and nothing else there. `spoken` is one short"
            + " sentence.\n\n" + descriptionRules)
    }

    /// The picture the real-screen run copies layout and style from.
    public struct Reference: Sendable, Equatable {
        public enum Source: String, Sendable {
            case pasted
            /// Drawn off-screen in the running app.
            case rendered
        }

        public var path: String
        public var source: Source

        public init(path: String, source: Source) {
            self.path = path
            self.source = source
        }
    }

    public static let htmlRepairInstructions = """
        Below are a screen description (JSON), two HTML pages drawn from it (the screen now, then with the \
        change), and what does not match. Fix the HTML so that it matches: when the "Now" page opens, it shows \
        every part of "parts" with an empty "when", in order, each on an element with data-part="<id>" and its \
        words; the "With the change" page is the "Now" page with the edits applied and nothing else changed, the \
        same data-part ids for every part kept, and a data-part for every part an edit adds. A part with a "when" \
        stays hidden until a click reaches its state. Keep the styling and the scripts as they are. Reply with \
        exactly two fenced html blocks, first the screen now, then with the change, and nothing else.
        """

    /// Facts the code cannot tell the high-fidelity run: local time and system appearance.
    public struct RunTime: Sendable, Equatable {
        public var localTime: String
        /// What sets light or dark now, in the project's own terms.
        public var appearance: String
        public var accentColor: String
        /// The project's own design-token files; with them the brief gives the look instead of asking for it.
        public var tokens: [String]
        public var browsers: [String]

        public init(localTime: String, appearance: String, accentColor: String = "", tokens: [String] = [],
                    browsers: [String] = []) {
            self.localTime = localTime
            self.appearance = appearance
            self.accentColor = accentColor
            self.tokens = tokens
            self.browsers = browsers
        }

        var lines: String {
            "- Local time now: \(localTime)\n- Appearance now: \(appearance)"
                + (accentColor.isEmpty ? "" : "\n- macOS accent colour: \(accentColor)")
                + (tokens.isEmpty ? "" : "\n- The project's design tokens: " + tokens.joined(separator: ", "))
        }
    }

    /// `nil` for a folder that is not there.
    public static func projectKind(folder: String) -> (web: Bool, reason: String)? {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let root = URL(fileURLWithPath: folder)
        func exists(_ name: String) -> Bool { files.fileExists(atPath: root.appendingPathComponent(name).path) }
        let entries = (try? files.contentsOfDirectory(atPath: folder)) ?? []
        let native = ["Package.swift", "build.gradle", "build.gradle.kts", "pubspec.yaml", "Cargo.toml", "CMakeLists.txt"]
            .filter(exists) + entries.filter { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        var frontend: [String] = []
        if let data = files.contents(atPath: root.appendingPathComponent("package.json").path),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let deps = ["dependencies", "devDependencies"].flatMap { ((object[$0] as? [String: Any]) ?? [:]).keys }
            frontend = webPackages.filter { deps.contains($0) }
        }
        let pages = ["index.html", "public/index.html", "src/index.html", "app/index.html"].filter(exists)
        if !frontend.isEmpty, native.isEmpty || exists("index.html") || frontend.contains(where: webFrameworks.contains) {
            return (true, "package.json depends on " + frontend.prefix(3).joined(separator: ","))
        }
        if !native.isEmpty { return (false, "native project file " + native.prefix(2).joined(separator: ",")) }
        if !pages.isEmpty { return (true, "page " + pages[0]) }
        if !frontend.isEmpty { return (true, "package.json depends on " + frontend.prefix(3).joined(separator: ",")) }
        return (false, "no web page or frontend package at the project's root")
    }

    static let webPackages = ["react", "react-dom", "next", "vue", "nuxt", "svelte", "@sveltejs/kit", "@angular/core",
                              "solid-js", "preact", "astro", "@remix-run/react", "gatsby", "vite", "lit", "ember-source"]
    /// Page frameworks, not only build tools.
    static let webFrameworks: Set<String> = ["next", "nuxt", "@sveltejs/kit", "@angular/core", "astro",
                                             "@remix-run/react", "gatsby"]

    /// Structure and strings come from `description`; layout and style from `reference` when there
    /// is one. Every part carries `data-part` so the pages can be checked against the description.
    public static func nativeInstructions(folder: String, files: [String] = [],
                                          description: ScreenDescription? = nil, reference: Reference? = nil,
                                          runTime: RunTime) -> (line: String, howTo: String) {
        let named = files.isEmpty ? ""
            : "\n\nThese files were named while the request was discussed. Start with the ones that draw the"
                + " screen:\n" + files.map { "- " + $0 }.joined(separator: "\n")
        var picture = ""
        if let reference {
            let whose = reference.source == .pasted
                ? "The person pasted this picture in the conversation. When it shows this screen, it is the screen"
                    + " as it is now; when it shows another screen of the app, copy the app's style from it."
                : "Bicycle drew this picture of the screen in the running app, with sample values in it. It is the"
                    + " screen as it is now. A default button may look grey in it when the app was not in front;"
                    + " draw buttons in the style the code gives them."
            picture = "\n\nThe reference picture: \(reference.path)\n![](\(reference.path))\nOpen it with Read and"
                + " look at it before you write any HTML. \(whose) Copy its layout and styling exactly: the sizes,"
                + " spacing, colours, fonts, corner radii, borders and backgrounds you see in it. 1 pixel of the"
                + " picture at 2x is half a CSS pixel."
        }
        let structure = description.map {
            "\n\nThe screen description, written from the code (follow it exactly):\n```json\n\($0.json)\n```"
        } ?? ""
        let study = reference != nil
            ? "\n2. Take the layout and the look from the reference picture. Read the code only for what the"
                + " picture cannot show."
            : !runTime.tokens.isEmpty
            ? "\n2. Use these values for the look: the appearance in force now from the facts above, and the"
                + " colours, fonts, sizes, radii and spacing from the design-token files named there. Do not work"
                + " out another theme. Take the sheet or panel size, its padding and spacing from the code and its"
                + " constants."
            : "\n2. Work out how it looks at run time. Study the theme and palette logic: how the app picks light"
                + " or dark (a setting, the time of day, the system appearance) and which one is in force now, from"
                + " the facts above; the colours, fonts and sizes from the design tokens; the stock control styles"
                + " the platform draws for the controls it uses in that appearance (for example a macOS"
                + " rounded-border text field, a bordered or bordered-prominent button, a sheet); the sheet or panel"
                + " size, its padding and spacing, from the code and its constants."
        let parts = description == nil
            ? "\n3. Write the screen as it is now in HTML, in the state the person sees now: the same controls in"
                + " the same order, the same labels, word for word. Do not invent a control or a label. Give each"
                + " part an element with data-part=\"p1\", \"p2\", … in order. Parts the app shows only in another"
                + " state are in the markup but hidden until a click reaches that state."
            : "\n3. Write the screen as it is now in HTML, opening in the description's \"state\": every part of"
                + " the description's \"parts\", in that order, with its words, each on its own element with"
                + " data-part=\"<its id>\". A part with an empty \"when\" shows when the page opens; a part with a"
                + " \"when\" is in the markup too but hidden (the hidden attribute) until a click in the page reaches"
                + " its state. No other control and no other label."
        let edit = description == nil
            ? "\n4. Apply the requested change to that HTML as an edit to the code would: add, remove or change"
                + " only what the change needs, in the same style, and keep everything else the same."
            : "\n4. With the change: copy the \"Now\" HTML and apply the description's \"edits\" to it and nothing"
                + " else. A removed part goes; an added part goes where the edit puts it, in the style of the parts"
                + " around it, with data-part=\"<its id>\"; an edited part keeps its data-part. It is the same screen."
        let line = "Draw a screen of the project at \(folder) exactly as it looks when the app runs now, on this Mac, then"
            + " with the change the person asked for."
        return (line, "Do not change any file, do not run a build, the app or tests,"
            + " and do not use any skill or plugin. The picture must look like the real screen, not like a generic"
            + " one. " + skipGraphRule
            + named + picture + structure
            + "\n\nThe facts about this Mac now:\n" + runTime.lines
            + "\n\n1. Find the code that draws the screen" + (description.map { " (\($0.view.isEmpty ? "the screen" : $0.view)"
                + ($0.file.isEmpty ? "" : " in \($0.file)") + ")" } ?? "")
                + " and read the views, modifiers and styles it uses."
            + study + parts
            + " 1 point in the code is 1 CSS pixel. Draw the screen or sheet itself at its natural size, not the"
            + " window or background behind it: for a sheet, only the sheet. Set the body's margin to 0 and give"
            + " the page the screen's own width and height; the card shows the page at that size, unscaled."
            + edit
            + "\n5. Make both pages a working prototype, like the real app. One inline <script> at the end of each"
            + " page makes the controls work in the page only: a button that opens a text box opens it, Send shows"
            + " the typed words where the app shows them, a toggle or mic button switches between its states, and"
            + " a part with a \"when\" appears when a click reaches its state. Write every part in the markup; the"
            + " script only shows, hides and changes them. No network, no external images or fonts, no alert,"
            + " confirm or prompt, no links that go anywhere. Make it feel real: CSS transitions of at most 200 ms,"
            + " hover and pressed states, visible focus rings, cursor: pointer on everything clickable. Styles and"
            + " the script inline, at most \(htmlCap) characters for each screen."
            + "\n\nPut the screens in the `detail` field of your report, word for word: exactly two fenced html"
            + " blocks, first the screen as it is now, then the screen with the change. After them, in `detail`"
            + " too, write one line that starts with \"Look:\" and says which appearance you drew and why (for"
            + " example \"Look: dark, because the sky palette is dark at 21:40\"), and one line that starts with"
            + " \"Files read:\" and names the files you read, as paths relative to the project, separated by"
            + " commas. `spoken` is one short sentence.")
    }

    /// `worktree` is a separate git worktree of `folder`; screenshots go to `out`.
    public static func webInstructions(folder: String, worktree: String, out: String,
                                       files: [String] = [], flow: String? = nil,
                                       runTime: RunTime) -> (line: String, howTo: String) {
        let named = files.isEmpty ? ""
            : "\n\nThese files were named while the request was discussed. Start with the ones that draw the"
                + " screen:\n" + files.map { "- " + $0 }.joined(separator: "\n")
        let steps = flow.map { "\n\nThe screen description, already shown to the person as a sketch:\n" + $0 } ?? ""
        let browsers = runTime.browsers.isEmpty ? "none found in /Applications; use one the project has"
            : runTime.browsers.joined(separator: ", ")
        let line = "Show the person how a screen of their web project looks now and with the change they asked for,"
            + " on the real running page."
        return (line, "Work only in \(worktree): a separate git worktree of the project at"
            + " \(folder), with the person's uncommitted changes applied. Do not change any file in \(folder) or"
            + " anywhere outside \(worktree) and \(out). Do not commit and do not push. Do not use any skill or"
            + " plugin. Take the time you need. " + skipGraphRule
            + named
            + "\n\n1. Study the frontend: the framework, how its dev server starts (the scripts in package.json),"
            + " and the page or component that draws the screen."
            + "\n2. Dependencies: when \(folder)/node_modules exists, link it into the worktree"
            + " (ln -s \(folder)/node_modules \(worktree)/node_modules) instead of installing. Otherwise install"
            + " with the project's package manager, inside the worktree only."
            + "\n3. Start the dev server from the worktree on a free port. Open the page that shows the screen and"
            + " save a screenshot of it as \(out)/now.png. Frame the screen or sheet itself at its natural size,"
            + " not the page or window behind it: a screenshot of the screen's element (for a dialog or sheet,"
            + " that element alone); only when there is no such element, a viewport about 1280 by 800. If the screen shows only after an action (a click, a dialog),"
            + " use browser automation the project or this Mac already has (Playwright, Puppeteer), or a URL or"
            + " state that shows it. Headless browsers on this Mac: \(browsers) (for a Chromium browser:"
            + " <binary> --headless=new --hide-scrollbars --window-size=1280,800 --screenshot=<file> <url>)."
            + "\n4. Make the change in the project's own frontend code, as a developer would: frontend files only"
            + " (components, pages, templates, styles, static assets). Do not change backend, API, server,"
            + " database, data, build or configuration files, lockfiles or package.json."
            + "\n5. Reload the page and save the same screenshot as \(out)/with-change.png."
            + "\n6. Stop the dev server and every process you started."
            + "\n\nIn the `detail` field of your report write one line that starts with \"Page:\" and gives the"
            + " page's path, one line that starts with \"Files changed:\" and names the files you changed, and one"
            + " line that starts with \"Files read:\" and names the files you read, as paths relative to the"
            + " project, separated by commas. When a screenshot could not be made, say why in `detail`. `spoken`"
            + " is one short sentence."
            + steps)
    }

    public struct Reply: Sendable, Equatable {
        /// Now, then with the change; one when the run wrote only one.
        public var screens: [String]
        public var filesRead: [String]
        public var look: String = ""
    }

    /// From the last line starting with `name:`.
    public static func field(_ name: String, in text: String) -> String? {
        var found: String?
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " -*`"))
            guard let range = trimmed.range(of: name + ":", options: [.caseInsensitive, .anchored]) else { continue }
            found = trimmed[range.upperBound...].trimmingCharacters(in: .whitespaces)
        }
        return found
    }

    public static func paths(_ line: String?) -> [String] {
        (line ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " `*.")) }
            .filter { !$0.isEmpty && $0.lowercased() != "none" }
    }

    /// At most two showable HTML blocks; `nil` when none can be shown.
    public static func reply(_ text: String) -> Reply? {
        var screens: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "```") {
            let afterOpen = rest[open.upperBound...]
            let body = afterOpen.drop { $0 != "\n" }
            guard let close = body.range(of: "```") else { break }
            if let html = screen(String(body[..<close.lowerBound])) { screens.append(html) }
            rest = body[close.upperBound...]
        }
        if screens.isEmpty, let html = screen(text) { screens = [html] }
        guard !screens.isEmpty else { return nil }
        return Reply(screens: Array(screens.prefix(2)), filesRead: paths(field("Files read", in: text)),
                     look: field("Look", in: text) ?? "")
    }

    public static let namedFileCap = 8

    /// No spaces, a dot or a slash, in order, without repeats.
    public static func namedFiles(_ refs: [String]) -> [String] {
        var seen = Set<String>()
        return refs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains(" ") && ($0.contains("/") || $0.contains(".")) }
            .filter { seen.insert($0).inserted }
            .prefix(namedFileCap).map { $0 }
    }

    /// Used when the reply has no "Files read:" line. At most eight.
    public static func namedSourceFiles(_ text: String) -> [String] {
        let pattern = #"[A-Za-z0-9_\-./]+\.(swift|tsx|ts|jsx|js|css|scss|html|vue|svelte|kt|java|m|mm|h|xib|storyboard)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }.filter { $0.contains("/") && seen.insert($0).inserted }.prefix(8).map { $0 }
    }

    /// `nil` when not HTML or too long. Inline scripts run in the card's sandboxed frame, with no network.
    static func screen(_ value: String) -> String? {
        let html = value.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard html.hasPrefix("<"), html.count <= htmlCap else { return nil }
        return html
    }
}
