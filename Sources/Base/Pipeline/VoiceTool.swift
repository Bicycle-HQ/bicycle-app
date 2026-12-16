import Foundation

/// The tools the voice model may call. Descriptions are load-bearing: they bias the model against dispatching.
public struct VoiceTool: Sendable, Equatable {
    public let name: String
    public let description: String

    /// Whether the tool also requires `understood`, the sentence the person hears before anything runs.
    public let restatesUnderstanding: Bool

    enum Schema: Sendable, Equatable { case brief, cancelBackground, rerouteBackground, recall,
                                     openBrowserTab, browserRef, browserScroll, browserURL, browserStep }
    let schema: Schema

    init(name: String, description: String, restatesUnderstanding: Bool = false, schema: Schema = .brief) {
        self.name = name
        self.description = description
        self.restatesUnderstanding = restatesUnderstanding
        self.schema = schema
    }

    /// The one tier that reaches outside Canvas; the board picks its agent. The description is asserted by a test.
    public static let sendToSession = VoiceTool(
        name: "send_to_session",
        description: """
            Send a brief to this board's configured work session — an agent \
            with the user's authorized tools. Answer the part already \
            established by the conversation, the knowledge base, canvas and completed \
            answers before considering this tool. If the person explicitly asks \
            to inspect, check, verify, build, change or run something, or if \
            current project, connected-system, or web evidence is genuinely \
            required for the unanswered part, call this tool. Bicycle validates \
            the request. \
            Do not call merely \
            to improve or verify an answer the context already covers. \
            A confirmed inspection may read code, search the web or use the \
            user's connected services. Do not weigh up whether it is \
            safe to go: Bicycle reads the brief and asks the user first when \
            it could not be undone. The board's saved harness decides which \
            coding agent runs it; do not choose or name a different agent. \
            Do not announce, promise, or ask permission for this tool in your \
            prose: call it if it is needed and Bicycle presents its real status. \
            Never claim that work was sent, started, drawn, or merged without \
            the call; Bicycle, not you, asks "shall I go ahead?".
            """,
        restatesUnderstanding: true
    )

    public static let cancelBackgroundTask = VoiceTool(
        name: "cancel_background_task",
        description: "Stop active background work on this conversation when the person explicitly says stop or cancel it. Include task only when they named the task to stop; use all only when they explicitly said to stop every task. Never use this to stop work from another conversation.",
        schema: .cancelBackground)

    /// A running task's route can be changed; only Decide's plan calls it.
    /// The description's last two sentences stop the model reading "use Claude instead" as a cancel.
    public static let rerouteBackgroundTask = VoiceTool(
        name: "reroute_background_task",
        description: "Move work that is already running, a request Bicycle is holding for a route, or the most recent task if it has already finished, onto the harness, model or reasoning level the person just named. A sentence that only names a harness, a model or a reasoning level — \"use Claude instead\", \"use Sonnet\", \"Sol and medium thinking\" — means reroute: call this, not cancel_background_task and not send_to_session. Bicycle reads the route from the person's own words; include task only when they named which task to move.",
        schema: .rerouteBackground)

    /// Opens a browser tab at the model's url; with none, Canvas asks which page. Local and reversible: never asks or dispatches.
    public static let openBrowserTab = VoiceTool(
        name: "open_browser_tab",
        description: "Open the page that does what the person asked in a browser tab on the board. Put the full address in url: the link they gave, the site's address, or that site's own search page for their words. To load it in a tab already on the board, put that tab's id in tab; without tab, a new tab opens. Never dispatch a task for this request.",
        schema: .openBrowserTab)

    /// Read like an address bar: a host opens it, other words search Google, empty opens Google.
    public static let browserURLKey = "url"

    /// Island id of an existing browser tab; omitted opens a new tab.
    public static let browserTabKey = "tab"

    /// Searches board memory when the files in the turn do not cover the question. One extra round trip, only when chosen.
    public static let recall = VoiceTool(
        name: "recall",
        description: """
            Search the board's knowledge base (the project overview, job records, saved \
            sources and project documents) with a short query. Use it when the \
            files already in this turn do not cover the question, instead of \
            sending the question to an agent.
            """,
        schema: .recall)

    public static let queryKey = "query"

    // MARK: - One step on the browser tab in view

    static let browserStepRule = "Act only on refs from the page list in this turn. "
        + "For anything that needs more than one step, do not use the page tools."

    /// Offered only when the island in view is a browser tab. A click that submits a form asks first.
    public static let browserClick = VoiceTool(
        name: "browser_click",
        description: "Click one element on the page in the browser tab in view, by its ref from the page list, "
            + "such as e12. Clicking a button that submits a form asks the person first. " + browserStepRule,
        schema: .browserRef)

    public static let browserScroll = VoiceTool(
        name: "browser_scroll",
        description: "Scroll the page in the browser tab in view by one screen, up or down. " + browserStepRule,
        schema: .browserScroll)

    public static let browserBack = VoiceTool(
        name: "browser_back",
        description: "Go back one page in the browser tab in view. " + browserStepRule,
        schema: .browserStep)

    public static let browserForward = VoiceTool(
        name: "browser_forward",
        description: "Go forward one page in the browser tab in view. " + browserStepRule,
        schema: .browserStep)

    public static let browserNavigate = VoiceTool(
        name: "browser_navigate",
        description: "Load an address the person named in the browser tab in view, replacing its page. "
            + browserStepRule,
        schema: .browserURL)

    public static let browserPage: [VoiceTool] = [browserClick, browserScroll, browserBack, browserForward,
                                                  browserNavigate]

    public static let browserRefKey = "ref"
    public static let browserDirectionKey = "direction"

    public static let all: [VoiceTool] = [sendToSession, cancelBackgroundTask, rerouteBackgroundTask, openBrowserTab,
                                          recall] + browserPage

    /// Every tool but `recall` changes something, so a call to one is the turn's outcome.
    public static func acts(_ name: String) -> Bool {
        name != recall.name && all.contains { $0.name == name }
    }

    /// Still read so an in-flight call from before an update dispatches.
    public static let agentKey = "agent"

    /// App-owned, stamped by the turn router from the person's words; the model never chooses it.
    public static let backgroundHarnessKey = "_background_harness"
    public static let backgroundModelKey = "_background_model"
    public static let backgroundEffortKey = "_background_effort"
    /// Parsed from the person's words ("iterate 4 times"). Absent is one.
    public static let iterationsKey = "_iterations"

    public static func iterations(in input: [String: String]) -> Int {
        max(1, input[iterationsKey].flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 1)
    }

    public static func backgroundRoute(in input: [String: String]) -> BackgroundRoutePreference? {
        let harness = HarnessRoster.current.resolve(
            input[backgroundHarnessKey]?.trimmingCharacters(in: .whitespacesAndNewlines))
        let model = input[backgroundModelKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = input[backgroundEffortKey].flatMap {
            ReasoningEffort(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        let route = BackgroundRoutePreference(harness: harness,
                                              model: model?.isEmpty == false ? model : nil,
                                              effort: effort)
        return route.isEmpty ? nil : route
    }

    /// Absent, empty and unrecognised read as `.claude`, provisionally: `AppModel` replaces it with the board's harness.
    public static func verb(in input: [String: String]) -> LookupVerb {
        let registry = HarnessRoster.current
        return registry.resolve(input[agentKey]) ?? registry.defaultID
    }

    /// The dispatching model writes the understanding in the same call. Every clause is pinned by a test.
    static let understandingDescription = """
        One or two spoken sentences, in the user's own terms: what you are \
        about to have done and why you think that is what they want. This is \
        what they hear before anything runs, so say what you understood, not \
        what you will type.
        """

    private static let briefDescription = "What the session should do, in the user's own words."

    public static let readerKey = "reader"

    /// The listener describes the reader for the author, who never hears the person.
    /// It asks for the line on every how-it-works question; a permissive wording left it empty.
    public static let readerDescription = """
        Two short lines about who is asking, for the author who will draw \
        the answer: what this person asked earlier on this board and what \
        they already seem to know, and the kind of question this is. Always \
        fill this in when the question is about how something works; leave \
        it out only for a board's first factual question.
        """

    public static let formKey = "form"

    /// Verbs are named per case: a small model classifying without examples returns the same value every time.
    public static let formDescription = """
        How they asked to understand it, from the verb they used: walk (\"walk me through\", \
        \"step by step\", \"take an example\"), picture (\"show me\", \"draw\", \"what does it look like\"), \
        compare (\"versus\", \"difference\", \"which is better\"), what-if (\"what if\", \"how does X change with Y\"), \
        answer (a fact or a number). Leave it out when the question did not say.
        """

    public static let saidKey = "said"

    public static let intentKey = "intent"

    public static let intentDescription = """
        Whether the agent is being asked only to find something out ("read")         or to change, build or run something ("change").
        """

    /// "Never rephrase": a model given room to tidy turns this into a second brief.
    public static let saidDescription =
        "Their question in their own words, as you heard it. Never rephrase."

    /// `TaskRef.usesNotepad`. Not in any schema.
    public static let briefUsesNotepadKey = "_brief_uses_notepad"

    /// `TaskRef.notepadOutput`. Not in any schema.
    public static let notepadOutputKey = "_notepad_output"

    /// Stamped by `LLMProcessor` for the brief composer. Not in any schema.
    public static let dispatchUtteranceKey = "_dispatch_utterance"

    /// A held request this turn completes, stamped by `LLMProcessor`. Not in any schema.
    public static let heldRequestKey = "_held_request"

    /// Shared by both wire shapes so they cannot disagree.
    private var inputSchema: [String: Any] {
        switch schema {
        case .brief:
            var properties: [String: Any] = [
                "brief": ["type": "string", "description": Self.briefDescription]
            ]
            var required = ["brief"]
            if restatesUnderstanding {
                properties["understood"] = [
                    "type": "string", "description": Self.understandingDescription,
                ]
                // Required: a model skips an optional field.
                required.append("understood")
            }
            // Optional: a required field gets invented. Absent means the default reader.
            properties[Self.readerKey] = [
                "type": "string", "description": Self.readerDescription,
            ]
            // Optional: a required enum gets the first case. Unknown values are dropped by the gate.
            properties[Self.formKey] = [
                "type": "string",
                "enum": DispatchForm.allCases.map(\.rawValue),
                "description": Self.formDescription,
            ]
            properties[Self.saidKey] = [
                "type": "string", "description": Self.saidDescription,
            ]
            // Required: only the model knows which it meant. Absent or unknown reads as nil.
            properties[Self.intentKey] = [
                "type": "string",
                "enum": DispatchIntent.allCases.map(\.rawValue),
                "description": Self.intentDescription,
            ]
            required.append(Self.intentKey)
            return ["type": "object", "properties": properties, "required": required]
        case .cancelBackground:
            return ["type": "object", "properties": [
                "task": ["type": "string", "description": "The task to stop, or all when the person explicitly said every task."],
            ]]
        case .recall:
            return ["type": "object", "properties": [
                Self.queryKey: ["type": "string", "description": "What to find, in a few words."],
            ], "required": [Self.queryKey]]
        case .rerouteBackground:
            // No harness/model/effort fields: Canvas parses those from the utterance.
            return ["type": "object", "properties": [
                "task": ["type": "string", "description": "Which running task to move; omit when only one is running."],
            ]]
        case .openBrowserTab:
            return ["type": "object", "properties": [
                Self.browserURLKey: ["type": "string", "description": "The full address to open, such as https://example.org/search?q=their+words. Omit only when you cannot tell which page."],
                Self.browserTabKey: ["type": "string", "description": "The id of a browser tab already on the board to load the page in, when it is the site the person means. Omit to open a new tab."],
            ]]
        case .browserRef:
            return ["type": "object", "properties": [
                Self.browserRefKey: ["type": "string", "description": "The element's ref from the page list, such as e12."],
            ], "required": [Self.browserRefKey]]
        case .browserScroll:
            return ["type": "object", "properties": [
                Self.browserDirectionKey: ["type": "string", "enum": ["up", "down"], "description": "Which way to scroll."],
            ], "required": [Self.browserDirectionKey]]
        case .browserURL:
            return ["type": "object", "properties": [
                Self.browserURLKey: ["type": "string", "description": "The address to load, such as example.org/page."],
            ], "required": [Self.browserURLKey]]
        case .browserStep:
            return ["type": "object", "properties": [String: Any]()]
        }
    }

    /// OpenAI Responses shape: `parameters` instead of `input_schema`.
    public var openAIJSON: [String: Any] {
        ["type": "function", "name": name, "description": description, "parameters": inputSchema]
    }

    /// Chat completions nests the tool in `function`; the flat shape is accepted and ignored, so it is tested.
    public var chatCompletionsJSON: [String: Any] {
        ["type": "function",
         "function": ["name": name, "description": description, "parameters": inputSchema]]
    }

    /// A wrong shape means the model silently never dispatches, so it is tested.
    public var anthropicJSON: [String: Any] {
        ["name": name, "description": description, "input_schema": inputSchema]
    }
}
