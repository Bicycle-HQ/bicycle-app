import Base
import Decide
import Foundation
import Runtime
import Work

// Feature segments: the voice model words each line from goals (`featureLine`); Jev reads each reply by meaning (`FeatureReader`).

enum FeatureSegment: String, Codable, Sendable, CaseIterable {
    /// With nothing connected this stands in for `otherTools`, asking which tools they use.
    case apps
    case otherTools
    case browser
    case writing
    /// Without Screen Recording it asks to turn that on instead.
    case laser
    case map
    /// Asks only when a permission is missing.
    case permissions

    static func order(hasApps: Bool) -> [FeatureSegment] {
        hasApps ? allCases : [.apps, .browser, .writing, .laser, .map, .permissions]
    }

    var asks: Bool { self != .browser && self != .map }

    var traceName: String { "feature_" + rawValue }
}

/// Each is checked the way its feature checks it (`MacPermissions`).
enum TourPermission: String, Sendable, CaseIterable {
    case optionKey, notifications, laser

    var macPermission: String {
        switch self {
        case .optionKey: "Accessibility"
        case .notifications: "Notifications"
        case .laser: "Screen Recording"
        }
    }

    var kind: PermissionAsks.Kind {
        switch self {
        case .optionKey: .accessibility
        case .notifications: .notifications
        case .laser: .screenRecording
        }
    }

    var fact: String {
        switch self {
        case .optionKey:
            "The Option key: press Option once anywhere on the Mac to start talking to Bicycle, and again to stop. "
                + "It needs the Accessibility permission."
        case .notifications:
            "Notifications: wherever they are on the Mac, Bicycle sends a notification when an agent finishes or "
                + "needs them. It needs the Notifications permission."
        case .laser:
            "The Laser: it needs the Screen Recording permission, so Bicycle can see what they mark."
        }
    }

    var short: String {
        switch self {
        case .optionKey: "the Option key needs Accessibility"
        case .notifications: "notifications need the Notifications permission"
        case .laser: "the Laser needs Screen Recording"
        }
    }

    static let settingsFact = "They can set up every permission from Bicycle's Settings, on the Permissions page."
}

struct TourPermissionState: Sendable, Equatable {
    var laserMissing = false
    var missing: [TourPermission] = []

    func asksPermission(_ segment: FeatureSegment) -> Bool {
        (segment == .laser && laserMissing) || (segment == .permissions && !missing.isEmpty)
    }
}

/// A public page needing no login, picked from the tools they named; Bicycle's docs when none is known.
struct BrowserPage: Sendable, Equatable {
    var name: String
    var url: String

    static let bicycleDocs = BrowserPage(name: "Bicycle's docs", url: "https://usebicycle.app/docs")

    static let known: [(words: [String], page: BrowserPage)] = [
        (["gmail"], .init(name: "the Gmail help center", url: "https://support.google.com/mail")),
        (["google calendar"], .init(name: "the Google Calendar help center", url: "https://support.google.com/calendar")),
        (["google docs"], .init(name: "the Google Docs help center", url: "https://support.google.com/docs")),
        (["google sheets"], .init(name: "the Google Sheets help center", url: "https://support.google.com/docs")),
        (["google drive"], .init(name: "the Google Drive help center", url: "https://support.google.com/drive")),
        (["slack"], .init(name: "the Slack help center", url: "https://slack.com/help")),
        (["notion"], .init(name: "the Notion help center", url: "https://www.notion.com/help")),
        (["linear"], .init(name: "the Linear docs", url: "https://linear.app/docs")),
        (["github"], .init(name: "the GitHub docs", url: "https://docs.github.com")),
        (["figma"], .init(name: "the Figma help center", url: "https://help.figma.com")),
        (["jira"], .init(name: "the Jira docs", url: "https://support.atlassian.com/jira-software-cloud/")),
        (["confluence"], .init(name: "the Confluence docs", url: "https://support.atlassian.com/confluence-cloud/")),
        (["asana"], .init(name: "the Asana guide", url: "https://asana.com/guide")),
        (["trello"], .init(name: "the Trello help center", url: "https://support.atlassian.com/trello/")),
        (["clickup"], .init(name: "the ClickUp help center", url: "https://help.clickup.com")),
        (["airtable"], .init(name: "the Airtable help center", url: "https://support.airtable.com")),
        (["hubspot"], .init(name: "the HubSpot knowledge base", url: "https://knowledge.hubspot.com")),
        (["salesforce"], .init(name: "the Salesforce help", url: "https://help.salesforce.com")),
        (["zoom"], .init(name: "the Zoom support center", url: "https://support.zoom.com")),
        (["discord"], .init(name: "the Discord help center", url: "https://support.discord.com")),
        (["canva"], .init(name: "the Canva help center", url: "https://www.canva.com/help/")),
        (["miro"], .init(name: "the Miro help center", url: "https://help.miro.com")),
        (["shopify"], .init(name: "the Shopify help center", url: "https://help.shopify.com")),
        (["stripe"], .init(name: "the Stripe docs", url: "https://docs.stripe.com")),
        (["vercel"], .init(name: "the Vercel docs", url: "https://vercel.com/docs")),
        (["supabase"], .init(name: "the Supabase docs", url: "https://supabase.com/docs")),
        (["posthog"], .init(name: "the PostHog docs", url: "https://posthog.com/docs")),
        (["mixpanel"], .init(name: "the Mixpanel docs", url: "https://docs.mixpanel.com")),
        (["webflow"], .init(name: "Webflow University", url: "https://university.webflow.com")),
        (["wordpress"], .init(name: "the WordPress docs", url: "https://wordpress.org/documentation/")),
        (["outlook", "excel", "word", "powerpoint", "teams"],
         .init(name: "Microsoft support", url: "https://support.microsoft.com")),
        (["zendesk"], .init(name: "the Zendesk help center", url: "https://support.zendesk.com")),
        (["intercom"], .init(name: "the Intercom help center", url: "https://www.intercom.com/help")),
    ]

    /// A tool none of their agents reaches comes first.
    static func pick(told: [String], connected: Set<String>) -> BrowserPage {
        let said = " " + String(told.joined(separator: " ").lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : " " }) + " "
        var found: [(at: String.Index, words: [String], page: BrowserPage)] = []
        for entry in known {
            let hits = entry.words.compactMap { said.range(of: " \($0) ")?.lowerBound }
            if let first = hits.min() { found.append((first, entry.words, entry.page)) }
        }
        found.sort { $0.at < $1.at }
        let unconnected = found.first { entry in
            !entry.words.contains { connected.contains($0.replacingOccurrences(of: " ", with: "")) }
        }
        return (unconnected ?? found.first)?.page ?? bicycleDocs
    }
}

struct FeatureSnapshot: Sendable {
    var segment: FeatureSegment
    var permissions = TourPermissionState()
    var apps: [GuideConnections.AgentApps] = []
    var composio: [String] = []
    var hasApps = false
    var transcript: [String] = []
    var otherToolsAnswers = 0
    var otherToolsTold: [String] = []
    var pageTitle: String?
    var pageURL: String?
    var pageText: String?
    var opened: BrowserPage?
    var task: String?
    var taskWrites = false
    var taskState: String?
    var usage: [String] = []
    var offer: String?
    var shownApps: [String] = []
    var moreApps = 0
    var onBoard: [String] = []
    var ending = false
    var sideQuestions = 0
    /// False once an earlier segment ended unanswered: the segment shows its feature and asks nothing.
    var asks = true
}

// MARK: - Connected apps

enum GuideConnections {
    struct AgentApps: Sendable, Equatable {
        var agent: String
        var names: [String]
    }

    struct Reading: Sendable {
        var apps: [AgentApps]
        var composio: [String]
        var hasApps: Bool { apps.contains { !$0.names.isEmpty } || !composio.isEmpty }
    }

    static func read(agents: [GuideTour.Agent],
                     reports: [HarnessID: ConnectedAppsListing.Report],
                     composio known: [String]? = nil) async -> Reading {
        let home = NSHomeDirectory()
        let read = await OffPool.run { () -> (apps: [AgentApps], composio: Bool) in
            let composioURLs = ComposioToolkits.serverNamesWithComposioURL(cwd: home, home: home)
            var hasComposio = false
            var apps: [AgentApps] = []
            for agent in agents {
                var names: [String] = []
                let checked = (reports[agent.id]?.entries ?? []).filter { ($0.status ?? .connected) == .connected }
                // Only servers the person connected count; Bicycle's own, `ccd_*`, bridges and UUID-named servers never do (`AgentAppUsage.isInternal`).
                for entry in ConnectedAppsListing.fileEntries(for: agent.id, cwd: home, home: home) + checked {
                    if AgentAppUsage.isInternal(entry.name) { continue }
                    if ComposioToolkits.isComposio(serverName: entry.name, composioURLNames: composioURLs) {
                        hasComposio = true
                        continue
                    }
                    let name = ComposioToolkits.displayName(slug: entry.name)
                    if !names.contains(name) { names.append(name) }
                }
                apps.append(AgentApps(agent: agent.name, names: names))
            }
            return (apps, hasComposio)
        }
        var composio: [String] = []
        if read.composio, let known {
            composio = known
        } else if read.composio, case let .toolkits(connected, _) = await ComposioToolkits.read() {
            composio = connected.map(\.displayName)
        }
        return Reading(apps: read.apps, composio: composio)
    }

    static func uniqueApps(_ reading: Reading) -> [(name: String, agents: [String])] {
        var order: [String] = []
        var agents: [String: [String]] = [:]
        func note(_ name: String, _ agent: String) {
            if agents[name] == nil { order.append(name) }
            if !(agents[name] ?? []).contains(agent) { agents[name, default: []].append(agent) }
        }
        for group in reading.apps {
            for name in group.names { note(name, group.agent) }
        }
        for name in reading.composio { note(name, "Composio") }
        return order.map { ($0, agents[$0] ?? []) }
    }

    // MARK: Usable for the apps step's agent

    struct UsableApp: Sendable, Equatable {
        var app: String
        var server: String
        var tools: [String]

        var sentence: String {
            "\(app) (connector \(server)" + (tools.isEmpty ? "" : ", tools: " + tools.prefix(6).joined(separator: ", "))
                + ")"
        }
    }

    /// Only apps whose server is connected for the task's agent are offered; an unloaded connector sent the agent to a login page.
    struct Usability: Sendable {
        var agent: String
        /// Without a check the config files are trusted, with no status.
        var checked: Bool
        var usable: [UsableApp]
        var unusable: [(app: String, reason: String)]

        func usable(_ name: String) -> UsableApp? {
            usable.first { GuideConnections.sameApp($0.app, name) }
        }

        var traceLine: String {
            "guide tour v2 apps usable agent=\(agent) checked=\(checked)"
                + " usable=\(usable.isEmpty ? "-" : usable.map { "\($0.app)(\($0.server))" }.joined(separator: ","))"
                + " unusable=\(unusable.isEmpty ? "-" : unusable.map { "\($0.app):\($0.reason)" }.joined(separator: ","))"
        }
    }

    nonisolated static func sameApp(_ a: String, _ b: String) -> Bool {
        let ka = AgentAppUsage.appKey(a), kb = AgentAppUsage.appKey(b)
        guard !ka.isEmpty, !kb.isEmpty else { return false }
        if ka == kb { return true }
        return min(ka.count, kb.count) >= 4 && (ka.contains(kb) || kb.contains(ka))
    }

    nonisolated static func usability(agent: String, report: ConnectedAppsListing.Report?,
                                      fileEntries: [ConnectedAppsListing.Entry], composio: [String],
                                      composioURLNames: Set<String>, candidates: [String]) -> Usability {
        let entries = (report?.entries ?? fileEntries).filter { !AgentAppUsage.isInternal($0.name) }
        let composioEntries = entries.filter {
            ComposioToolkits.isComposio(serverName: $0.name, composioURLNames: composioURLNames)
        }
        let composioUp = composioEntries.contains { report == nil || $0.status == .connected }
        var usable: [UsableApp] = []
        var unusable: [(app: String, reason: String)] = []
        var seen = Set<String>()
        for name in candidates {
            let key = AgentAppUsage.appKey(name)
            guard !key.isEmpty, !AgentAppUsage.isInternal(name), seen.insert(key).inserted else { continue }
            let matching = entries.filter { sameApp($0.name, name) && !composioEntries.contains($0) }
            if let up = matching.first(where: { report == nil || $0.status == .connected }) {
                usable.append(UsableApp(app: name, server: up.name, tools: up.tools ?? []))
            } else if composio.contains(where: { sameApp($0, name) }) {
                if composioUp {
                    let server = composioEntries.first { report == nil || $0.status == .connected }
                    usable.append(UsableApp(app: name, server: server?.name ?? "Composio", tools: server?.tools ?? []))
                } else {
                    unusable.append((name, "composio not connected"))
                }
            } else if !matching.isEmpty {
                let words = matching.map { $0.status?.displayWord ?? "unknown" }
                unusable.append((name, Array(Set(words)).sorted().joined(separator: "+")))
            } else {
                unusable.append((name, "not set up for \(agent)"))
            }
        }
        return Usability(agent: agent, checked: report != nil, usable: usable, unusable: unusable)
    }

    /// A name with no logo is a server or tool, not an app.
    static func logos(for reading: Reading) async -> [String: String] {
        let names = uniqueApps(reading).map(\.name)
        guard !names.isEmpty else { return [:] }
        let hosts = await OffPool.run { AgentAppUsage.serverHosts(home: NSHomeDirectory()) }
        let apps = names.map { name in
            let key = AgentAppUsage.appKey(name)
            return AppUsage.App(key: key, name: name, domain: hosts[key], calls: 0, actions: [])
        }
        let byKey = await AppLogos.logos(for: apps)
        var found: [String: String] = [:]
        for app in apps {
            if let logo = byKey[app.key] { found[app.name] = logo }
        }
        return found
    }

    static let shownLimit = 8

    static func shown(_ reading: Reading, logos: [String: String])
        -> (apps: [(name: String, agents: [String], logo: String)], more: Int) {
        let all = uniqueApps(reading)
        let withLogo = all.compactMap { app in logos[app.name].map { (app.name, app.agents, $0) } }
        let apps = Array(withLogo.prefix(shownLimit))
        return (apps, all.count - apps.count)
    }

    static func appsCardText(reading: Reading, logos: [String: String]) -> String {
        let s = OpenUILang.string
        let (apps, more) = shown(reading, logos: logos)
        var children = ["h"]
        var lines = [
            OpenUILang.statement("h", "CardHeader(\(s("Connected here")), "
                                 + "\(s("Apps your agents on this Mac can reach")))"),
        ]
        if apps.isEmpty {
            let agentIcon = GuideIcon(.bot, ink: "#1d4ed8", tint: "#dbeafe")
            let offIcon = GuideIcon(.bot, ink: "#6b7280", tint: "#f3f4f6")
            var rows = reading.apps.map { group in
                (group.agent, group.names.isEmpty ? "No apps connected yet"
                    : group.names.count == 1 ? "Reaches 1 app or tool" : "Reaches \(group.names.count) apps and tools",
                 group.names.isEmpty ? offIcon : agentIcon)
            }
            if !reading.composio.isEmpty {
                rows.append(("Inside Composio", "\(reading.composio.count) apps connected through Composio",
                             GuideIcon(.plug, ink: "#047857", tint: "#d1fae5")))
            }
            for (index, row) in rows.enumerated() {
                let n = index + 1
                let image = "{src: \(s(row.2.dataURL)), alt: \(s(row.0))}"
                lines.append(OpenUILang.statement("l\(n)", "ListBlock([c\(n)], \(s("image")))"))
                lines.append(OpenUILang.statement("c\(n)", "ListItem(\(s(row.0)), \(s(row.1)), \(image))"))
                children.append("l\(n)")
            }
        } else {
            for (index, app) in apps.enumerated() {
                let n = index + 1
                let image = "{src: \(s(app.logo)), alt: \(s(app.name))}"
                let through = "Through " + app.agents.joined(separator: ", ")
                lines.append(OpenUILang.statement("l\(n)", "ListBlock([c\(n)], \(s("image")))"))
                lines.append(OpenUILang.statement("c\(n)", "ListItem(\(s(app.name)), \(s(through)), \(image))"))
                children.append("l\(n)")
            }
            if more > 0 {
                lines.append(OpenUILang.statement("lm", "ListBlock([cm])"))
                lines.append(OpenUILang.statement("cm", "ListItem(\(s("+\(more) more")), "
                                                  + "\(s("Other tools and servers your agents reach")))"))
                children.append("lm")
            }
        }
        lines.insert(OpenUILang.statement("root", "Card(\(OpenUILang.list(children)))"), at: 0)
        return lines.joined(separator: "\n")
    }

    static func sentence(_ apps: [AgentApps], composio: [String]) -> String {
        var parts = apps.map { "\($0.agent): " + ($0.names.isEmpty ? "none" : $0.names.joined(separator: ", ")) }
        if !composio.isEmpty { parts.append("inside Composio: " + composio.joined(separator: ", ")) }
        return parts.joined(separator: "; ")
    }
}

// MARK: - Reading each reply

struct FeatureReading: Sendable {
    var choice: String?
    var confidence: Double = 0
    var writes = false
}

/// Replies are read by meaning, never word lists.
enum FeatureReader {
    static let choiceKey = "guide_feature_reply"
    static let writesKey = "guide_feature_task_writes"
    static let floor = 0.5
    static let timeout: TimeInterval = 3

    /// `unclear` covers a question back, a tangent and a cut-off reply.
    static let sideQuestionKey = "side_question"

    static let ackKey = "ack"

    /// Covers mishearings such as "Know it." for "No it.".
    static let soundsLikeNo = ", or a reply that sounds like no even if it was heard as another word "
        + "(know, no it, nah, nope)"

    static func choices(_ segment: FeatureSegment, hasApps: Bool = true,
                        asksPermission: Bool = false) -> [String: String] {
        var criteria: [String: String]
        switch segment {
        case .laser where asksPermission, .permissions:
            criteria = [
                "yes": "They want to turn it on now",
                "no": "They do not want to turn it on" + soundsLikeNo,
                "later": "They say later, not now, or another time",
                "question": "They ask a question about the permission, why it is needed, or what it does",
            ]
        case .apps where !hasApps:
            criteria = [
                "names_tools": "They name tools, apps or sites they use day to day, or say what they use them for "
                    + "(for example: Gmail and Slack, mostly my calendar)",
                "none": "They say they use none of these, or nothing comes to mind",
                "question": "They ask a question about connecting tools or what Bicycle or their agent could do "
                    + "with them",
                "no": "They decline, or say not now" + soundsLikeNo,
            ]
        case .apps:
            criteria = [
                "yes": "They agree to have the offered task done now, or they ask to have it or another task done "
                    + "now with these apps (for example: pull my latest Linear issue, list my open tickets)",
                "question": "They ask a question about these apps or what Bicycle or their agent can do with them "
                    + "(for example: can I also send emails?)",
                "no": "They decline, or say not now" + soundsLikeNo,
            ]
        case .otherTools:
            criteria = [
                "names_tools": "They name tools, apps or sites they use in their work, or say what they use them for",
                "browser_use": "They say much of their work happens in a web browser, in tabs or on websites",
                "none": "They say they use no other tools, or nothing comes to mind",
                "question": "They ask a question about what was asked",
            ]
        case .browser, .map:
            criteria = [:]
        case .writing:
            criteria = [
                "yes": "They write such things, often or sometimes",
                "no": "They do not write such things, or decline" + soundsLikeNo,
            ]
        case .laser:
            criteria = [
                "tried": "They point at, mark or circle something, or ask about something on the screen",
                "declines": "They do not want to try it now",
            ]
        }
        criteria["unclear"] = segment == .apps || segment == .otherTools || asksPermission
            ? "A reply that sounds cut off or unfinished, or that cannot be understood"
            : "A question back about what was asked, or a reply that sounds cut off or unfinished"
        // A second side question ends the segment (`GuideTourV2.applyFeatureRead`).
        criteria[ackKey] = "Only a short acknowledgement with nothing else in it, such as okay, sure, got it, fine, "
            + "right, thanks, after Bicycle has already replied in this part. Never a reply that sounds like no "
            + "(know, no it, nah, nope)"
        criteria[sideQuestionKey] = "They ask about, or talk about, something other than canvas_asked and this part's "
            + "topic: the task running in the background, the board, the tour, or any other subject"
        return criteria
    }

    static func read(segment: FeatureSegment, hasApps: Bool = true, asksPermission: Bool = false, asked: String,
                     reply: String, transcript: [String]) async -> FeatureReading? {
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else {
            Trace.line("guide tour v2 feature read skipped reason=system-one-not-configured")
            return nil
        }
        var questions: [String: Any] = [choiceKey: [
            "type": "choice",
            "instructions": "What does latest_reply do, as a reply to canvas_asked?",
            "criteria": choices(segment, hasApps: hasApps, asksPermission: asksPermission),
        ] as [String: Any]]
        if segment == .apps, hasApps {
            questions[writesKey] = [
                "type": "noul",
                "instructions": "Across the conversation: does the task they want done change something in their "
                    + "apps (create, send, post, delete or edit something), rather than only read, pull, sort or "
                    + "summarise?",
                "criteria": ["true": "It changes something", "false": "It only reads, or no task is named yet"],
            ] as [String: Any]
        }
        let state: [String: Any] = [
            "conversation": transcript,
            "canvas_asked": asked,
            "latest_reply": reply,
            "transcript_note": "Bicycle, an app, is showing a new user one of its features on a voice call. The "
                + "lines are a speech transcript, oldest first; a question mark may be only a rising voice.",
        ]
        do {
            let request = try SystemOneRoute.request(endpoint: endpoint, state: state, questions: questions,
                                                     timeout: timeout)
            let traceID = ModelTrace.request(component: "jev.guide_feature_read", request: request)
            let (data, response) = try await BicycleAuthorization.data(for: request)
            ModelTrace.response(traceID, status: (response as? HTTPURLResponse)?.statusCode, body: data)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = root["answers"] as? [String: Any] else {
                ModelTrace.finish(traceID, error: "no answers")
                Trace.line("guide tour v2 feature read failed detail=no answers")
                return nil
            }
            ModelTrace.finish(traceID)
            var reading = FeatureReading()
            if let answer = answers[choiceKey] as? [String: Any], let choice = answer["choice"] as? String {
                reading.confidence = (answer["confidence"] as? NSNumber)?.doubleValue ?? 0
                reading.choice = reading.confidence >= floor ? choice : nil
            }
            reading.writes = (((answers[writesKey] as? [String: Any])?["noul"] as? NSNumber)?.doubleValue ?? 0) >= 0.5
            return reading
        } catch {
            Trace.line("guide tour v2 feature read failed detail=\(error.localizedDescription)")
            return nil
        }
    }
}

extension FeatureReader {
    static let promiseKey = "guide_feature_reply_promises_work"

    /// By meaning, never a word list. Nil when Jev is not configured or did not answer.
    static func promisesWork(reply: String, transcript: [String]) async -> Bool? {
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else { return nil }
        let questions: [String: Any] = [promiseKey: [
            "type": "noul",
            "instructions": "Does bicycle_reply say that Bicycle or their agent is doing, pulling, fetching, "
                + "sending or starting a task for them now or right away (for example: I'll pull up your latest "
                + "issue now; it's on its way to the board)? An offer or a question about doing it is not a "
                + "promise.",
            "criteria": ["true": "It says the work is being done or started now",
                         "false": "It only answers, explains, offers or asks"],
        ] as [String: Any]]
        let state: [String: Any] = [
            "conversation": transcript,
            "bicycle_reply": reply,
            "transcript_note": "Bicycle, an app, is showing a new user what it does with their connected apps on "
                + "a voice call. The lines are a speech transcript, oldest first.",
        ]
        do {
            let request = try SystemOneRoute.request(endpoint: endpoint, state: state, questions: questions,
                                                     timeout: timeout)
            let traceID = ModelTrace.request(component: "jev.guide_feature_promise", request: request)
            let (data, response) = try await BicycleAuthorization.data(for: request)
            ModelTrace.response(traceID, status: (response as? HTTPURLResponse)?.statusCode, body: data)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = root["answers"] as? [String: Any],
                  let value = ((answers[promiseKey] as? [String: Any])?["noul"] as? NSNumber)?.doubleValue else {
                ModelTrace.finish(traceID, error: "no answers")
                Trace.line("guide tour v2 feature apps promise read failed detail=no answers")
                return nil
            }
            ModelTrace.finish(traceID)
            return value >= 0.5
        } catch {
            Trace.line("guide tour v2 feature apps promise read failed detail=\(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - The read-only offer

struct AppsOffer: Sendable {
    var app: String
    var action: String
    var count: Int
    var samples: [String]

    var sentence: String {
        "\(app) \(action) (used \(count) times" + (samples.isEmpty ? "" : ", e.g. " + samples.prefix(2).joined(separator: "; "))
            + ")"
    }
}

extension FeatureReader {
    static let readActionKey = "guide_apps_read_action"

    /// By meaning, never a verb list.
    static func pickReadAction(_ usage: AppUsage) async -> AppsOffer? {
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else { return nil }
        var candidates: [AppsOffer] = []
        for app in usage.apps.prefix(4) {
            for action in app.actions.prefix(4) {
                candidates.append(AppsOffer(app: app.name, action: action.name, count: action.count,
                                            samples: action.samples))
            }
        }
        candidates.sort { $0.count > $1.count }
        candidates = Array(candidates.prefix(10))
        guard !candidates.isEmpty else { return nil }
        var criteria: [String: String] = [:]
        for (index, candidate) in candidates.enumerated() {
            criteria["a\(index + 1)"] = "The action \(candidate.sentence)"
        }
        criteria["none"] = "None of the listed actions only reads"
        let questions: [String: Any] = [readActionKey: [
            "type": "choice",
            "instructions": "These are tools a person's AI agent called in their apps, most used first. Which one "
                + "only reads (looks something up, lists, searches, fetches or queries) and never creates, changes, "
                + "sends or deletes anything? Among those that only read, pick the one used most.",
            "criteria": criteria,
        ] as [String: Any]]
        let state: [String: Any] = [
            "actions": candidates.map(\.sentence),
            "note": "Tool names come from the apps' own APIs; read each by what it does.",
        ]
        do {
            let request = try SystemOneRoute.request(endpoint: endpoint, state: state, questions: questions,
                                                     timeout: timeout)
            let traceID = ModelTrace.request(component: "jev.guide_apps_read_action", request: request)
            let (data, response) = try await BicycleAuthorization.data(for: request)
            ModelTrace.response(traceID, status: (response as? HTTPURLResponse)?.statusCode, body: data)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = root["answers"] as? [String: Any],
                  let answer = answers[readActionKey] as? [String: Any],
                  let choice = answer["choice"] as? String else {
                ModelTrace.finish(traceID, error: "no answers")
                return nil
            }
            ModelTrace.finish(traceID)
            let confidence = (answer["confidence"] as? NSNumber)?.doubleValue ?? 0
            guard confidence >= floor, choice.hasPrefix("a"), let n = Int(choice.dropFirst()),
                  candidates.indices.contains(n - 1) else { return nil }
            return candidates[n - 1]
        } catch {
            Trace.line("guide tour v2 apps read action failed detail=\(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - What the voice model is told

extension GuideTourV2 {
    nonisolated static let featureSilence: TimeInterval = 15

    nonisolated static let reaskSilence: TimeInterval = 6

    nonisolated static let featureSilenceAfterSilence: TimeInterval = 8
    nonisolated static let silencesBeforeQuiet = 2

    nonisolated static let sideQuestionsPerSegment = 2
    nonisolated static let offTopicTwice = "off_topic_twice"

    nonisolated static let statementBeat: TimeInterval = 2

    nonisolated static func pointerRule(_ keys: [String], required: Bool = false) -> String {
        let named = ControlPointer.controls.filter { keys.contains($0.key) }
        guard !named.isEmpty else { return "" }
        let phrases: String = named.map { "\($0.name), write ⟨pt:\($0.key)⟩ right before its name" }
            .joined(separator: "; ")
        var rule = "When you name " + phrases
        rule += ". A red laser circles that control on screen as those words play. The marker is silent: never say "
        rule += "it, write each one at most once, and never write any other marker."
        if required {
            let markers: String = named.map { "⟨pt:\($0.key)⟩" }.joined(separator: " and ")
            rule += " This line names it, so it must carry " + markers + " exactly once; the marker is part of your reply."
        }
        return rule
    }

    nonisolated static func pointerControl(_ segment: FeatureSegment, quiet: Bool) -> String? {
        switch segment {
        case .apps, .otherTools: nil
        case .browser: ControlPointer.browserButton
        case .writing: quiet ? ControlPointer.docButton : nil
        case .laser: ControlPointer.laserButton
        case .map: ControlPointer.minimap
        case .permissions: nil
        }
    }

    nonisolated static func pointerControl(_ segment: FeatureSegment, asks: Bool) -> String? {
        guard !asks else { return pointerControl(segment, quiet: false) }
        switch segment {
        case .apps, .otherTools: return nil
        case .browser: return ControlPointer.browserButton
        case .writing: return ControlPointer.docButton
        case .laser: return ControlPointer.laserButton
        case .map: return ControlPointer.minimap
        case .permissions: return nil
        }
    }

    /// Lines often come back without their marker, so it goes at the line's start.
    nonisolated static func withPointer(_ line: String, control: String?) -> (line: String, added: Bool) {
        guard let control, !line.contains("⟨pt:") else { return (line, false) }
        return ("⟨pt:\(control)⟩" + line, true)
    }

    nonisolated static let featureGoal = "The aim of this part of the tour: help them see how Bicycle fits their "
        + "day-to-day work."

    nonisolated static func featureSpoken(goal: String, facts: [String]) -> String {
        spokenInstructions(goal: featureGoal + " " + goal, facts: facts)
    }

    nonisolated static let spokenLengthRule = "Keep the whole line to 30 words or fewer."

    nonisolated static let otherToolsFollowUps = 2

    nonisolated static var featuresOpeningInstructions: String {
        featureSpoken(
            goal: "In one short sentence (20 words or fewer), without asking anything: for the next few minutes you "
                + "will show them how Bicycle fits into their day-to-day work, on their own setup.",
            facts: [])
    }

    nonisolated static let featuresOpeningFallbackLine = "For the next few minutes, let me show you how Bicycle "
        + "fits into your day-to-day work."

    nonisolated static func browserTieBackInstructions(hasApps: Bool, told: [String],
                                                       page: BrowserPage? = nil) -> String {
        let page = page ?? .bicycleDocs
        return featureSpoken(
            goal: "Show them the browser on the board. Two short sentences, 30 words or fewer in all, asking "
                + "nothing. First sentence, what it is for: when a tool they use isn't hooked up to their agents, "
                + "or they just want to look at a page, they open it right here, naming the browser button. Second "
                + "sentence: you are opening " + page.name + " now"
                + (told.isEmpty ? "" : ", tied to a tool they named when the page is for one")
                + ". Never say \"connector\". "
                + pointerRule([ControlPointer.browserButton], required: true),
            facts: ["The page being opened: \(page.name) (\(page.url)). It is public and needs no login.",
                    browseByVoiceFact]
                + (told.isEmpty ? [] : ["What they said about their tools, in their words: "
                                        + told.joined(separator: " / ")]))
    }

    /// Speech says "the map at the bottom right", never "minimap".
    nonisolated static let mapFact = "The map at the bottom right of the board shows the whole board with a "
        + "list of its islands under it. Clicking an island in the list jumps to it; clicking or dragging in the map "
        + "moves the view to that spot. That is all it does."

    nonisolated static func mapStatementInstructions(rule: String) -> String {
        featureSpoken(
            goal: "Show them the map at the bottom right. In one or two short sentences (25 words or fewer): to get "
                + "anywhere on the board, they click an island in its list, or drag in the map; call it the map at "
                + "the bottom right, never the minimap. Say "
                + "nothing else it does. Ask nothing and end without a question." + rule + " "
                + pointerRule([ControlPointer.minimap], required: true),
            facts: [mapFact])
    }

    nonisolated static let mapFallbackLine = "To get anywhere on the board, click an island in "
        + "⟨pt:\(ControlPointer.minimap)⟩the map's list at the bottom right, or drag in the map."

    nonisolated static func browserTieBackFallbackLine(_ page: BrowserPage?) -> String {
        "When a tool isn't hooked up to your agents, or you just want a page, open it right here from "
            + "⟨pt:\(ControlPointer.browserButton)⟩this button. I'm opening \((page ?? .bicycleDocs).name) now."
    }

    nonisolated static let browseByVoiceFact = "If they ask you to use or drive their browser by voice (click, fill "
        + "in, browse for them): that is an experimental setting they need to turn on themselves, \"Browse websites "
        + "by voice (experimental)\", in Bicycle's Settings, on the UI page, under Browser tabs. Never say it is on."

    nonisolated static func featureOpeningInstructions(_ segment: FeatureSegment, agent: String, hasApps: Bool,
                                                       usage: [String] = [], offer: AppsOffer? = nil,
                                                       shownApps: [String] = [], moreApps: Int = 0,
                                                       otherToolsTold: [String] = [], asks: Bool = true,
                                                       usableApps: [String]? = nil,
                                                       permissions: TourPermissionState = .init(),
                                                       browserPage: BrowserPage? = nil) -> String {
        let cardApps = shownApps.isEmpty ? nil : "The apps on the card, each with its logo: "
            + shownApps.joined(separator: ", ")
            + (moreApps > 0 ? "; and \(moreApps) other tools and servers, not named on the card" : "") + "."
        if segment == .browser {
            return browserTieBackInstructions(hasApps: hasApps, told: otherToolsTold, page: browserPage)
        }
        if !asks {
            return featureStatementInstructions(segment, agent: agent, hasApps: hasApps, usage: usage,
                                                cardApps: cardApps, permissions: permissions)
        }
        if segment == .permissions, permissions.missing.isEmpty {
            return featureStatementInstructions(segment, agent: agent, usage: usage, cardApps: cardApps,
                                                permissions: permissions)
        }
        switch segment {
        case .laser where permissions.laserMissing:
            return featureSpoken(
                goal: "Show them the laser. In two or three short sentences (30 words or fewer): to show you anything, "
                    + "they turn on the Laser, point at it and talk; then say in plain words that the laser needs "
                    + "a macOS permission that is not on yet, naming it, and why; then ask whether they want to turn "
                    + "it on right now. End with that question. "
                    + pointerRule([ControlPointer.laserButton], required: true),
                facts: [TourPermission.laser.fact, "Screen Recording is not on for Bicycle yet.",
                        TourPermission.settingsFact])
        case .permissions:
            return featureSpoken(
                goal: "The tour is nearly over: this part wraps up the macOS permissions some features need. In two "
                    + "or three short sentences (30 words or fewer): some features need macOS permissions, and they "
                    + "can set them all up in Settings, on the Permissions page; for each feature below that is not "
                    + "allowed yet, say what it does and the permission it needs; mention the ones already allowed "
                    + "in a few words, or skip them; then ask whether they want to turn the missing ones on right "
                    + "now. End with that question.",
                facts: permissionFacts(permissions))
        case .apps where !hasApps:
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you tell them what Bicycle can do "
                    + "with the tools they use every day. None of their tools is connected to their agents yet. In "
                    + "two or three short sentences (30 words or fewer): say none of their tools is connected yet; say "
                    + "that once they connect them, Bicycle can work in them by voice, with two or three of the "
                    + "examples below in your own words; then ask which of those tools they use day to day. End "
                    + "with that question. " + noAppsRule,
                facts: noAppsFacts)
        case .apps where !usage.isEmpty:
            let ask = offer.map { offer in
                "then offer, as a yes or no question, to do one thing like it for them right now, from this: "
                    + offer.sentence + ". Say it plainly, as the thing it does, not the tool's name. End with "
                    + "that question."
            } ?? "then offer, as a yes or no question, to pull their latest item from "
                + (usableApps?.first.map { "\($0), which their agent can use now," } ?? "the top app")
                + " now. End with that question."
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you show them what Bicycle does with "
                    + "their apps. A card on screen shows how their agents' app calls over the last 30 days split "
                    + "across their apps. In two or three short sentences (30 words or fewer): say in your own words "
                    + "what you saw their agents doing most, naming the top one or two apps and what they mostly "
                    + "did there; say that from here they can run any of their connected apps by voice; " + ask
                    + " Example of the shape only, with the apps left out: \"Over the last month your agents "
                    + "mostly filed and read issues in one app and ran queries in another. You can run any of "
                    + "these apps by voice from here. Want me to pull up your latest issue now?\"",
                facts: ["What their agents did in their apps over the last 30 days, most used first: "
                        + usage.joined(separator: "; ")] + (cardApps.map { [$0] } ?? []))
        case .apps where !shownApps.isEmpty:
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you show them what Bicycle does with "
                    + "the apps their agents can reach. A card on screen lists them with their logos. In one or two "
                    + "short sentences (30 words or fewer): say you can see the apps their agents reach, naming one or "
                    + "two from the card's list below and no other name, then offer, as a yes or no question, to "
                    + "pull their latest item from "
                    + (usableApps.map { "one of these, which their agent can use now: " + $0.joined(separator: ", ") }
                       ?? "one of them") + ". End with that question. Example wording only: "
                    + "\"I can see Claude reaches Linear and Gmail. Want me to pull your latest Linear issue now?\"",
                facts: [cardApps ?? ""])
        case .apps:
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you show them what Bicycle does with "
                    + "the apps their agents can reach. A card on screen shows how many tools and servers each of "
                    + "their agents reaches. In one or two short sentences (30 words or fewer): say their agents are "
                    + "connected to a number of apps and tools, without naming any, then offer, as a yes or no "
                    + "question, to pull their latest item from one of them now. End with that question.",
                facts: [])
        case .otherTools:
            return featureSpoken(
                goal: "In one or two short sentences (25 words or fewer), ask which other tools, apps or sites they use "
                    + "in their day-to-day work" + (hasApps ? ", besides the apps their agents reach" : "")
                    + ". End with that question. Do not mention the browser or any button. Example of the shape "
                    + "only: \"Besides those apps, what other tools do you use day to day?\"",
                facts: [])
        case .browser:
            return browserTieBackInstructions(hasApps: hasApps, told: otherToolsTold, page: browserPage)
        case .map:
            return mapStatementInstructions(rule: "")
        case .writing:
            return featureSpoken(
                goal: "In one or two short sentences (25 words or fewer), ask whether they write things like LinkedIn "
                    + "posts, emails, tweets or blogs. End with that question. Do not name a button yet. Example "
                    + "wording only: \"Do you write much, like LinkedIn posts, emails, tweets or blogs?\"",
                facts: [newDocFact])
        case .laser:
            return featureSpoken(
                goal: "Show them the laser and ask them to try it. In two or three short sentences (about 40 "
                    + "words): to show you anything, they turn on the Laser, point at it and talk; then ask them, "
                    + "as a question, to turn it on now, circle something on the board, and ask you about it. End "
                    + "with that question. Example wording only: \"To show me anything, turn on "
                    + "⟨pt:\(ControlPointer.laserButton)⟩the Laser up here, point and talk. Can you try it now: "
                    + "circle something on the board and ask me about it?\" "
                    + pointerRule([ControlPointer.laserButton], required: true),
                facts: ["The laser marks the screen while they talk; each finished mark sends a screenshot with "
                        + "their words, so you see what they marked."])
        }
    }

    nonisolated static func featureStatementInstructions(_ segment: FeatureSegment, agent: String,
                                                         hasApps: Bool = true, usage: [String],
                                                         cardApps: String?,
                                                         permissions: TourPermissionState = .init()) -> String {
        let rule = " Ask nothing and end without a question: they have been quiet, and the tour moves on right "
            + "after this line. " + noAnswerRule
        switch segment {
        case .permissions:
            return featureSpoken(
                goal: "The tour is nearly over: this part wraps up the macOS permissions some features need. In one "
                    + "or two short sentences (30 words or fewer), asking nothing: "
                    + (permissions.missing.isEmpty
                       ? "the features below are all allowed, in a few words; they can check permissions any time "
                           + "in Settings, on the Permissions page."
                       : "for each feature below that is not allowed yet, what it does and the permission it needs; "
                           + "they can turn them on any time in Settings, on the Permissions page.")
                    + " Ask nothing and end without a question. " + noAnswerRule,
                facts: permissionFacts(permissions))
        case .laser where permissions.laserMissing:
            return featureSpoken(
                goal: "In two short sentences (30 words or fewer): to show you anything, they turn on the Laser, point "
                    + "at it and talk; it needs a macOS permission that is not on yet, naming it, which they can "
                    + "turn on in Settings, on the Permissions page." + rule + " "
                    + pointerRule([ControlPointer.laserButton], required: true),
                facts: [TourPermission.laser.fact, TourPermission.settingsFact])
        case .apps where !hasApps:
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you tell them what Bicycle can do "
                    + "with the tools they use every day. In two short sentences (30 words or fewer): none of their "
                    + "tools is connected yet; once they connect them in Settings, on the Connected apps page, "
                    + "Bicycle can work in them by voice, with two of the examples below in your own words. "
                    + noAppsRule + rule,
                facts: noAppsFacts + [connectAppsFact])
        case .apps where !usage.isEmpty:
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you show them what Bicycle does with "
                    + "their apps. A card on screen shows how their agents' app calls over the last 30 days split "
                    + "across their apps. In two short sentences (30 words or fewer): say in your own words what you "
                    + "saw their agents doing most, naming the top one or two apps; say that from here they can run "
                    + "any of their connected apps by voice." + rule,
                facts: ["What their agents did in their apps over the last 30 days, most used first: "
                        + usage.joined(separator: "; ")] + (cardApps.map { [$0] } ?? []))
        case .apps:
            return featureSpoken(
                goal: "While \(agent) works on their chat in the background, you show them what Bicycle does with "
                    + "the apps their agents can reach. A card on screen shows them. In one or two short sentences "
                    + "(30 words or fewer): say their agents reach these apps"
                    + (cardApps == nil ? ", without naming any" : ", naming one or two from the card's list below "
                       + "and no other name")
                    + ", and that they can run them by voice from here any time." + rule,
                facts: cardApps.map { [$0] } ?? [])
        case .otherTools:
            return featureSpoken(
                goal: "In one short sentence (20 words or fewer): Bicycle works beside the other tools they use day to "
                    + "day, and you see what they bring onto the board." + rule,
                facts: [])
        case .browser:
            return browserTieBackInstructions(hasApps: false, told: [])
        case .map:
            return mapStatementInstructions(rule: rule)
        case .writing:
            return featureSpoken(
                goal: "In one or two short sentences (30 words or fewer): whenever they write (LinkedIn posts, emails, "
                    + "tweets, blogs), they can start a doc right here, naming the New doc button, and write it with "
                    + "you: brainstorm, ask for information as they go, and talk about what they are writing."
                    + rule + " " + pointerRule([ControlPointer.docButton], required: true),
                facts: [newDocFact])
        case .laser:
            return featureSpoken(
                goal: "In one short sentence (20 words or fewer): to show you anything, they turn on the Laser, point "
                    + "at it and talk." + rule + " " + pointerRule([ControlPointer.laserButton], required: true),
                facts: ["The laser marks the screen while they talk; each finished mark sends a screenshot with "
                        + "their words, so you see what they marked."])
        }
    }

    nonisolated static func featureFallbackLine(_ segment: FeatureSegment, hasApps: Bool = true, usage: Bool = false,
                                                asks: Bool = true,
                                                permissions: TourPermissionState = .init(),
                                                browserPage: BrowserPage? = nil) -> String {
        if segment == .browser { return browserTieBackFallbackLine(browserPage) }
        if segment == .permissions {
            let missing = permissions.missing
            guard !missing.isEmpty else {
                return "Your permissions are all set. You can check them any time in Settings, on the Permissions page."
            }
            let list = missing.map(\.short).joined(separator: ", ")
            return "A few features still need macOS permissions: " + list + ". "
                + (asks ? "You can set them all up in Settings, on the Permissions page. Want to turn them on now?"
                    : "You can turn them on any time in Settings, on the Permissions page.")
        }
        if segment == .laser, permissions.laserMissing {
            return "To show me anything, turn on ⟨pt:\(ControlPointer.laserButton)⟩the Laser, point and talk. It needs "
                + "the Screen Recording permission, so I can see what you mark. "
                + (asks ? "Want to turn it on now?" : "You can turn it on in Settings, on the Permissions page.")
        }
        if segment == .apps, !hasApps {
            return asks
                ? "None of your tools are connected yet. Once they are, I can triage your email and draft replies, "
                    + "check and schedule on your calendar, or read and post in Slack, all by voice. Which of those "
                    + "tools do you use day to day?"
                : "None of your tools are connected yet. Once you connect them in Settings, under Connected apps, "
                    + "I can work in your email, calendar and Slack by voice."
        }
        if !asks {
            switch segment {
            case .apps where usage:
                return "This card shows what your agents did in your apps this month. You can run any of them by "
                    + "voice from here."
            case .apps: return "Your agents can reach the apps on this card. You can run them by voice from here."
            case .otherTools: return "Bicycle works beside the other tools you use day to day."
            case .browser: return browserTieBackFallbackLine(browserPage)
            case .map: return mapFallbackLine
            case .writing:
                return "Whenever you write, start a doc from ⟨pt:\(ControlPointer.docButton)⟩New doc, and we can "
                    + "write it together."
            case .laser:
                return "To show me anything, turn on ⟨pt:\(ControlPointer.laserButton)⟩the Laser, point and talk."
            case .permissions: return ""
            }
        }
        return switch segment {
        case .apps where usage:
            "This card shows what your agents did in your apps this month. You can run any of them by voice from "
                + "here. Want me to pull your latest item from the top one now?"
        case .apps: "Your agents can reach the apps on this card. Want me to pull your latest item from one of them now?"
        case .otherTools: "What other tools do you use in your day-to-day work?"
        case .browser: browserTieBackFallbackLine(browserPage)
        case .map: mapFallbackLine
        case .writing: "Do you write much, like LinkedIn posts, emails, tweets or blogs?"
        case .laser:
            "To show me anything, turn on ⟨pt:\(ControlPointer.laserButton)⟩the Laser, point and talk. Can you "
                + "try it now: circle something on the board and ask me about it?"
        case .permissions: ""
        }
    }

    /// A line said into a silence states its point; it does not open as if they had answered.
    nonisolated static let noAnswerRule = "They have said nothing since the last line: this is not a reply to "
        + "them. Do not open with okay, fair enough, got it, no problem, sure, alright or any other word that "
        + "answers someone; the first words state the point plainly."

    /// Only writing and the laser close with a line after silence.
    nonisolated static func featureSilenceInstructions(_ segment: FeatureSegment, spoke: Bool = false,
                                                       hasApps: Bool = true) -> String? {
        if segment == .apps, !hasApps, !spoke {
            return featureSpoken(
                goal: "They did not say which tools they use. In one short sentence, without asking anything: any "
                    + "time, they can connect their tools in Settings, on the Connected apps page, and Bicycle can "
                    + "then work in them by voice. " + noAppsRule + " " + noAnswerRule,
                facts: [connectAppsFact])
        }
        if spoke {
            switch segment {
            case .apps, .otherTools, .browser, .map, .permissions:
                return nil
            case .writing:
                return featureSpoken(
                    goal: "This part of the tour is over. In one or two short sentences (30 words or fewer), without "
                        + "asking anything: any time they write, they can start a doc, naming the New doc button, "
                        + "and write it with you. " + noAnswerRule + " "
                        + pointerRule([ControlPointer.docButton], required: true),
                    facts: [newDocFact])
            case .laser:
                return featureSpoken(
                    goal: "This part of the tour is over. In one short sentence, without asking anything: any time "
                        + "they want to point at something, the Laser is up there. " + noAnswerRule + " "
                        + pointerRule([ControlPointer.laserButton], required: true),
                    facts: [])
            }
        }
        switch segment {
        case .apps, .otherTools, .browser, .map, .permissions:
            return nil
        case .writing:
            return featureSpoken(
                goal: "They did not answer whether they write. In one or two short sentences (30 words or fewer), "
                    + "without asking anything: any time they write, they can start a doc, naming the New doc "
                    + "button, and write it with you. " + noAnswerRule + " "
                    + pointerRule([ControlPointer.docButton], required: true),
                facts: [newDocFact])
        case .laser:
            return featureSpoken(
                goal: "They did not try the laser. In one short sentence, without asking anything: any time they "
                    + "want to point at something, the Laser is up there. " + noAnswerRule + " "
                    + pointerRule([ControlPointer.laserButton], required: true),
                facts: [])
        }
    }

    nonisolated static func featureSilenceFallback(_ segment: FeatureSegment, spoke: Bool = false,
                                                   hasApps: Bool = true) -> String? {
        if segment == .apps, !hasApps, !spoke {
            return "Any time, you can connect your tools in Settings, under Connected apps, and I can work in them "
                + "by voice."
        }
        return switch segment {
        case .apps, .otherTools, .browser, .map, .permissions: nil
        case .writing:
            "Any time you write, start a doc from ⟨pt:\(ControlPointer.docButton)⟩New doc, and we "
                + "can write it together."
        case .laser: "Any time you want to point at something, ⟨pt:\(ControlPointer.laserButton)⟩the Laser is up there."
        }
    }

    nonisolated static func appsTaskInstructions(agent: String, transcript: [String], apps: String,
                                                 offer: AppsOffer? = nil,
                                                 usable: [GuideConnections.UsableApp]? = nil) -> String {
        (offer.map { "The person was offered this, from what their agents often did before: \($0.sentence). "
            + "Unless they asked for something else, the task is one call like it, on their most recent or most "
            + "relevant item.\n" } ?? "")
        + "You write a task for \(agent), a background agent that can use these apps: \(apps). "
            + (usable.map { $0.isEmpty ? "" : "The apps it can use right now through a connector: "
                + $0.map(\.sentence).joined(separator: "; ") + ". " } ?? "")
            + "From the conversation below, write the one task the person just agreed to have done now, as one or "
            + "two plain sentences addressed to the agent, in the imperative. Name the app and its connector, and "
            + "say to get the data through that connector's tools. Keep it to what they said; when it only reads, "
            + "ask for a few key facts about their project or account in that app (for example its name, recent "
            + "activity, the main numbers), to show on the board, and say the result should be short and "
            + "scannable. No preamble, no markdown, no quotation marks. Reply with only the task.\n"
            + "The conversation, oldest first:\n" + transcript.joined(separator: "\n")
    }

    nonisolated static func appsTaskConnector(_ task: String, usable: [GuideConnections.UsableApp],
                                              offer: AppsOffer?) -> GuideConnections.UsableApp? {
        let taskKey = AgentAppUsage.appKey(task)
        if let named = usable.first(where: { let k = AgentAppUsage.appKey($0.app); return !k.isEmpty && taskKey.contains(k) }) {
            return named
        }
        if let offer, let app = usable.first(where: { GuideConnections.sameApp($0.app, offer.app) }) { return app }
        return usable.count == 1 ? usable.first : nil
    }

    /// The task always ends with this rule: use the connector's tools, never the website.
    nonisolated static func appsTaskWithConnectorRule(_ task: String, usable: [GuideConnections.UsableApp],
                                                      offer: AppsOffer?) -> String {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let app = appsTaskConnector(trimmed, usable: usable, offer: offer) else {
            return trimmed + " Use the app's connector tools for this. Do not open the app's website or a login "
                + "page. If the connector is not available, say so in one line and stop."
        }
        let tools = app.tools.isEmpty ? "" : " (tools: " + app.tools.prefix(6).joined(separator: ", ") + ")"
        return trimmed + " Use the \(app.server) connector's tools\(tools) for this; if they are not loaded yet, "
            + "look them up by name in your tool search first. Do not open \(app.app)'s website or a login page. "
            + "If the connector is not available, say so in one line and stop."
    }

    /// The agent's answer goes in, so the line says what actually came back.
    nonisolated static func appsTaskLandedInstructions(agent: String, task: String, answer: String) -> String {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return spokenInstructions(
            goal: "\(agent) just finished the task they asked for earlier, and its answer is on the board now. In "
                + "one short sentence, without asking anything, say what came back. Read the agent's answer first: "
                + "if it says the task could not be done (an app not connected, no access, nothing found), say that "
                + "plainly and briefly; never say the result is in when it is not. Example wording only: \"Your "
                + "Linear issues are in, sorted, on the board.\"",
            facts: ["The task: " + task]
                + (trimmed.isEmpty ? [] : ["The agent's answer: " + String(trimmed.prefix(1_200))]))
    }

    nonisolated static func appsTaskFailedInstructions(agent: String, task: String) -> String {
        spokenInstructions(
            goal: "\(agent) could not finish the task they asked for earlier. In one short sentence, without asking "
                + "anything, tell them it did not work out this time.",
            facts: ["The task: " + task])
    }

    /// The voice once promised a fetch the app never sent; the app sends the work.
    nonisolated static let noPromiseRule = "You do not fetch, send or do anything yourself: only the app sends work, "
        + "to the agent. Never say you are doing or pulling something unless they asked for a task; then say it is "
        + "going to the agent. If you are not sure what they want done, ask."

    nonisolated static let noAppsFacts = [
        "None of their agents is connected to an external tool yet: no email, calendar, Slack or other app.",
        "Once they connect their tools, Bicycle can work in them by voice, through their agent. For example: "
            + "manage their email (triage the inbox, draft replies); check their calendar and schedule meetings; "
            + "read channels and post in Slack; and the same for tools like Notion, Linear or Google Drive.",
    ]

    nonisolated static func permissionFacts(_ state: TourPermissionState) -> [String] {
        let allowed = TourPermission.allCases.filter { !state.missing.contains($0) }
        var facts: [String] = state.missing.map { $0.fact + " Not allowed yet." }
        if !allowed.isEmpty {
            let names: [String] = allowed.map { (permission: TourPermission) -> String in
                let what: String
                switch permission {
                case .optionKey: what = "the Option key"
                case .notifications: what = "notifications"
                default: what = "the Laser"
                }
                return permission.macPermission + " (for " + what + ")"
            }
            facts.append("Already allowed: " + names.joined(separator: ", ") + ".")
        }
        facts.append(TourPermission.settingsFact)
        return facts
    }

    nonisolated static let connectAppsFact = "They connect their tools in Bicycle's Settings, on the Connected apps "
        + "page."

    nonisolated static let toolsTieBackRule = "in one short sentence, tie each tool they named that Bicycle can work "
        + "in back to what Bicycle can do there (for example: in Slack it can read channels and post; in Gmail it can "
        + "triage the inbox and draft replies). A tool Bicycle cannot reasonably act in, such as a music player, gets "
        + "at most a passing mention; never remark that an agent does not or cannot touch it. Do not mention the "
        + "browser, even when they name one: a later part of the tour covers it."

    nonisolated static let newDocFact = "New doc opens a doc on the board for writing with AI, together: they "
        + "brainstorm with you, ask you for information while they write, and talk with you about what they are "
        + "writing (LinkedIn posts, emails, tweets, blogs). A doc can also be a detailed brief for their agent."

    nonisolated static let noAppsRule = "Never speak of their apps or connected apps as if they had any, and never "
        + "mention a card, chart or anything on screen for this part: nothing is shown."

    nonisolated static func appsTaskLine(_ f: FeatureSnapshot, agent: String) -> String? {
        guard f.task != nil || f.taskState != nil else { return nil }
        if f.task == nil, let state = f.taskState, state.hasPrefix("not sent") {
            return "The task they asked for was \(state)."
        }
        let task = f.task.map { "The task they agreed to: \($0) It is \(f.taskState ?? "being sent")." }
            ?? "The task they asked for is \(f.taskState ?? "being written") and goes to \(agent)."
        return task + " The app took it for the app they named: never ask which app they meant."
    }

    nonisolated static func featureLine(_ s: GuideTourV2Snapshot) -> String {
        guard let f = s.features else { return "the app is showing one of Bicycle's features." }
        let agent = s.agentName ?? "their agent"
        var parts: [String] = []
        switch f.segment {
        case .apps where !f.hasApps:
            parts.append("the app is telling them what Bicycle can do with the tools they use every day, while "
                         + "\(agent) works on their chat in the background. " + Self.noAppsFacts.joined(separator: " ")
                         + " " + Self.noAppsRule)
            parts.append("Goals: learn which of those tools they use day to day, then tell them where to connect "
                         + "them. " + Self.connectAppsFact + " After they name tools: " + Self.toolsTieBackRule
                         + " Say it can do that once the tool is connected. Then say they can connect them in "
                         + "Settings, on the Connected "
                         + "apps page, and ask nothing: two short sentences in all. If they say they use none of these, "
                         + "or not now: fair enough, they can connect any tool later in Settings, on the Connected "
                         + "apps page; ask nothing. If they ask how connecting works or what a connected app is: one "
                         + "plain sentence (they connect it in Settings, on the Connected apps page, and their agent "
                         + "can then use it), then ask your question again. No task goes to \(agent) in this part: "
                         + "you cannot fetch, send or do anything in their tools yet, so never offer to or say you "
                         + "are; if they ask for something in a tool, say it works once that tool is connected.")
        case .apps where !f.usage.isEmpty:
            parts.append("the app is showing what Bicycle does with their apps, while \(agent) works on their chat "
                         + "in the background. On screen: a card with a donut of their agents' app calls over the "
                         + "last 30 days, per app. What their agents did, most used first: "
                         + f.usage.joined(separator: "; ") + "."
                         + (f.shownApps.isEmpty ? "" : " Apps their agents reach: " + f.shownApps.joined(separator: ", ")
                            + "."))
            parts.append("Goals: they heard what their agents did most, and that they can run any connected app by "
                         + "voice from here. "
                         + (f.offer.map { "You offered to do this now, as a yes or no question: \($0). " }
                            ?? "Offer, as a yes or no question, to do one thing with these apps now that only "
                            + "reads. ")
                         + "If they say yes, or ask for this or another task with these apps, the app sends it to "
                         + "\(agent) and the result lands on the board as an island; say in one short sentence that "
                         + "it is going to \(agent) and the tour goes on, and ask nothing. " + Self.noPromiseRule
                         + " If they ask for something that would change something in their apps (create an "
                         + "issue, send an email), suggest the read version first; if they still want the change, "
                         + "say the brief opens on the board for them to check and send, and ask nothing. If they "
                         + "say no or not now: fair enough, they can ask any time by voice; ask nothing. If they ask "
                         + "what an MCP or a connected app is: one plain sentence with an example from their own "
                         + "list, then ask your question again.")
            if let line = appsTaskLine(f, agent: agent) { parts.append(line) }
        case .apps:
            parts.append("the app is showing what Bicycle does with the apps their agents reach, while \(agent) "
                         + "works on their chat in the background. On screen: a card \"Connected here\" "
                         + (f.shownApps.isEmpty
                            ? "with how many tools and servers each agent reaches. Name no app."
                            : "listing the apps with logos: " + f.shownApps.joined(separator: ", ")
                                + (f.moreApps > 0 ? ", and \(f.moreApps) more tools and servers it does not name" : "")
                                + ". When you name apps, name only these."))
            parts.append("Goals: offer, as a yes or no question, to do one thing with these apps now that only "
                         + "reads: pulling, sorting or summarising. Example wording only: \"Want me to pull your "
                         + "open Linear issues and sort them by priority now?\"")
            parts.append("If they say yes, or ask for this or another task with these apps, the app sends it to "
                         + "\(agent) and the result lands on the board as an island; say in one short sentence that "
                         + "it is going to \(agent) and the tour goes on, and ask nothing. " + Self.noPromiseRule
                         + " If the task would change something in their apps (create an issue, send an "
                         + "email), suggest the read version first; if they still want the change, say the brief "
                         + "opens on the board for them to check and send, and ask nothing. If they say no or not "
                         + "now: fair enough, they can ask any time; ask nothing. If they ask what an MCP or a "
                         + "connected app is: one plain sentence with an example from their own list, then ask "
                         + "your question again.")
            if let line = appsTaskLine(f, agent: agent) { parts.append(line) }
        case .otherTools:
            let asked = max(0, f.otherToolsAnswers - 1)
            let left = Self.otherToolsFollowUps - asked
            parts.append("the app asked which other tools, apps or sites they use in their day-to-day work"
                         + (f.hasApps ? ", besides the apps their agents reach" : "") + ".")
            parts.append("Goals: learn which tools they use and what for. After they name tools: "
                         + Self.toolsTieBackRule + " "
                         + (left > 0
                            ? "Then ask one short follow-up about one tool they named that Bicycle can work in: "
                                + "what they use it for, or where the information in it comes from. Follow-ups "
                                + "asked so far: \(asked) of at most \(Self.otherToolsFollowUps). Two short sentences "
                                + "in all, ending on that question. "
                            : "You have asked all \(Self.otherToolsFollowUps) follow-ups: ask nothing more. ")
                         + "If they say they use no other tools: fair enough, ask nothing. If they ask what you "
                         + "meant, say it plainly and ask your question again. Do not mention the browser or any "
                         + "button; the app comes to that next.")
        case .browser:
            parts.append("the app is showing the browser on the board: when a tool they use isn't hooked up to "
                         + "their agents, or they just want to look at a page, they open it in the browser right "
                         + "here, from the browser button, and see it on screen with you."
                         + (f.opened.map { " The app opened \($0.name) (\($0.url)) in a browser tab on the board as "
                            + "an example; it is public and needs no login." } ?? ""))
            parts.append(Self.browseByVoiceFact)
            if !f.otherToolsTold.isEmpty {
                parts.append("What they said about their tools: " + f.otherToolsTold.map { "\"\($0)\"" }
                    .joined(separator: " / ") + ".")
            }
            if let title = f.pageTitle {
                parts.append("The page in a tab they opened: \"\(title)\"" + (f.pageURL.map { " (\($0))" } ?? "")
                             + ".")
            }
            if let text = f.pageText, !text.isEmpty {
                parts.append("What the page says (clipped): " + text)
            }
            parts.append("This part asks nothing. If they speak, answer in one short sentence and ask nothing. If "
                         + "they ask about a page they opened, answer from what it says above.")
            parts.append(pointerRule([ControlPointer.browserButton]))
        case .map:
            parts.append("the app is showing the map at the bottom right of the board. " + Self.mapFact)
            parts.append("This part asks nothing. If they speak, answer in one short sentence and ask nothing. Say "
                         + "only what the map does as written here, and call it the map, never the minimap.")
            parts.append(pointerRule([ControlPointer.minimap]))
        case .writing:
            parts.append("the app asked whether they write things like LinkedIn posts, emails, tweets or blogs.")
            parts.append(Self.newDocFact)
            parts.append("Whether they say yes or no, answer in one or two short sentences and ask nothing: they "
                         + "can start a doc any time from the New doc button and write it with you. The app opens no "
                         + "doc; never say one is open.")
            parts.append(pointerRule([ControlPointer.docButton], required: true))
        case .laser where f.permissions.laserMissing:
            parts.append("the app showed them the laser: turn on the Laser button at the top right, point and talk. "
                         + TourPermission.laser.fact + " It is not on for Bicycle yet, so the app asked whether they "
                         + "want to turn it on right now.")
            parts.append("If they say yes, the app asks macOS for it at once: say macOS will show its prompt or open "
                         + "System Settings, and that macOS may ask them to reopen Bicycle afterwards; ask nothing. If "
                         + "they say no or later: fair enough, they can turn it on any time in Settings, on the "
                         + "Permissions page; ask nothing. If they ask why it is needed: one plain sentence (Bicycle "
                         + "takes a screenshot of what they mark), then ask your question again.")
            parts.append(pointerRule([ControlPointer.laserButton]))
        case .permissions:
            parts.append("the app is wrapping up with the macOS permissions some features need. "
                         + permissionFacts(f.permissions).joined(separator: " "))
            if f.permissions.missing.isEmpty {
                parts.append("They are all allowed; this part asks nothing. If they speak, answer in one short "
                             + "sentence and ask nothing.")
            } else {
                parts.append("You asked whether they want to turn the missing ones on now. If they say yes, the app "
                             + "asks macOS for each one at once: say macOS will show its prompts or open System "
                             + "Settings; ask nothing. If they say no or later: fair enough, they can turn them on "
                             + "any time in Settings, on the Permissions page; ask nothing. If they ask what one is "
                             + "for: one plain sentence from the facts, then ask your question again.")
            }
        case .laser:
            parts.append("the app asked them to try the laser: turn on the Laser button at the top right, circle "
                         + "something on the board and ask about it. Their marks reach you as a screenshot with "
                         + "their words. If they marked something and asked, answer about what they marked, in one "
                         + "or two sentences, and ask nothing. If they ask where it is or how, tell them, naming "
                         + "the Laser button. If they would rather not: any time, it's up there; ask nothing.")
            parts.append(pointerRule([ControlPointer.laserButton]))
        }
        parts.insert(featureGoal, at: min(1, parts.count))
        if !f.onBoard.isEmpty {
            parts.append("What the tour has put on the board, and why: " + f.onBoard.joined(separator: " ")
                         + " If they ask what something on the screen is, or why it appeared, say what it is and why "
                         + "the tour put it there, in one or two sentences from this, then go back to this step's "
                         + "question.")
        }
        if !f.transcript.isEmpty {
            parts.append("This part so far, oldest first: " + f.transcript.map { "\"\($0)\"" }.joined(separator: " / ")
                         + ".")
        }
        if f.segment.asks, f.asks, !(f.segment == .permissions && f.permissions.missing.isEmpty) {
            parts.append("If they ask about something else (the task running in the background, the board, anything "
                         + "off this part's topic), answer it in one short sentence, then ask this part's question "
                         + "again in the same reply. That question is the last sentence of the reply and ends with a "
                         + "question mark; nothing comes after it. If they go off topic a second time "
                         + "in this part, answer briefly, say you'll move on, and ask nothing."
                         + (f.sideQuestions > 0
                            ? " They have gone off topic \(f.sideQuestions == 1 ? "once" : "\(f.sideQuestions) times") "
                                + "in this part already."
                            : ""))
        }
        parts.append("If their reply sounds cut off or unfinished, ask them to go on rather than guess. Speak in one "
                     + "or two short sentences. Do not introduce the next part of the tour; the app does that.")
        if f.ending {
            parts.append("This part is over after your reply: ask nothing new.")
        }
        if !f.asks {
            parts.append("They went quiet earlier in the tour, so this part asks nothing: the app shows the feature, "
                         + "says one line and moves on. That line is said without any answer from them, so it "
                         + "states its point and opens with no reply word (okay, fair enough, got it, no problem). "
                         + "If they speak, answer in one short sentence and ask nothing.")
        }
        return parts.joined(separator: " ")
    }
}
