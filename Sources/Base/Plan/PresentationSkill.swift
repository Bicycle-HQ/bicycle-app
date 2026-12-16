import Foundation
import Synchronization

/// One folder `PresentationSkills/<id>/` that says how one kind of answer is researched, laid out and spoken:
/// `SKILL.md`, `contract.json`, `island.md` (lines `^\d+\.\s+#anchor`, one `Mandatory:` line), `voice.md`.
/// `general` is the fallback: no plan, no recipe.
public struct PresentationSkill: Sendable, Equatable {
    // One copy-on-write box: at full size, debug builds overflowed a cooperative thread's stack.
    struct _Fields: Sendable, Equatable {
        var id: String
        var description: String
        var version: Int
        var triggers: String
        var components: [String]
        var media: Media
        var research: [String]
        var subjects: [String] = []
        var body: String
        var contractJSON: String
        var contractRequired: [String]
        var islandRecipe: String
        var mandatoryAnchors: [String]
        var sectionAnchors: [String]
        var voiceGoals: String
        var layer: Layer
        var deeper: String = "when-short"
        var presentation: Presentation = Presentation()
    }
    final class _Box: @unchecked Sendable, Equatable {
        var fields: _Fields
        init(_ fields: _Fields) { self.fields = fields }
        static func == (lhs: _Box, rhs: _Box) -> Bool { lhs === rhs || lhs.fields == rhs.fields }
    }
    private var _box: _Box
    private mutating func _cow() {
        if !isKnownUniquelyReferenced(&_box) { _box = _Box(_box.fields) }
    }
    public var customMirror: Mirror {
        Mirror(self, children: Mirror(reflecting: _box.fields).children, displayStyle: .struct)
    }

    /// A later layer wins on the same id.
    public enum Layer: String, Sendable, Equatable, CaseIterable {
        case builtIn = "built-in"
        case team
        case personal
    }

    public struct Media: Sendable, Equatable {
        /// `none`, `offer` or `auto`.
        public var video: String
        public var loop: Bool

        public init(video: String = "none", loop: Bool = false) {
            self.video = video
            self.loop = loop
        }
    }

    public static let generalID = "general"
    /// Subject kinds Bicycle detects itself; a skill names the kinds it presents (`subjects`).
    public static let pullRequestSubject = "pull-request"
    public static let diffSubject = "diff"
    /// An idea taught from scratch; needs no repository or pasted material.
    public static let ideaSubject = "idea"
    /// The git repository in the board's folder.
    public static let codebaseSubject = "codebase"
    /// Below this confidence, Jev's pick is read as `general`.
    public static let confidenceFloor = 0.5

    public var id: String {
        get { _box.fields.id }
        set { _cow(); _box.fields.id = newValue }
        _modify { _cow(); yield &_box.fields.id }
    }
    public var description: String {
        get { _box.fields.description }
        set { _cow(); _box.fields.description = newValue }
        _modify { _cow(); yield &_box.fields.description }
    }
    public var version: Int {
        get { _box.fields.version }
        set { _cow(); _box.fields.version = newValue }
        _modify { _cow(); yield &_box.fields.version }
    }
    public var triggers: String {
        get { _box.fields.triggers }
        set { _cow(); _box.fields.triggers = newValue }
        _modify { _cow(); yield &_box.fields.triggers }
    }
    public var components: [String] {
        get { _box.fields.components }
        set { _cow(); _box.fields.components = newValue }
        _modify { _cow(); yield &_box.fields.components }
    }
    public var media: Media {
        get { _box.fields.media }
        set { _cow(); _box.fields.media = newValue }
        _modify { _cow(); yield &_box.fields.media }
    }
    public var research: [String] {
        get { _box.fields.research }
        set { _cow(); _box.fields.research = newValue }
        _modify { _cow(); yield &_box.fields.research }
    }
    public var subjects: [String] {
        get { _box.fields.subjects }
        set { _cow(); _box.fields.subjects = newValue }
        _modify { _cow(); yield &_box.fields.subjects }
    }
    public var body: String {
        get { _box.fields.body }
        set { _cow(); _box.fields.body = newValue }
        _modify { _cow(); yield &_box.fields.body }
    }
    public var contractJSON: String {
        get { _box.fields.contractJSON }
        set { _cow(); _box.fields.contractJSON = newValue }
        _modify { _cow(); yield &_box.fields.contractJSON }
    }
    public var contractRequired: [String] {
        get { _box.fields.contractRequired }
        set { _cow(); _box.fields.contractRequired = newValue }
        _modify { _cow(); yield &_box.fields.contractRequired }
    }
    public var islandRecipe: String {
        get { _box.fields.islandRecipe }
        set { _cow(); _box.fields.islandRecipe = newValue }
        _modify { _cow(); yield &_box.fields.islandRecipe }
    }
    public var mandatoryAnchors: [String] {
        get { _box.fields.mandatoryAnchors }
        set { _cow(); _box.fields.mandatoryAnchors = newValue }
        _modify { _cow(); yield &_box.fields.mandatoryAnchors }
    }
    public var sectionAnchors: [String] {
        get { _box.fields.sectionAnchors }
        set { _cow(); _box.fields.sectionAnchors = newValue }
        _modify { _cow(); yield &_box.fields.sectionAnchors }
    }
    public var voiceGoals: String {
        get { _box.fields.voiceGoals }
        set { _cow(); _box.fields.voiceGoals = newValue }
        _modify { _cow(); yield &_box.fields.voiceGoals }
    }
    public var layer: Layer {
        get { _box.fields.layer }
        set { _cow(); _box.fields.layer = newValue }
        _modify { _cow(); yield &_box.fields.layer }
    }
    /// When a background agent digs deeper: `when-short` (default, only when the context lacks the
    /// answer) or `always`. Front matter key `deeper`.
    public var deeper: String {
        get { _box.fields.deeper }
        set { _cow(); _box.fields.deeper = newValue }
        _modify { _cow(); yield &_box.fields.deeper }
    }

    public var isGeneral: Bool { id == Self.generalID }

    /// The deep run fills this skill's own island in place, field by field. Never true for `general`.
    public var fillsSameIsland: Bool { !isGeneral && presentation.deepTarget == .sameIsland }

    /// Layer sections a `deeper: always` run fills in the background; the island gets one only on
    /// request. Empty for every other pack.
    public var onRequestSections: Set<String> {
        guard deeper == "always" else { return [] }
        return Set(presentation.layers.compactMap { id in presentation.offers.first { $0.id == id }?.section })
    }

    /// The contract's top-level properties and the keys of `x-bicycle.fields`.
    public var planFieldNames: [String] {
        let contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any]
        let properties = ((contract?["properties"] as? [String: Any]) ?? [:]).keys.sorted()
        let mapped = presentation.fields.keys.sorted().filter { !properties.contains($0) }
        return properties + mapped
    }

    /// From the contract's `x-bicycle` block. Empty when the contract has none.
    public var presentation: Presentation {
        get { _box.fields.presentation }
        set { _cow(); _box.fields.presentation = newValue }
        _modify { _cow(); yield &_box.fields.presentation }
    }

    public var walkAnchor: String? { presentation.walk }
    public var sketchField: String? { presentation.sketch?.field }
    /// Shown while the voice tells the user scene, before the walk of `walkAnchor`.
    public var sceneAnchor: String? { presentation.scene }

    /// Keys the spoken gist: `pr:<owner>/<repo>#<n>`, lowercased; stable across Talk restarts.
    public static func subjectKey(pullRequest shortName: String) -> String {
        "pr:" + shortName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// An explain turn walks it whether the plan is ready or not.
    public var hasWalk: Bool { walkAnchor.map(sectionAnchors.contains) ?? false }

    public var hasScene: Bool { sceneAnchor.map(sectionAnchors.contains) ?? false }

    /// The contract less its `x-bicycle` block, which no model gets.
    public var planSchemaJSON: String {
        guard var contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any],
              contract.removeValue(forKey: Presentation.key) != nil,
              let data = try? JSONSerialization.data(withJSONObject: contract, options: [.prettyPrinted, .sortedKeys])
        else { return contractJSON }
        return String(decoding: data, as: UTF8.self)
    }

    /// Lowercased, `_` read as `-` (Jev writes `code_change` for `code-change`).
    public static func normalisedID(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-")
    }
    public var tag: String { "\(id)@\(version)" }

    public init(id: String, description: String = "", version: Int = 1, triggers: String = "",
                components: [String] = [], media: Media = Media(), research: [String] = [], body: String = "",
                contractJSON: String = "{}", contractRequired: [String] = [], islandRecipe: String = "",
                mandatoryAnchors: [String] = [], sectionAnchors: [String] = [], voiceGoals: String = "",
                layer: Layer = .builtIn) {
        _box = _Box(_Fields(id: id, description: description, version: version, triggers: triggers, components: components, media: media, research: research, body: body, contractJSON: contractJSON, contractRequired: contractRequired, islandRecipe: islandRecipe, mandatoryAnchors: mandatoryAnchors, sectionAnchors: sectionAnchors, voiceGoals: voiceGoals, layer: layer))
        self.id = id
        self.description = description
        self.version = version
        self.triggers = triggers
        self.components = components
        self.media = media
        self.research = research
        self.body = body
        self.contractJSON = contractJSON
        self.contractRequired = contractRequired
        self.islandRecipe = islandRecipe
        self.mandatoryAnchors = mandatoryAnchors
        self.sectionAnchors = sectionAnchors
        self.voiceGoals = voiceGoals
        self.layer = layer
    }

    /// Used when no folder could be read.
    public static let fallbackGeneral = PresentationSkill(
        id: generalID, description: "Fallback when no other skill fits; behaves as today.",
        triggers: "Any request that no other presentation skill matches.")
}

// MARK: - Presentation

extension PresentationSkill {
    /// The contract's `x-bicycle` block. Every name comes from the skill pack.
    public struct Presentation: Sendable, Equatable {
        public static let key = "x-bicycle"

        public struct Offer: Sendable, Equatable {
            public var id: String
            /// For the voice to say in its own words.
            public var says: String
            /// `steps`, `map`, `walk`, `section`, `video`, `ask` (the voice asks what `says` names) or
            /// `hand-off` (opens pack `target`, else `general`).
            public var action: String
            /// A top-level plan field that must not be empty.
            public var needs: String?
            public var section: String? = nil
            public var target: String? = nil
            /// `section` holds a Loop that is walked once written.
            public var walks: Bool = false
            /// The kind of source the board must hold for this offer to run (`code`).
            public var source: String? = nil
        }

        public struct DataBinding: Sendable, Equatable {
            public var section: String
            /// For example `change-map`.
            public var data: String
            /// `build`, `show`, `walk`.
            public var actions: [String]
            /// What the voice is told this turn, by state (`build`, `quick`, `full`, `walk`, `open_file`, `not_run`).
            public var status: [String: String] = [:]
        }

        public var scene: String?
        public var walk: String?
        public var steps: String?
        public var sectionLabels: [String: String] = [:]
        public var offers: [Offer] = []
        public var map: DataBinding?
        /// What Jev is told of each prepared, unshown thing (`opening`, `map`, `quick_map`, `deep_dive`).
        public var ready: [String: String] = [:]
        public var firstPass: [String] = []
        // Offer ids that go one layer deeper, in order; a bare yes adds the first undrawn one.
        public var layers: [String] = []
        public var deepDiveSections: [String] = []
        /// The section the view moves to once the first island lands. `nil` leaves the view.
        public var landsOn: String?
        // Read opens visual first.
        /// The first-pass section walked while the voice speaks; the view then moves to `landsOn`.
        public var openingWalk: String?
        /// Most sentences on a gist turn of this pack. `nil` keeps the gist budget.
        public var gistSentences: Int?
        /// Who may own the first-pass picture. `island-only` opts out; `structure-on-whiteboard` opens
        /// with the whiteboard walk alone, no Jev gate. Unset: the whiteboard takes it only when Jev's
        /// `on_data_structure` is at its cut.
        public var picture: String?
        // `whiteboard` draws and walks an asked walk on the whiteboard; `nil` keeps it on the island.
        public var walkPlace: String?
        // A click on a job item with this label goes to a background agent; its result lands on the same island.
        public var jobLabel: String?
        /// `pack` (default): the pack's own offers end the reply, never the generic ones. `generic`:
        /// they still may.
        public var endings: String = "pack"
        /// The quick plan's fields that the deep run checks first.
        public var deepFirstFields: [String] = []
        public var quickCoreFields: [String] = []
        public var promptFiles: [String: String] = [:]
        public var prompts: [String: String] = [:]
        public var run = RunContract()
        public var voice = VoiceFields()
        public var oldFlowCheck: OldFlowCheck?

        public enum DeepTarget: String, Sendable, Equatable {
            /// Rewrites the skill's own island's sections in place while it works.
            case sameIsland = "same-island"
            /// Builds a deep-dive island when it ends.
            case deepDive = "deep-dive"
        }
        /// The section anchor each plan field feeds.
        public var fields: [String: String] = [:]
        /// In contract order; only names in `quickSourceNames` are kept.
        public var quickSources: [String] = []
        /// `deep-dive` when the contract has none.
        public var deepTarget: DeepTarget = .deepDive
        /// Spoken when each plan field lands. A field with no entry is never spoken.
        public var milestones: [String: String] = [:]
        /// `resume_after_answer`, `speak_readouts`, `offer_after_walk`.
        public var walkOptions: Set<String> = []
        /// `model` (an in-app job over the source record) or `agent` (a dispatched lookup, default).
        public var deepRunner: String = "agent"
        /// The deep run stores a first-layer answer per offered question; a click shows it at once
        /// with no model turn.
        public var storedAnswers: Bool = false
        public static let quickSourceNames = ["none", "board", "kb", "git", "source", "graph", "rulings", "docs"]

        /// A `sketch` slot is drawn by Bicycle from its field; an `island` slot is a section the author writes.
        public struct VisualSlot: Sendable, Equatable {
            public enum Surface: String, Sendable, Equatable { case sketch, island }
            public var role: String
            public var surface: Surface
            public var component: String?
            public var field: String
            public var section: String?
            /// `always`, `full` (only at full depth) or `nil` (optional).
            public var requiredAt: String?
            public var lightsSketch: Bool

            public init(role: String, surface: Surface, component: String? = nil, field: String,
                        section: String? = nil, requiredAt: String? = nil, lightsSketch: Bool = false) {
                self.role = role; self.surface = surface; self.component = component; self.field = field
                self.section = section; self.requiredAt = requiredAt; self.lightsSketch = lightsSketch
            }
        }
        public var visuals: [VisualSlot] = []
        public struct SketchBinding: Sendable, Equatable {
            public var field: String
            public var section: String
        }
        public var sketch: SketchBinding? = nil

        /// Each field is a path into the plan; `a|b` reads `b` when `a` is empty.
        public struct VoiceFields: Sendable, Equatable {
            public struct Line: Sendable, Equatable {
                public var label: String
                public var field: String
            }
            public struct List: Sendable, Equatable {
                public var label: String
                public var field: String
                public var name: String
                public var detail: String?
                public var limit: Int
            }
            public struct Walk: Sendable, Equatable {
                public var frames: String
                public var caption: String
                public var failsAt: String?
                public var failure: String?
                public var label: String
            }
            public var spokenGist: String?
            public var spokenGistLabel: String?
            public var gist: [Line] = []
            public var lists: [List] = []
            public var scene: [Line] = []
            public var walk: Walk?
            public var afterWalk: Walk?
            public var waysDeeperLabel: String?
            public var unchecked: String?

            public init() {}

            init(_ block: [String: Any]) {
                func text(_ value: Any?) -> String? {
                    (value as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap { $0.isEmpty ? nil : $0 }
                }
                func lines(_ value: Any?) -> [Line] {
                    ((value as? [[String: Any]]) ?? []).compactMap { item in
                        guard let label = text(item["label"]), let field = text(item["field"]) else { return nil }
                        return Line(label: label, field: field)
                    }
                }
                func readWalk(_ value: Any?) -> Walk? {
                    guard let item = value as? [String: Any], let frames = text(item["frames"]) else { return nil }
                    return Walk(frames: frames, caption: text(item["caption"]) ?? "caption",
                                failsAt: text(item["fails_at"]), failure: text(item["failure"]),
                                label: text(item["label"]) ?? frames)
                }
                spokenGist = text(block["spoken_gist"])
                spokenGistLabel = text(block["spoken_gist_label"])
                gist = lines(block["gist"])
                scene = lines(block["scene"])
                lists = ((block["lists"] as? [[String: Any]]) ?? []).compactMap { item in
                    guard let label = text(item["label"]), let field = text(item["field"]),
                          let name = text(item["name"]) else { return nil }
                    return List(label: label, field: field, name: name, detail: text(item["detail"]),
                                limit: (item["limit"] as? Int) ?? 6)
                }
                walk = readWalk(block["walk"])
                afterWalk = readWalk(block["after_walk"])
                waysDeeperLabel = text(block["ways_deeper_label"])
                unchecked = text(block["unchecked"])
            }
        }

        /// Names only the diff adds must not appear in `fields`.
        public struct OldFlowCheck: Sendable, Equatable {
            public var fields: [String]
            public var textKeys: [String]
            /// `{names}` filled.
            public var problem: String

            public func problem(_ names: [String]) -> String {
                problem.replacingOccurrences(of: "{names}", with: names.joined(separator: ", "))
            }
        }

        /// Keys joined by `.`; `a|b` reads `b` when `a` is missing or empty.
        public static func value(at path: String, in object: [String: Any]) -> Any? {
            for alternative in path.split(separator: "|").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                var current: Any? = object
                for key in alternative.split(separator: ".") { current = (current as? [String: Any])?[String(key)] }
                if let text = current as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                if let current, !(current is NSNull) { return current }
            }
            return nil
        }

        /// How one agent run of the skill goes: card title, phases, when it is done, what it says.
        public struct RunContract: Sendable, Equatable {
            /// `{subject}` is the subject's name. `nil` or `{brief}`: Bicycle's title from the brief.
            public var title: String?
            /// A resumed agent session is the next phase of the same run, on the same card.
            public var phases: [String] = []
            /// `agent_stops` (default) or `queued_questions_answered`.
            public var done: String = "agent_stops"
            /// A prompt role of the pack.
            public var present: String?
            /// `announcement` (default) or `once_when_done`: silent until done, then only the skill's line.
            public var speaks: String = "announcement"
            /// When the run produced `handOffIf` (`diff`), the result goes to `presentWith` as a new subject.
            public var handOffIf: String?
            public var presentWith: String?

            public init() {}

            init(_ block: [String: Any]) {
                func text(_ value: Any?) -> String? {
                    (value as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap { $0.isEmpty ? nil : $0 }
                }
                title = text(block["title"]).flatMap { $0 == "{brief}" ? nil : $0 }
                phases = (block["phases"] as? [String]) ?? []
                done = text(block["done"]) ?? "agent_stops"
                speaks = text(block["speaks"]) ?? "announcement"
                let onDone = block["on_done"] as? [String: Any] ?? [:]
                present = text(onDone["present"])
                handOffIf = text(onDone["if"])
                presentWith = text(onDone["present_with"])
            }

            /// `nil` for Bicycle's own.
            public func cardTitle(subject: String) -> String? {
                title.map { $0.replacingOccurrences(of: "{subject}", with: subject) }
            }

            public var waitsForQueuedQuestions: Bool { done == "queued_questions_answered" }
            /// The run's stop says nothing until the run is done.
            public var speaksOnceWhenDone: Bool { speaks == "once_when_done" }
        }

        public init() {}

        public init(_ block: [String: Any]) {
            func text(_ value: Any?) -> String? {
                (value as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            scene = text(block["scene"])
            walk = text(block["walk"])
            steps = text(block["steps"])
            sectionLabels = (block["sections"] as? [String: String]) ?? [:]
            offers = ((block["offers"] as? [[String: Any]]) ?? []).compactMap { item in
                guard let id = text(item["id"]), let says = text(item["says"]), let action = text(item["action"])
                else { return nil }
                return Offer(id: id, says: says, action: action, needs: text(item["needs"]),
                             section: text(item["section"]),
                             // Read names the pack of its hand-off `skill`.
                             target: text(item["target"]) ?? text(item["skill"]),
                             walks: item["walks"] as? Bool ?? false, source: text(item["source"]))
            }
            if let map = block["map"] as? [String: Any], let section = text(map["section"]), let data = text(map["data"]) {
                self.map = DataBinding(section: section, data: data, actions: (map["actions"] as? [String]) ?? [],
                                       status: ((map["status"] as? [String: Any]) ?? [:]).compactMapValues(text))
            }
            ready = ((block["ready"] as? [String: Any]) ?? [:]).compactMapValues(text)
            firstPass = (block["first_pass"] as? [String]) ?? []
            layers = ((block["layers"] as? [Any]) ?? []).compactMap(text)
            landsOn = text(block["lands_on"])
            openingWalk = text(block["opening_walk"])
            gistSentences = (block["gist_sentences"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            picture = text(block["picture"])?.lowercased()
            walkPlace = text(block["walk_place"])?.lowercased()
            jobLabel = text(block["job_label"])
            endings = text(block["endings"])?.lowercased() ?? "pack"
            deepFirstFields = (block["deep_first_fields"] as? [String]) ?? []
            quickCoreFields = (block["quick_core_fields"] as? [String]) ?? []
            deepDiveSections = ((block["deep_dive"] as? [String: Any])?["sections"] as? [String]) ?? []
            promptFiles = (block["prompts"] as? [String: String]) ?? [:]
            run = RunContract(block["run"] as? [String: Any] ?? [:])
            voice = VoiceFields(block["voice"] as? [String: Any] ?? [:])
            if let check = (block["quick_fill_checks"] as? [String: Any])?["old_flow"] as? [String: Any],
               let fields = check["fields"] as? [String], let problem = text(check["problem"]) {
                oldFlowCheck = OldFlowCheck(fields: fields, textKeys: (check["text_keys"] as? [String]) ?? [],
                                            problem: problem)
            }
            fields = ((block["fields"] as? [String: Any]) ?? [:]).compactMapValues(text)
            let sources = ((block["quick_sources"] as? [Any]) ?? []).compactMap(text).map { $0.lowercased() }
            quickSources = sources.filter(Self.quickSourceNames.contains)
            for unknown in sources where !Self.quickSourceNames.contains(unknown) {
                Trace.line("presentation-skills: quick source ignored name=\(unknown) reason=not known")
            }
            deepTarget = text(block["deep_target"]).flatMap(DeepTarget.init(rawValue:)) ?? .deepDive
            milestones = ((block["milestones"] as? [String: Any]) ?? [:]).compactMapValues(text)
            walkOptions = Set(((block["walk_options"] as? [Any]) ?? []).compactMap(text).map { $0.lowercased() })
            deepRunner = text(block["deep_runner"])?.lowercased() ?? "agent"
            storedAnswers = block["stored_answers"] as? Bool ?? false
            visuals = ((block["visuals"] as? [[String: Any]]) ?? []).compactMap { item in
                guard let role = text(item["role"]), let field = text(item["field"]),
                      let surface = text(item["surface"]).flatMap({ VisualSlot.Surface(rawValue: $0.lowercased()) })
                else { return nil }
                // `required` is `true`, `false` or a depth (`"full"`).
                let required: String?
                switch item["required"] {
                case let flag as Bool: required = flag ? "always" : nil
                case let depth as String: required = text(depth)?.lowercased()
                default: required = text(item["required_at"])?.lowercased()
                }
                return VisualSlot(role: role, surface: surface, component: text(item["component"]), field: field,
                                  section: text(item["section"]), requiredAt: required,
                                  lightsSketch: text(item["lights"])?.lowercased() == "sketch")
            }
            if let binding = block["sketch"] as? [String: Any], let field = text(binding["field"]),
               let section = text(binding["section"]) {
                sketch = SketchBinding(field: field, section: section)
            }
        }

        // Any pack but `island-only` may put a first-pass picture that is
        // not an exchange between parties on the whiteboard.
        public var whiteboardMayOwnPicture: Bool { picture != "island-only" }

        /// The opening is the whiteboard walk alone, no Jev gate; the island follows on a later turn.
        /// Other whiteboard packs open their island beside the walk only when `on_data_structure` is at its cut.
        public var whiteboardFirst: Bool { picture == "structure-on-whiteboard" }

        /// The one owner of where a pack walks: the subject island's own walk, else `walk_place`.
        public func walksOnWhiteboard(subjectIslandWalks: Bool = false) -> Bool { !subjectIslandWalks && walkPlace == "whiteboard" }

        public var keepsGenericEndings: Bool { endings == "generic" }

        /// `quick_fill`, `deep_fill`, `voice`, `island`, `deep_dive_island`.
        public func prompt(_ role: String) -> String? {
            prompts[role].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }

        /// Jev's line for a ready, unshown thing of `kind`; `nil` when the contract does not describe it.
        public func readyLabel(_ kind: String, filling values: [String: String]) -> String? {
            guard let line = ready[kind] else { return nil }
            let filled = values.reduce(line) { $0.replacingOccurrences(of: "{\($1.key)}", with: $1.value) }
            return [filled, ready["suffix"]].compactMap { $0 }.joined(separator: " ")
        }

        public func prompt(_ role: String, filling values: [String: String]) -> String? {
            prompt(role).map { text in
                values.reduce(text) { $0.replacingOccurrences(of: "{\($1.key)}", with: $1.value) }
            }
        }

        /// A pack's background job is its one job line (`<role>_job`) and its own
        /// section (`<role>`, the brief's "How to do this job"). Nil when the pack has no job line.
        public func job(_ role: String, filling values: [String: String] = [:]) -> (line: String, howTo: String?)? {
            prompt(role + "_job", filling: values).map { (line: $0, howTo: prompt(role, filling: values)) }
        }
    }
}

// MARK: - Parsing

extension PresentationSkill {
    public struct LoadError: Error, Sendable, Equatable, CustomStringConvertible {
        public var reason: String
        public init(_ reason: String) { self.reason = reason }
        public var description: String { reason }
    }

    /// Throws when `SKILL.md` or `contract.json` is missing, the front matter has no `name` or it is
    /// not the folder name, or the contract is not a JSON object.
    public static func load(folder: URL, layer: Layer) throws -> PresentationSkill {
        try load(id: folder.lastPathComponent, layer: layer,
                 read: { try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) },
                 sharedFile: { Self.sharedFile($0, near: folder) })
    }

    /// Reads a skill by file name from disk or from packs a web host passed in memory. `sharedFile`
    /// reads `_layers/<id>.md`.
    public static func load(id: String, layer: Layer, read: (String) -> String?,
                            sharedFile: (String) -> String?) throws -> PresentationSkill {
        guard let skillText = read("SKILL.md") else { throw LoadError("no SKILL.md") }
        guard let (front, body) = FrontMatter.split(skillText) else { throw LoadError("no front matter in SKILL.md") }
        let fields = FrontMatter.parse(front)
        guard let name = fields.string("name"), !name.isEmpty else { throw LoadError("no name in front matter") }
        guard name == id else { throw LoadError("name \(name) is not the folder name") }
        guard let contractText = read("contract.json") else { throw LoadError("no contract.json") }
        guard let data = contractText.data(using: .utf8),
              let contract = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw LoadError("contract.json is not a JSON object")
        }
        if let type = contract["type"] as? String, type != "object" {
            throw LoadError("contract.json type is \(type), not object")
        }
        let recipe = read("island.md") ?? ""
        let mediaFields = fields.map("media")
        var skill = PresentationSkill(
            id: id,
            description: fields.string("description") ?? "",
            version: fields.string("version").flatMap { Int($0) } ?? 1,
            triggers: fields.string("triggers") ?? "",
            components: fields.list("components"),
            media: Media(video: mediaFields["video"] ?? "none",
                         loop: (mediaFields["loop"] ?? "false").lowercased() == "true"),
            research: fields.list("research"),
            body: body.trimmingCharacters(in: .whitespacesAndNewlines),
            contractJSON: contractText,
            contractRequired: (contract["required"] as? [String]) ?? [],
            islandRecipe: recipe,
            mandatoryAnchors: Self.mandatoryAnchors(in: recipe),
            sectionAnchors: Self.sectionAnchors(in: recipe),
            voiceGoals: read("voice.md") ?? "",
            layer: layer)
        skill.deeper = fields.string("deeper")?.lowercased() ?? "when-short"
        skill.subjects = fields.list("subjects").map { $0.lowercased() }
        skill.presentation = Presentation(contract[Presentation.key] as? [String: Any] ?? [:])
        for (role, file) in skill.presentation.promptFiles {
            if let text = read(file) { skill.presentation.prompts[role] = text }
        }
        for id in skill.presentation.layers where !skill.presentation.offers.contains(where: { $0.id == id }) {
            skill.addSharedLayer(id, text: sharedFile(id))
        }
        // A layer the pack defines itself still takes the shared file's contract.
        for id in skill.presentation.layers {
            guard let section = skill.presentation.offers.first(where: { $0.id == id })?.section, section != id,
                  let text = sharedFile(id),
                  let (front, _) = FrontMatter.split(text) else { continue }
            let fields = FrontMatter.parse(front)
            var contract = LayerContract.parse(id: section, parts: fields.string("parts"), voice: fields.string("voice"))
            LayerContract.register(contract)
            contract.id = id
            LayerContract.register(contract)
        }
        return skill
    }

    static let sharedLayersFolder = "_layers"

    /// Next to `folder` when given, else in the built-in root. Holds a shared layer or a shared prompt.
    public static func sharedFile(_ id: String, near folder: URL? = nil) -> String? {
        if let folder, let text = try? String(contentsOf: folder.deletingLastPathComponent()
            .appendingPathComponent(sharedLayersFolder).appendingPathComponent(id + ".md"), encoding: .utf8) {
            return text
        }
        // Packs a host passed in memory stand in for the built-in root (the web has no bundle).
        if let text = PresentationSkillRegistry.hostSharedFile(id) { return text }
        return PresentationSkillRegistry.builtInRoot().flatMap { root in
            try? String(contentsOf: root.appendingPathComponent(sharedLayersFolder)
                .appendingPathComponent(id + ".md"), encoding: .utf8)
        }
    }

    /// A listed layer the pack does not define: front matter gives the offer and label, the body is
    /// recipe section `#<id>`, added after the pack's own sections.
    mutating func addSharedLayer(_ id: String, text: String?) {
        guard let text, let (front, body) = FrontMatter.split(text) else {
            Trace.line("presentation-skills: \(self.id) lists layer \(id), which no pack or _layers file defines")
            return
        }
        let fields = FrontMatter.parse(front)
        presentation.offers.append(Presentation.Offer(id: id, says: fields.string("says") ?? id, action: "section",
                                                      needs: nil, section: id,
                                                      walks: fields.string("walks") == "true",
                                                      source: fields.string("source")))
        presentation.sectionLabels[id] = fields.string("label") ?? id
        LayerContract.register(LayerContract.parse(id: id, parts: fields.string("parts"), voice: fields.string("voice")))
        islandRecipe += "\n\n\(sectionAnchors.count + 1). #\(id)\n" + body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        sectionAnchors.append(id)
    }

    /// The anchors of lines like `1. #background`.
    public static func sectionAnchors(in recipe: String) -> [String] {
        recipe.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let digits = trimmed.prefix { $0.isNumber }
            guard !digits.isEmpty else { return nil }
            var rest = trimmed.dropFirst(digits.count)
            guard rest.first == "." else { return nil }
            rest = rest.dropFirst()
            guard rest.first?.isWhitespace == true else { return nil }
            rest = rest.drop { $0.isWhitespace }
            guard rest.first == "#" else { return nil }
            let anchor = rest.dropFirst().prefix { $0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-" }
            guard let first = anchor.first, first.isLowercase, first.isLetter else { return nil }
            return String(anchor)
        }
    }

    /// The first section whose recipe text names the field in backticks, else the section whose
    /// anchor is the field's name (`blast_radius` is `#blast-radius`).
    public func sections(forField field: String) -> [String] {
        // The contract's `fields` map wins.
        if let anchor = presentation.fields[field] { return [anchor] }
        var bodies: [(anchor: String, text: String)] = []
        for line in islandRecipe.components(separatedBy: .newlines) {
            if let anchor = Self.sectionAnchors(in: line).first {
                bodies.append((anchor, ""))
            } else if !bodies.isEmpty {
                bodies[bodies.count - 1].text += line + "\n"
            }
        }
        let named = bodies.filter { body in
            ["`\(field)`", "`\(field).", "`\(field)[", "`\(field) "].contains { body.text.contains($0) }
        }.map(\.anchor)
        if let first = named.first { return [first] }
        let own = field.replacingOccurrences(of: "_", with: "-")
        return sectionAnchors.contains(own) ? [own] : []
    }

    /// Comma separated; a leading `#` is allowed.
    public static func mandatoryAnchors(in recipe: String) -> [String] {
        guard let line = recipe.components(separatedBy: .newlines)
            .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Mandatory:") }) else { return [] }
        let list = line.trimmingCharacters(in: .whitespaces).dropFirst("Mandatory:".count)
        return list.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#`."))
        }.filter { !$0.isEmpty }
    }
}

/// The YAML subset front matter uses: `key: value`, `key: [a, b]`, `  - item` lists, one level of nesting.
enum FrontMatter {
    struct Fields {
        var scalars: [String: String] = [:]
        var lists: [String: [String]] = [:]
        var maps: [String: [String: String]] = [:]

        func string(_ key: String) -> String? { scalars[key] }
        func list(_ key: String) -> [String] { lists[key] ?? [] }
        func map(_ key: String) -> [String: String] { maps[key] ?? [:] }
    }

    static func split(_ text: String) -> (String, String)? {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              lines[first].trimmingCharacters(in: .whitespaces) == "---",
              let end = lines[(first + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return nil }
        return (lines[(first + 1)..<end].joined(separator: "\n"), lines[(end + 1)...].joined(separator: "\n"))
    }

    static func unquote(_ value: String) -> String {
        var value = value.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let first = value.first, let last = value.last,
           (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    static func parse(_ text: String) -> Fields {
        var fields = Fields()
        var openKey: String?
        for raw in text.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "  ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indented = line.first == " "
            if indented, let key = openKey {
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    fields.lists[key, default: []].append(unquote(String(trimmed.dropFirst())))
                } else if let colon = trimmed.firstIndex(of: ":") {
                    let sub = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                    fields.maps[key, default: [:]][sub] = unquote(String(trimmed[trimmed.index(after: colon)...]))
                }
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            openKey = nil
            if value.isEmpty {
                openKey = key
            } else if value.hasPrefix("["), value.hasSuffix("]") {
                fields.lists[key] = value.dropFirst().dropLast().split(separator: ",")
                    .map { unquote(String($0)) }.filter { !$0.isEmpty }
            } else {
                fields.scalars[key] = unquote(value)
            }
        }
        return fields
    }
}

// MARK: - The plan check

extension PresentationSkill {
    /// Required keys missing or empty. An array needs an item unless `"minItems": 0`; `null` counts
    /// only when the schema allows it.
    public func missingPlanFields(_ plan: [String: Any]?) -> [String] {
        guard let plan else { return contractRequired.isEmpty ? [] : contractRequired }
        let contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any]
        let properties = (contract?["properties"] as? [String: Any]) ?? [:]
        var missing: [String] = []
        // Conditionally required keys (`allOf` + `if`/`then`): the Codex wire schema cannot carry them.
        var keys = contractRequired
        for key in Self.conditionallyRequired(plan, contract: contract ?? [:]) where !keys.contains(key) {
            keys.append(key)
        }
        for key in keys {
            let schema = properties[key] as? [String: Any] ?? [:]
            if Self.isMissing(plan[key], schema: schema) {
                missing.append(key)
                continue
            }
            // One level down too, for a required object.
            guard let object = plan[key] as? [String: Any], let inner = schema["required"] as? [String] else { continue }
            let innerProperties = (schema["properties"] as? [String: Any]) ?? [:]
            for field in inner where Self.isMissing(object[field], schema: innerProperties[field] as? [String: Any] ?? [:]) {
                missing.append("\(key).\(field)")
            }
            // The island's Loop drops a frame whose ids it cannot find.
            if inner.contains("walk"), !missing.contains("\(key).walk"),
               !Self.walkMatchesFigure(object["walk"], figure: object["figure"]) {
                missing.append("\(key).walk")
            }
            if inner.contains("after_walk"), !missing.contains("\(key).after_walk"),
               !Self.walkMatchesFigure(object["after_walk"], figure: object["after_figure"]) {
                missing.append("\(key).after_walk")
            }
            if inner.contains("fails_at"), !missing.contains("\(key).fails_at"),
               let at = object["fails_at"] as? Int, let frames = object["walk"] as? [Any],
               !(1...max(1, frames.count)).contains(at) {
                missing.append("\(key).fails_at")
            }
        }
        return missing
    }

    /// The `if` is read as `required` plus per-property `const` or `enum`, all the pack contracts use.
    static func conditionallyRequired(_ plan: [String: Any], contract: [String: Any]) -> [String] {
        var rules = (contract["allOf"] as? [[String: Any]]) ?? []
        if contract["if"] != nil { rules.append(contract) }
        var keys: [String] = []
        for rule in rules {
            guard let condition = rule["if"] as? [String: Any] else { continue }
            let branch = matches(plan, condition: condition) ? rule["then"] : rule["else"]
            keys += ((branch as? [String: Any])?["required"] as? [String]) ?? []
        }
        return keys
    }

    static func matches(_ plan: [String: Any], condition: [String: Any]) -> Bool {
        for key in (condition["required"] as? [String]) ?? [] {
            if plan[key] == nil || plan[key] is NSNull { return false }
        }
        for (key, raw) in (condition["properties"] as? [String: Any]) ?? [:] {
            guard let rule = raw as? [String: Any], let value = plan[key], !(value is NSNull) else { continue }
            if let constant = rule["const"], !JSONObjectValues.isEqual(value, constant) { return false }
            if let options = rule["enum"] as? [Any],
               !options.contains(where: { JSONObjectValues.isEqual(value, $0) }) { return false }
        }
        return true
    }

    /// True when either one is not the expected shape: the count check reports that.
    static func walkMatchesFigure(_ walk: Any?, figure: Any?) -> Bool {
        guard let frames = walk as? [[String: Any]],
              let nodes = (figure as? [String: Any])?["nodes"] as? [[String: Any]] else { return true }
        let ids = Set(nodes.compactMap { $0["id"] as? String })
        for frame in frames {
            for node in (frame["lit_nodes"] as? [String]) ?? [] where !ids.contains(node) { return false }
            for edge in (frame["lit_edges"] as? [String]) ?? [] {
                let ends = edge.split(separator: ">", omittingEmptySubsequences: false).map(String.init)
                guard ends.count == 2, ids.contains(ends[0]), ids.contains(ends[1]) else { return false }
            }
        }
        return true
    }

    static func isMissing(_ value: Any?, schema: [String: Any]) -> Bool {
        switch value {
        case nil:
            return true
        case let text as String:
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let array as [Any]:
            return array.isEmpty && (schema["minItems"] as? Int) != 0
        case let object as [String: Any]:
            return object.isEmpty
        case is NSNull:
            return !Self.allowsNull(schema)
        default:
            return false
        }
    }

    static func allowsNull(_ schema: [String: Any]) -> Bool {
        if let type = schema["type"] as? String, type == "null" { return true }
        if let types = schema["type"] as? [String], types.contains("null") { return true }
        for key in ["oneOf", "anyOf"] {
            if let options = schema[key] as? [[String: Any]], options.contains(where: allowsNull) { return true }
        }
        return false
    }

    /// Adds optional `answer` and `answer_title` to the contract's `questions` items, so the deep run
    /// writes a first-layer answer per offered question. Unchanged when there is no such list.
    static func addingStoredAnswers(to contract: [String: Any]) -> [String: Any] {
        guard var properties = contract["properties"] as? [String: Any],
              var questions = properties["questions"] as? [String: Any],
              var items = questions["items"] as? [String: Any],
              var itemProperties = items["properties"] as? [String: Any] else { return contract }
        itemProperties["answer"] = [
            "type": "string",
            "description": "For a newcomer question (`kind` `question`) only: its first-layer answer, from the source. "
                + "Two to four plain sentences. Start with a tiny concrete example from the source, then say why. "
                + "Name the location in the source (§N, Fig. N, Table N, Eq. N). Define each term you use. "
                + "Leave it out for a job.",
        ] as [String: Any]
        itemProperties["answer_title"] = [
            "type": "string",
            "description": "For a question with an `answer`: a short title that names the topic and its location, "
                + "for example \"Why the scores are scaled (Eq. 1)\". Never the question itself.",
        ] as [String: Any]
        items["properties"] = itemProperties
        questions["items"] = items
        properties["questions"] = questions
        var result = contract
        result["properties"] = properties
        return result
    }

    public func lookupSchema(base: String) -> String? {
        guard var root = (try? JSONSerialization.jsonObject(with: Data(base.utf8))) as? [String: Any],
              var contract = (try? JSONSerialization.jsonObject(with: Data(contractJSON.utf8))) as? [String: Any]
        else { return nil }
        contract["$schema"] = nil
        contract["$id"] = nil
        contract[Presentation.key] = nil
        if presentation.storedAnswers { contract = Self.addingStoredAnswers(to: contract) }
        if let defs = contract.removeValue(forKey: "$defs") as? [String: Any] {
            var rootDefs = root["$defs"] as? [String: Any] ?? [:]
            for (key, value) in defs { rootDefs[key] = value }
            root["$defs"] = rootDefs
        }
        var properties = root["properties"] as? [String: Any] ?? [:]
        properties["plan"] = contract
        root["properties"] = properties
        var required = root["required"] as? [String] ?? []
        if !required.contains("plan") { required.append("plan") }
        root["required"] = required
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - What a run carries

/// The skill a research run was given, resolved at dispatch. `nil` on a `general` run.
public struct PresentationSkillBrief: Sendable, Equatable {
    public var skill: PresentationSkill
    public var methods: [(id: String, text: String)]
    /// Questions the paste plan's quick overview left for a repo-wide check.
    public var unchecked: [String] = []
    /// The paste plan's `user_experience` and `background`, checked and written first, before any exploration.
    public var firstFields: [(name: String, json: String)] = []
    /// As the paste fetched it, so the first fields need no tool. Cut at `diffLimit`.
    public var diff: String?
    /// The run works there and does not clone.
    public var localRepo: String?
    public var subjectKind: String?
    /// `DocumentSource.briefLine` and the depth Decide chose.
    public var document: String?
    /// `CodebaseSource.briefLine` and the depth.
    public var codebase: String?

    public static let diffLimit = 40_000

    public init(skill: PresentationSkill, methods: [(id: String, text: String)], unchecked: [String] = []) {
        self.skill = skill
        self.methods = methods
        self.unchecked = unchecked
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.skill == rhs.skill && lhs.methods.map(\.id) == rhs.methods.map(\.id)
            && lhs.methods.map(\.text) == rhs.methods.map(\.text) && lhs.unchecked == rhs.unchecked
            && lhs.firstFields.map(\.name) == rhs.firstFields.map(\.name)
            && lhs.firstFields.map(\.json) == rhs.firstFields.map(\.json)
            && lhs.diff == rhs.diff && lhs.localRepo == rhs.localRepo && lhs.subjectKind == rhs.subjectKind
            && lhs.document == rhs.document && lhs.codebase == rhs.codebase
    }

    /// The pack's `deep_fill` prompt, then this run's data.
    public var briefBlock: String {
        var lines = ["PRESENTATION SKILL: \(skill.tag).", skill.presentation.prompt("deep_fill") ?? ""]
            .filter { !$0.isEmpty }
        if let localRepo { lines.append("Repository checkout: `\(localRepo)`.") }
        for field in firstFields { lines.append("Quick overview `\(field.name)`:\n" + field.json) }
        if let subjectKind { lines.append("Subject kind: \(subjectKind).") }
        if let document { lines.append(document) }
        if let codebase { lines.append(codebase) }
        if let diff {
            let cut = diff.count > Self.diffLimit
            lines.append("Diff of the subject" + (cut ? " (cut at \(Self.diffLimit) characters)" : "") + ":\n"
                         + String(diff.prefix(Self.diffLimit)))
        }
        if !unchecked.isEmpty { lines.append("Open questions:\n" + unchecked.map { "- " + $0 }.joined(separator: "\n")) }
        // Its own prompt may already say so.
        if skill.fillsSameIsland, !(skill.presentation.prompt("deep_fill") ?? "").contains("plan-field") {
            // The final `plan` only repeats required fields; Bicycle merges the blocks written along the way.
            lines.append("Write the plan as you go. As soon as you know one field, write it in a message of its own, "
                         + "before you go on: a line ```plan-field <field name>, then the field's JSON value, then a "
                         + "line ```. Bicycle updates the island from each field while you work. Write every field "
                         + "you fill in a block; never keep a field back for the final report. Bicycle merges your "
                         + "blocks into the report's `plan`, so there you need only the required fields, and they "
                         + "may repeat your blocks. Fields: "
                         + skill.planFieldNames.joined(separator: ", ") + ".")
        } else if !skill.fillsSameIsland, !(skill.presentation.prompt("deep_fill") ?? "").contains("plan-field") {
            // At a time limit, written fields are kept; what was only explored is not.
            lines.append("Write each plan field as soon as you have checked it, in a message of its own: a line "
                         + "```plan-field <field name>, then the field's JSON value, then a line ```. Bicycle keeps "
                         + "each field; if the run stops before it ends, the fields you wrote are shown and the rest "
                         + "are named as not checked. Write every field you fill in a block; never keep a field back "
                         + "for the final report. Bicycle merges your blocks into the report's `plan`, so there you "
                         + "need only the required fields. Fields: "
                         + skill.planFieldNames.joined(separator: ", ") + ".")
        }
        if skill.presentation.storedAnswers {
            lines.append("For each newcomer question in `questions` (`kind` `question`), also write its first-layer "
                         + "answer in `answer` and a short topic title in `answer_title`: two to four plain sentences "
                         + "from the source, a tiny example first, with the location. A click on the question shows "
                         + "this answer at once, so it must stand on its own.")
        }
        if !skill.body.isEmpty { lines.append("Skill method:\n" + skill.body) }
        for method in methods where !method.text.isEmpty {
            lines.append("Research method `\(method.id)`:\n" + method.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return lines.joined(separator: "\n\n")
    }
}

/// The plan a research run returned, carried to the author and the voice.
public struct PresentationPlan: Sendable, Equatable {
    public var skill: PresentationSkill
    public var json: String
    /// After the check and retry.
    public var missing: [String]

    public init(skill: PresentationSkill, json: String, missing: [String] = []) {
        self.skill = skill
        self.json = json
        self.missing = missing
    }

    var object: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    var voiceFields: PresentationSkill.Presentation.VoiceFields { skill.presentation.voice }

    func field(_ path: String, in object: [String: Any]) -> Any? {
        PresentationSkill.Presentation.value(at: path, in: object)
    }

    /// One line each, as the `voice` block names them. Empty when the plan has none.
    public var voiceGist: String {
        guard let object else { return "" }
        let voice = voiceFields
        var lines: [String] = []
        if let gist = spokenGist { lines.append((voice.spokenGistLabel ?? "Spoken gist") + ": " + gist) }
        for line in voice.gist {
            if let text = Self.oneLine(field(line.field, in: object)) { lines.append(line.label + ": " + text) }
        }
        for list in voice.lists {
            let items = ((field(list.field, in: object) as? [[String: Any]]) ?? []).compactMap { item -> String? in
                guard let name = Self.oneLine(item[list.name]) else { return nil }
                return list.detail.flatMap { Self.oneLine(item[$0]) }.map { "\(name): \($0)" } ?? name
            }
            if !items.isEmpty { lines.append(list.label + ": " + items.prefix(list.limit).joined(separator: "; ")) }
        }
        // The island plays these walks itself; the voice says them again only when asked.
        for (walk, captions) in [(voice.walk, walkCaptions), (voice.afterWalk, afterWalkCaptions)] {
            guard let walk, !captions.isEmpty else { continue }
            lines.append(walk.label + ":\n"
                         + captions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        }
        let ways = waysDeeper
        if !ways.isEmpty {
            lines.append((voice.waysDeeperLabel ?? "Ways deeper") + ":\n"
                         + ways.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }

    static func oneLine(_ text: Any?) -> String? {
        guard let text = text as? String else { return nil }
        let one = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !one.isEmpty else { return nil }
        return one.count > 600 ? String(one.prefix(600)) + "…" : one
    }

    /// As `voice.scene` names them. `nil` when it has none.
    public var userScene: String? {
        guard let object else { return nil }
        let lines = voiceFields.scene.compactMap { line in
            Self.oneLine(field(line.field, in: object)).map { line.label + ": " + $0 }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Spoken first on the opening turn.
    public var spokenGist: String? {
        guard let object, let path = voiceFields.spokenGist else { return nil }
        return Self.oneLine(field(path, in: object))
    }

    /// From `x-bicycle.offers`.
    public var waysDeeper: [String] {
        guard let object else { return [] }
        return skill.presentation.offers.filter { offer in
            guard let needs = offer.needs else { return true }
            if let list = object[needs] as? [Any] { return !list.isEmpty }
            return object[needs] != nil
        }.map(\.says)
    }

    /// The `fails_at` frame carries the `failure` sentence after its caption.
    func captions(_ walk: PresentationSkill.Presentation.VoiceFields.Walk?) -> [String] {
        guard let walk, let object, let frames = field(walk.frames, in: object) as? [[String: Any]] else { return [] }
        let failsAt = walk.failsAt.flatMap { field($0, in: object) as? Int }
        let failure = walk.failure.flatMap { Self.oneLine(field($0, in: object)) }
        return frames.enumerated().compactMap { index, frame -> String? in
            guard var caption = (frame[walk.caption] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !caption.isEmpty else { return nil }
            if let failsAt, failsAt == index + 1, let failure, !caption.contains(failure) {
                caption += (caption.hasSuffix(".") ? " " : ". ") + failure
            }
            return caption
        }
    }

    /// The old flow.
    public var walkCaptions: [String] { captions(voiceFields.walk) }

    /// The new flow.
    public var afterWalkCaptions: [String] { captions(voiceFields.afterWalk) }

    public var uncheckedQuestions: [String] {
        guard let object, let path = voiceFields.unchecked else { return [] }
        return ((field(path, in: object) as? [String]) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Adds each change's `hunk` from `diff` by its `hunk_ref` (the plan names hunks, never copies
    /// them). Changes with a hunk or an unresolved ref stay as they are.
    public func resolvingHunks(diff: String) -> (plan: PresentationPlan, resolved: Int, refs: Int) {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              var changes = object["changes"] as? [[String: Any]], !diff.isEmpty else { return (self, 0, 0) }
        let files = DiffPick.parse(diff)
        var resolved = 0
        var refs = 0
        for index in changes.indices {
            guard let ref = changes[index]["hunk_ref"] as? String else { continue }
            refs += 1
            guard changes[index]["hunk"] == nil, let hunk = DiffPick.hunk(ref: ref, in: files) else { continue }
            changes[index]["hunk"] = hunk
            resolved += 1
        }
        // One Diff per file on the island: a file's changes merge into its first.
        let merged = Self.mergingSameFile(changes)
        let renamed = merged.renamed
        if !renamed.isEmpty, var findings = object["findings"] as? [[String: Any]] {
            for index in findings.indices {
                if let id = findings[index]["change"] as? String, let to = renamed[id] { findings[index]["change"] = to }
            }
            object["findings"] = findings
        }
        changes = merged.changes
        if !renamed.isEmpty {
            Trace.line("presentation-skills: plan changes merged by file merged=\(renamed.count) left=\(changes.count)")
        }
        guard resolved > 0 || !renamed.isEmpty else { return (self, 0, refs) }
        object["changes"] = changes
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return (self, 0, refs) }
        var plan = self
        plan.json = text
        return (plan, resolved, refs)
    }

    /// Hunks, `why` lines and `causes` joined; `renamed` maps each merged id to the id it went into.
    static func mergingSameFile(_ changes: [[String: Any]]) -> (changes: [[String: Any]], renamed: [String: String]) {
        var out: [[String: Any]] = []
        var at: [String: Int] = [:]
        var renamed: [String: String] = [:]
        for change in changes {
            guard let file = change["file"] as? String, !file.isEmpty, let first = at[file] else {
                if let file = change["file"] as? String, !file.isEmpty { at[file] = out.count }
                out.append(change)
                continue
            }
            var into = out[first]
            if let id = change["id"] as? String, let target = into["id"] as? String { renamed[id] = target }
            let hunks = [into["hunk"] as? String, change["hunk"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
            if !hunks.isEmpty { into["hunk"] = hunks.joined(separator: "\n") }
            let whys = [into["why"] as? String, change["why"] as? String].compactMap { $0 }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            into["why"] = whys.map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
            var causes = (into["causes"] as? [String]) ?? []
            for cause in (change["causes"] as? [String]) ?? [] where !causes.contains(cause) { causes.append(cause) }
            into["causes"] = causes
            out[first] = into
        }
        let ids = Set(renamed.keys)
        guard !ids.isEmpty else { return (out, renamed) }
        for index in out.indices {
            let own = out[index]["id"] as? String
            let causes = ((out[index]["causes"] as? [String]) ?? []).map { renamed[$0] ?? $0 }
            var seen = Set<String>()
            out[index]["causes"] = causes.filter { $0 != own && seen.insert($0).inserted }
        }
        return (out, renamed)
    }

    /// Each top-level field with its first words, at most `limit` characters.
    public func summary(limit: Int = 1_200) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            return ""
        }
        var parts: [String] = []
        for key in object.keys.sorted() {
            let value = object[key]
            let text: String
            switch value {
            case let string as String: text = string
            case let array as [Any]: text = "\(array.count) item(s)"
            case let nested as [String: Any]:
                text = (nested["text"] as? String) ?? (nested["case"] as? String) ?? "\(nested.count) field(s)"
            default: continue
            }
            let short = text.count > 200 ? String(text.prefix(200)) + "…" : text
            parts.append("\(key): \(short)")
        }
        let joined = parts.joined(separator: "\n")
        return joined.count > limit ? String(joined.prefix(limit)) + "…" : joined
    }
}

// MARK: - The registry

/// Loaded at launch; the team layer is read again when a board opens a repository.
public final class PresentationSkillRegistry: Sendable {
    public static let shared = PresentationSkillRegistry()

    struct LayerContent: Sendable {
        var skills: [String: PresentationSkill] = [:]
        var methods: [String: String] = [:]
    }

    public struct BoardContext: Sendable, Equatable {
        public var skill: PresentationSkill
        public var plan: PresentationPlan?
        /// Set once its job started.
        public var islandID: String?
        /// A pull request is `pr:<owner>/<repo>#<n>`. Walk ownership reads it.
        public var subject: String?
    }

    public func setSubject(_ key: String, board: UUID) {
        state.withLock { $0.boardContexts[board]?.subject = key }
    }

    public func subject(board: UUID) -> String? {
        state.withLock { $0.boardContexts[board]?.subject }
    }

    /// Clear Board: forgets everything the skills hold for the board and its islands, so the next
    /// subject opens as on a new board. The repository and loaded packs stay.
    @discardableResult
    public func forget(board: UUID, islands: Set<String>) -> Int {
        state.withLock { state in
            var count = 0
            var subjects = Set<String>()
            if let subject = state.boardContexts[board]?.subject { subjects.insert(subject) }
            for held in (state.companionSubjects[board] ?? [:]).values { subjects.insert(held.subject) }
            if let walk = state.packWalks[board] { subjects.insert(walk.subject) }
            var islandIDs = islands
            if let island = state.boardContexts[board]?.islandID { islandIDs.insert(island) }
            if let held = state.boardIslands[board] { islandIDs.insert(held.island) }
            if let held = state.recipeIslands[board] { islandIDs.insert(held.islandID) }
            if let result = state.deepResults[board], let island = result.islandID { islandIDs.insert(island) }
            for key in (state.companionSubjects[board] ?? [:]).keys { islandIDs.insert(key) }

            count += state.boardContexts.removeValue(forKey: board) == nil ? 0 : 1
            count += state.boardIslands.removeValue(forKey: board) == nil ? 0 : 1
            count += state.companionSubjects.removeValue(forKey: board)?.count ?? 0
            count += state.recipeIslands.removeValue(forKey: board) == nil ? 0 : 1
            count += state.localChanges.removeValue(forKey: board) == nil ? 0 : 1
            count += state.deepQuestions.removeValue(forKey: board) == nil ? 0 : 1
            count += state.deepResults.removeValue(forKey: board) == nil ? 0 : 1
            count += state.resultSubjects.removeValue(forKey: board) == nil ? 0 : 1
            count += state.packWalks.removeValue(forKey: board) == nil ? 0 : 1

            let runs = Set(state.skillRuns.filter { $0.value.subject.board == board }.map(\.key))
            for run in runs { subjects.insert(state.skillRuns[run]!.subject.subject) }
            count += runs.count
            state.skillRuns = state.skillRuns.filter { !runs.contains($0.key) }
            state.skillRunOfRun = state.skillRunOfRun.filter { !runs.contains($0.value) }
            state.nextPhases = state.nextPhases.filter { !runs.contains($0.value) }
            count += state.changeReports.removeValue(forKey: board) == nil ? 0 : 1

            for subject in subjects where state.openings.removeValue(forKey: subject) != nil { count += 1 }

            func drop<Value>(_ map: inout [String: Value]) {
                let before = map.count
                map = map.filter { !islandIDs.contains($0.key) }
                count += before - map.count
            }
            drop(&state.islandSkills)
            drop(&state.walkOffers)
            drop(&state.walkRedirects)
            drop(&state.walkPreludes)
            drop(&state.walkCutReplies)
            drop(&state.walkSceneModes)
            drop(&state.spokenWalkOffers)
            drop(&state.deepDiveOffers)
            let writing = state.writingIslands.count
            state.writingIslands.subtract(islandIDs)
            count += writing - state.writingIslands.count
            return count
        }
    }

    private struct State: Sendable {
        var builtIn = LayerContent()
        var personal = LayerContent()
        var teams: [String: LayerContent] = [:]
        var activeRepo: String?
        var boardRepos: [UUID: String] = [:]
        /// The skill an authored island was written with.
        var islandSkills: [String: String] = [:]
        var boardContexts: [UUID: BoardContext] = [:]
        /// Kept before the board has a skill context, so the context the deep run sets keeps it.
        var boardIslands: [UUID: (skill: String, island: String)] = [:]
        /// Identity belongs to the minted companion: a later topic must never rebind an older panel.
        var companionSubjects: [UUID: [String: (skill: String, subject: String)]] = [:]
        /// An island written from a skill's recipe without a plan, by board.
        var recipeIslands: [UUID: (islandID: String, skill: String, at: Date)] = [:]
        /// Skill islands a job still writes into.
        var writingIslands: Set<String> = []
        /// The voice's offer of ways deeper, held by the walked island until the walk's last frame.
        var walkOffers: [String: String] = [:]
        /// A reserved, never-minted island id -> the island its walk plays on instead.
        var walkRedirects: [String: String] = [:]
        /// The local change a work run handed to a skill, by board.
        var localChanges: [UUID: PullRequestRef] = [:]
        /// Subjects whose opening (gist, scene, walk) was given, one record each.
        var openings: [String: Opening] = [:]
        /// Scene line and line into the walk, said after the reply; the view moves to `#experience`.
        var walkPreludes: [String: [String]] = [:]
        /// Reply sentences cut for a walk, by island.
        var walkCutReplies: [String: WalkCutReply] = [:]
        /// Walk lookups in flight, by board and subject.
        var walkLookups: [UUID: [String: Date]] = [:]
        /// Whether the reply says the scene as its own line, by walked island, with when it decided.
        var walkSceneModes: [String: (ownLine: Bool, at: Date)] = [:]
        /// The offer the walk said after its last frame; Decide holds it as the board's offer.
        var spokenWalkOffers: [String: (line: String, at: Date)] = [:]
        /// Questions queued for the deep run, by board.
        var deepQuestions: [UUID: [QueuedQuestion]] = [:]
        /// Only a deep run writes it.
        var deepResults: [UUID: DeepResult] = [:]
        /// Every subject that got a deep result; `deepResults` keeps only the latest.
        var resultSubjects: [UUID: Set<String>] = [:]
        /// Agent runs a skill owns, by their first run. A resumed session is its next phase.
        var skillRuns: [UUID: SkillRun] = [:]
        var skillRunOfRun: [UUID: UUID] = [:]
        /// A skill run waiting for its next phase, by the task whose session it resumes.
        var nextPhases: [UUID: UUID] = [:]
        /// The offer to go through a deep-dive island, by island, until Decide holds it.
        var deepDiveOffers: [String: (line: String, at: Date)] = [:]
        /// The pack whose first-pass picture the whiteboard owns, and its subject.
        var packWalks: [UUID: Decide.BoardState.PackWalk] = [:]
        /// The change a finished work run made (`handOff`); its report answers questions about it.
        /// A later change replaces it.
        var changeReports: [UUID: DeepSubject] = [:]
    }

    /// The pull request, its revision and the skill version.
    public struct DeepSubject: Sendable, Equatable {
        public var board: UUID
        public var subject: String
        public var revision: String
        public var skill: String
        public init(board: UUID, subject: String, revision: String, skill: String) {
            self.board = board
            self.subject = subject
            self.revision = revision
            self.skill = skill
        }
        /// FNV-1a hash of the diff text, in hex.
        public static func revision(ofDiff diff: String) -> String {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in diff.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
            return String(hash, radix: 16)
        }
        public var memoryID: String { "deep-dive:\(subject):\(revision):\(skill)" }
    }

    public struct DeepResult: Sendable, Equatable {
        public var subject: DeepSubject
        public var plan: PresentationPlan
        public var answers: String?
        /// Set once its job started.
        public var islandID: String?
        public init(subject: DeepSubject, plan: PresentationPlan, answers: String? = nil, islandID: String? = nil) {
            self.subject = subject
            self.plan = plan
            self.answers = answers
            self.islandID = islandID
        }
    }

    private let state = Mutex(State())

    public init() {}

    // MARK: Loading

    /// The bundle's `PresentationSkills`, else (a dev run from `.build`) the repo's `Resources/PresentationSkills`.
    public static func builtInRoot(bundle: Bundle = .main, sourceFile: String = #filePath) -> URL? {
        #if os(WASI)
        // `Bundle.main` traps on WASI; the web host passes packs in memory (`load(packs:)`).
        return nil
        #else
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        if let bundled = bundle.resourceURL?.appendingPathComponent("PresentationSkills", isDirectory: true),
           files.fileExists(atPath: bundled.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return bundled
        }
        // Sources/Base/Plan/PresentationSkill.swift -> repository root.
        let repo = URL(fileURLWithPath: sourceFile).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var candidates = [repo.appendingPathComponent("Resources/PresentationSkills", isDirectory: true)]
        if let executable = bundle.executableURL {
            var folder = executable.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(folder.appendingPathComponent("Resources/PresentationSkills", isDirectory: true))
                folder = folder.deletingLastPathComponent()
            }
        }
        return candidates.first { files.fileExists(atPath: $0.path, isDirectory: &isDirectory) && isDirectory.boolValue }
        #endif
    }

    // MARK: Loading from memory

    private static let hostSharedLayers = Mutex<[String: String]>([:])

    static func hostSharedFile(_ id: String) -> String? {
        hostSharedLayers.withLock { $0[id] }
    }

    /// Files keyed by path relative to the layer root, read with `readLayer`'s folder rules.
    static func readLayer(files: [String: Data], layer: PresentationSkill.Layer)
        -> (content: LayerContent, shared: [String: String]) {
        var content = LayerContent()
        var shared: [String: String] = [:]
        var packs: [String: [String: String]] = [:]
        for (path, data) in files {
            let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard parts.count == 2, !parts[0].hasPrefix("."), !parts[1].hasPrefix(".") else { continue }
            let text = String(decoding: data, as: UTF8.self)
            switch parts[0] {
            case PresentationSkill.sharedLayersFolder:
                if parts[1].hasSuffix(".md") { shared[String(parts[1].dropLast(3))] = text }
            case "_research":
                if parts[1].hasSuffix(".md") { content.methods[String(parts[1].dropLast(3))] = text }
            default:
                packs[parts[0], default: [:]][parts[1]] = text
            }
        }
        for (name, packFiles) in packs.sorted(by: { $0.key < $1.key }) {
            do {
                let skill = try PresentationSkill.load(
                    id: name, layer: layer, read: { packFiles[$0] },
                    sharedFile: { shared[$0] ?? PresentationSkill.sharedFile($0) })
                content.skills[skill.id] = skill
            } catch {
                Trace.line("presentation-skills: skipped \(name) reason=\(error) layer=\(layer.rawValue)")
            }
        }
        return (content, shared)
    }

    /// The web host's load. Built-in packs replace the built-in layer and their `_layers` become the
    /// shared layers. Never touches `Bundle.main` or the file system.
    public func load(packs files: [String: Data], layer: PresentationSkill.Layer = .builtIn) {
        let (content, shared) = Self.readLayer(files: files, layer: layer)
        if layer == .builtIn {
            Self.hostSharedLayers.withLock { $0 = shared }
        }
        state.withLock {
            switch layer {
            case .builtIn: $0.builtIn = content
            case .personal: $0.personal = content
            case .team:
                if let repo = $0.activeRepo { $0.teams[repo] = content }
            }
        }
        Trace.line("presentation-skills: loaded \(layer.rawValue) from memory="
                   + content.skills.keys.sorted().joined(separator: ",")
                   + " methods=\(content.methods.keys.sorted().joined(separator: ","))")
    }

    /// A folder that does not parse is skipped and logged; dot folders are not skills.
    static func readLayer(_ root: URL?, layer: PresentationSkill.Layer) -> LayerContent {
        var content = LayerContent()
        guard let root, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return content
        }
        for name in names.sorted() {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard !name.hasPrefix("."), FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            if name == PresentationSkill.sharedLayersFolder { continue }
            if name == "_research" {
                for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                where file.hasSuffix(".md") {
                    let id = String(file.dropLast(3))
                    if let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) {
                        content.methods[id] = text
                    }
                }
                continue
            }
            do {
                let skill = try PresentationSkill.load(folder: folder, layer: layer)
                content.skills[skill.id] = skill
            } catch {
                Trace.line("presentation-skills: skipped \(name) reason=\(error) layer=\(layer.rawValue)")
            }
        }
        return content
    }

    public func loadAtLaunch(builtInRoot: URL? = PresentationSkillRegistry.builtInRoot(),
                             home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let builtIn = Self.readLayer(builtInRoot, layer: .builtIn)
        let personal = Self.readLayer(home.appendingPathComponent(".bicycle/skills", isDirectory: true),
                                      layer: .personal)
        state.withLock {
            $0.builtIn = builtIn
            $0.personal = personal
        }
        Trace.line("presentation-skills: loaded built-in=\(builtIn.skills.keys.sorted().joined(separator: ","))"
                   + " personal=\(personal.skills.keys.sorted().joined(separator: ","))"
                   + " methods=\(builtIn.methods.keys.sorted().joined(separator: ","))"
                   + " root=\(builtInRoot?.path ?? "none")")
    }

    /// Rereads the team layer (`<repo>/.bicycle/skills`) and makes the repository the active one.
    public func openRepo(_ repo: String, board: UUID? = nil) {
        let path = repo.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return }
        let team = Self.readLayer(URL(fileURLWithPath: path).appendingPathComponent(".bicycle/skills",
                                                                                   isDirectory: true),
                                  layer: .team)
        state.withLock {
            $0.teams[path] = team
            $0.activeRepo = path
            if let board { $0.boardRepos[board] = path }
        }
        if !team.skills.isEmpty {
            Trace.line("presentation-skills: team repo=\(path) skills=\(team.skills.keys.sorted().joined(separator: ","))")
        }
    }

    // MARK: Reading

    private static func merged(_ state: State, repo: String?) -> LayerContent {
        var content = state.builtIn
        let team = (repo ?? state.activeRepo).flatMap { state.teams[$0] }
        for layer in [team, state.personal].compactMap({ $0 }) {
            for (id, skill) in layer.skills { content.skills[id] = skill }
            for (id, text) in layer.methods { content.methods[id] = text }
        }
        return content
    }

    /// `_` and `-` read as the same, case ignored.
    static func find(_ id: String, in skills: [String: PresentationSkill]) -> PresentationSkill? {
        if let exact = skills[id] { return exact }
        let wanted = PresentationSkill.normalisedID(id)
        return skills.first { PresentationSkill.normalisedID($0.key) == wanted }?.value
    }

    public func skills(repo: String? = nil) -> [PresentationSkill] {
        state.withLock { Self.merged($0, repo: repo) }.skills.values.sorted { $0.id < $1.id }
    }

    public func skill(_ id: String, repo: String? = nil) -> PresentationSkill? {
        Self.find(id, in: state.withLock { Self.merged($0, repo: repo) }.skills)
    }

    /// A pasted pull request link warms up this skill's quick plan.
    public func skill(forSubject kind: String, repo: String? = nil) -> PresentationSkill? {
        skills(repo: repo).first { !$0.isGeneral && $0.subjects.contains(kind) }
    }

    public func skill(presenting subject: PullRequestRef, repo: String? = nil) -> PresentationSkill? {
        skill(forSubject: subject.kind == .pullRequest ? PresentationSkill.pullRequestSubject
                                                         : PresentationSkill.diffSubject, repo: repo)
    }

    /// The subject decides the pack; no rule names a pack.
    public func packID(forSubject kind: String) -> String? {
        skill(forSubject: kind).map { PresentationSkill.normalisedID($0.id) }
    }

    public func general(repo: String? = nil) -> PresentationSkill {
        skill(PresentationSkill.generalID, repo: repo) ?? .fallbackGeneral
    }

    /// Empty when only `general` exists, so the question is not asked.
    public func jevOptions(repo: String? = nil) -> [JevAnswers.Option] {
        let all = skills(repo: repo)
        guard all.contains(where: { !$0.isGeneral }) else { return [] }
        var options = all.map { skill in
            JevAnswers.Option(key: skill.id, label: Self.oneLine("\(skill.description) Use when: \(skill.triggers)"))
        }
        if !all.contains(where: \.isGeneral) {
            options.append(JevAnswers.Option(key: PresentationSkill.generalID,
                                             label: PresentationSkill.fallbackGeneral.description))
        }
        return options
    }

    static func oneLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Order: Jev's pick at the floor; the joined task's pack (its newest island with one); the anchored island's
    /// skill; `general`.
    public func resolve(jev id: String?, confidence: Double?, board: UUID?, taskIslands: [String] = [],
                        anchoredIsland: String?, repo: String? = nil) -> (skill: PresentationSkill, source: String) {
        state.withLock { state in
            let content = Self.merged(state, repo: repo ?? board.flatMap { state.boardRepos[$0] })
            let general = content.skills[PresentationSkill.generalID] ?? .fallbackGeneral
            if let id, (confidence ?? 0) >= PresentationSkill.confidenceFloor {
                if PresentationSkill.normalisedID(id) == PresentationSkill.generalID { return (general, "jev") }
                if let skill = Self.find(id, in: content.skills) {
                    // Approved implementation work must not inherit a stale research pack's read-only governance.
                    if skill.presentsLoop { return (general, skill.loopName) }
                    return (skill, "jev")
                }
            }
            for island in taskIslands.reversed() + [anchoredIsland].compactMap({ $0 }) {
                if let kept = state.islandSkills[island], let skill = Self.find(kept, in: content.skills) {
                    return (skill, island == anchoredIsland ? "island" : "task")
                }
            }
            return (general, id == nil ? "default" : "fallback")
        }
    }

    /// A recipe island with no plan; a research run of the same skill that ends soon after amends it.
    public func rememberRecipeIsland(_ islandID: String, skill: String, board: UUID, now: Date = Date()) {
        state.withLock {
            $0.islandSkills[islandID] = skill
            $0.recipeIslands[board] = (islandID, skill, now)
        }
    }

    public func brief(for skill: PresentationSkill, repo: String? = nil) -> PresentationSkillBrief {
        let methods = state.withLock { Self.merged($0, repo: repo) }.methods
        return PresentationSkillBrief(skill: skill, methods: skill.research.map { id in
            if methods[id] == nil { Trace.line("presentation-skills: method \(id) not found skill=\(skill.tag)") }
            return (id, methods[id] ?? "")
        })
    }

    // MARK: Board state

    public func rememberIsland(_ islandID: String, skill: String, board: UUID? = nil) {
        state.withLock {
            $0.islandSkills[islandID] = skill
            if let board {
                $0.boardIslands[board] = (skill, islandID)
                if $0.boardContexts[board]?.skill.id == skill { $0.boardContexts[board]?.islandID = islandID }
            }
        }
    }

    /// The first anchor `reply` names (id, `#id`, or its words), whole word, case-insensitive.
    public func anchorNamed(in reply: String, board: UUID) -> (islandID: String, anchor: String)? {
        guard let context = boardContext(board), context.plan != nil, let island = context.islandID else { return nil }
        let text = " " + reply.lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : " " }
            .reduce(into: "") { $0.append($1) } + " "
        var best: (index: String.Index, anchor: String)?
        for anchor in context.skill.sectionAnchors {
            let forms = Set([anchor, anchor.replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")])
            for form in forms {
                guard let range = text.range(of: " \(form) ") else { continue }
                if best == nil || range.lowerBound < best!.index { best = (range.lowerBound, anchor) }
            }
        }
        return best.map { (island, $0.anchor) }
    }

    public func setWriting(_ islandID: String, _ writing: Bool) {
        state.withLock {
            if writing { $0.writingIslands.insert(islandID) } else { $0.writingIslands.remove(islandID) }
        }
    }

    /// The voice-context island, else a recipe island still waiting for its research run.
    public func skillIsland(board: UUID) -> String? {
        state.withLock { $0.boardContexts[board]?.islandID ?? $0.recipeIslands[board]?.islandID }
    }

    public func spokenGist(island: String) -> String? {
        state.withLock { state in
            state.boardContexts.values.first { $0.islandID == island }?.plan?.spokenGist
        }
    }

    /// Said by the walk after its last frame.
    public func holdWalkOffer(_ offer: String, walking island: String) {
        state.withLock { $0.walkOffers[island] = offer }
    }

    /// `nil` drops it (a pasted pull request replaces it).
    public func setLocalChange(_ change: PullRequestRef?, board: UUID) {
        state.withLock { $0.localChanges[board] = change }
    }

    public func localChange(board: UUID) -> PullRequestRef? {
        state.withLock { $0.localChanges[board] }
    }

    /// The revision (FNV-1a of the diff) and diff seen last; after a change, the revision before and
    /// the files that changed.
    public struct Opening: Sendable, Equatable {
        public var revision: String
        public var diff: String
        public var previous: String?
        public var changedFiles: [String] = []
    }

    /// After it, every turn about the subject is answered inside the skill, also after a new revision.
    public func noteOpeningGiven(subject: String, revision: String, diff: String) {
        let first = state.withLock { state -> Bool in
            guard state.openings[subject] == nil else { return false }
            state.openings[subject] = Opening(revision: revision, diff: diff)
            return true
        }
        if first { Trace.line("skill opening given subject=\(subject) revision=\(revision.isEmpty ? "none" : revision)") }
    }

    /// `nil` before its opening. A new revision keeps the record; the opening is not given again.
    public func opening(subject: String, revision: String, diff: String) -> Opening? {
        let revised = state.withLock { state -> Opening? in
            guard var record = state.openings[subject] else { return nil }
            if !revision.isEmpty, record.revision != revision {
                record.changedFiles = Self.changedFiles(from: record.diff, to: diff)
                record.previous = record.revision.isEmpty ? nil : record.revision
                record.revision = revision
                record.diff = diff
                state.openings[subject] = record
                Trace.line("skill subject revised subject=\(subject) previous=\(record.previous ?? "none")"
                           + " revision=\(revision) changed_files=\(record.changedFiles.count)")
            }
            return record
        }
        return revised
    }

    /// In the order of `new`, then files only `old` has.
    static func changedFiles(from old: String, to new: String) -> [String] {
        func parts(_ diff: String) -> [(file: String, text: String)] {
            diff.components(separatedBy: "\ndiff --git ").enumerated().compactMap { index, part in
                let text = index == 0 ? String(part.drop { $0 != "d" }.dropFirst("diff --git ".count)) : part
                guard let line = text.split(separator: "\n", maxSplits: 1).first,
                      let file = line.split(separator: " ").last.map({ String($0.dropFirst(2)) }) else { return nil }
                return (file, text)
            }
        }
        let before = Dictionary(parts(old).map { ($0.file, $0.text) }, uniquingKeysWith: { first, _ in first })
        let after = parts(new)
        let changed = after.filter { before[$0.file] != $0.text }.map(\.file)
        let gone = before.keys.filter { key in !after.contains { $0.file == key } }.sorted()
        return changed + gone
    }

    public func takeWalkOffer(walking island: String) -> String? {
        state.withLock { $0.walkOffers.removeValue(forKey: island) }
    }

    /// The new island was not minted because the skill's island is still being written.
    public func redirectWalk(from reserved: String, to island: String) {
        state.withLock { $0.walkRedirects[reserved] = island }
    }

    public func walkIsland(_ island: String) -> String {
        state.withLock { $0.walkRedirects[island] } ?? island
    }

    public func holdWalkPrelude(_ lines: [String], walking island: String) {
        state.withLock { $0.walkPreludes[island] = lines }
    }

    public func takeWalkPrelude(walking island: String) -> [String]? {
        state.withLock { $0.walkPreludes.removeValue(forKey: island) }
    }

    /// One lookup per subject: follow-ups wait for its answer instead of sending more agents.
    public func noteWalkLookup(board: UUID, subject: String, now: Date = Date()) {
        state.withLock { $0.walkLookups[board, default: [:]][subject] = now }
        Trace.line("walk lookup in flight board=\(board.uuidString.prefix(8)) subject=\(subject)")
    }

    /// Out while the board has an open task, or for `walkLookupGrace` after sending (its task may not
    /// be listed yet), never past `deepRunTimeLimit`.
    public func walkLookupsWorking(board: UUID, openTasks: Int, now: Date = Date()) -> Set<String> {
        state.withLock { state in
            let sent = state.walkLookups[board] ?? [:]
            let kept = sent.filter { _, at in
                let age = now.timeIntervalSince(at)
                return age < Self.deepRunTimeLimit && (openTasks > 0 || age < Self.walkLookupGrace)
            }
            state.walkLookups[board] = kept.isEmpty ? nil : kept
            return Set(kept.keys)
        }
    }

    public static let walkLookupGrace: TimeInterval = 30

    /// The cut-reply slot of a whiteboard teaching walk; island Loop walks use their island.
    public static let whiteboardWalk = "whiteboard_walk"

    /// Sentences the reply guard cut: dropped when the walk starts, said when it never starts.
    /// Returned to say now when this turn's walk already ended with no steps.
    @discardableResult
    public func holdWalkCutReply(_ text: String, walking island: String, turn: UUID? = TurnLedger.latest,
                                 now: Date = Date()) -> String? {
        state.withLock { state -> String? in
            if let ended = state.walkCutReplies[island], ended.turn == turn, let failed = ended.walkFailed {
                state.walkCutReplies[island] = nil
                return failed ? text : nil
            }
            state.walkCutReplies[island] = WalkCutReply(text: text, turn: turn, at: now)
            return nil
        }
    }

    /// The turn's walk ended: its held cut comes back to say when the walk had no steps. A cut held after this
    /// finds the end in the slot, so a walk that fails first still has its cut said.
    public func endWalk(_ island: String, turn: UUID?, failed: Bool, now: Date = Date()) -> String? {
        state.withLock { state -> String? in
            guard let held = state.walkCutReplies[island], held.turn == turn, held.walkFailed == nil else {
                state.walkCutReplies[island] = WalkCutReply(text: "", turn: turn, at: now, walkFailed: failed)
                return nil
            }
            state.walkCutReplies[island] = nil
            return failed && !held.text.isEmpty ? held.text : nil
        }
    }

    public func takeWalkCutReply(walking island: String) -> WalkCutReply? {
        state.withLock { $0.walkCutReplies.removeValue(forKey: island) }
    }

    public struct WalkCutReply: Sendable, Equatable {
        public var text: String
        public var turn: UUID?
        public var at: Date
        /// The turn's walk ended before its cut was held; true when it had no steps.
        public var walkFailed: Bool? = nil

        /// No newer turn and no barge-in since: said late, they would answer an old question.
        public func stillCurrent(latestTurn: UUID?, lastBargeIn: Date?) -> Bool {
            guard turn == latestTurn else { return false }
            if let lastBargeIn, lastBargeIn >= at { return false }
            return true
        }
    }

    public func setWalkSceneMode(ownLine: Bool, walking island: String) {
        state.withLock { $0.walkSceneModes[island] = (ownLine, Date()) }
    }

    /// Taken once; `nil` when the reply has not decided yet.
    public func walkSceneMode(walking island: String, since: Date) -> Bool? {
        state.withLock { state -> Bool? in
            guard let mode = state.walkSceneModes[island], mode.at >= since else { return nil }
            state.walkSceneModes[island] = nil
            return mode.ownLine
        }
    }

    public func noteWalkOfferSpoken(_ line: String, island: String) {
        state.withLock { $0.spokenWalkOffers[island] = (line, Date()) }
    }

    public func takeSpokenWalkOffer(island: String) -> (line: String, at: Date)? {
        state.withLock { $0.spokenWalkOffers.removeValue(forKey: island) }
    }

    // MARK: The skill run

    /// One skill, one subject, one card; `x-bicycle.run` says the rest. A resumed session is its next phase.
    public struct SkillRun: Sendable, Equatable {
        public var id: UUID
        public var subject: DeepSubject
        public var contract: PresentationSkill.Presentation.RunContract
        public var title: String?
        /// From 1.
        public var phase: Int = 1
        /// Every phase writes into the first run's card.
        public var card: String
        public var runs: [UUID]
        public var done = false
        /// `deepRunsWorking` caps the wait.
        public var startedAt = Date()

        public var phaseLabel: String? {
            contract.phases.indices.contains(phase - 1) ? contract.phases[phase - 1] : nil
        }

        public var cardTitle: String? {
            guard let title else { return nil }
            return phaseLabel.map { "\(title) · \($0)" } ?? title
        }

        public var speaksAtStop: Bool { !contract.speaksOnceWhenDone || done }
    }

    /// Set when its brief is built.
    public func claimDeepRun(_ run: UUID, subject: DeepSubject) {
        let skillID = subject.skill.split(separator: "@").first.map(String.init) ?? subject.skill
        let contract = skill(skillID)?.presentation.run ?? .init()
        let made = state.withLock { state -> SkillRun in
            if let owner = state.skillRunOfRun[run], let kept = state.skillRuns[owner] { return kept }
            let made = SkillRun(id: run, subject: subject, contract: contract,
                                title: contract.cardTitle(subject: subject.subject),
                                card: "working-\(run.uuidString.lowercased())", runs: [run])
            state.skillRuns[run] = made
            state.skillRunOfRun[run] = run
            return made
        }
        Trace.line("deep run claimed run=\(run.uuidString.prefix(8).lowercased()) subject=\(subject.subject)"
                   + " revision=\(subject.revision) skill=\(subject.skill)")
        Trace.line("skill run started run=\(run.uuidString.prefix(8).lowercased()) skill=\(subject.skill)"
                   + " subject=\(subject.subject) title=\(made.title ?? "brief") phases=\(contract.phases.count)"
                   + " done=\(contract.done) speaks=\(contract.speaks)")
    }

    public func deepRunSubject(_ run: UUID) -> DeepSubject? {
        skillRun(forRun: run)?.subject
    }

    public func skillRun(forRun run: UUID) -> SkillRun? {
        state.withLock { state in state.skillRunOfRun[run].flatMap { state.skillRuns[$0] } }
    }

    /// Only when it is not the run's own card (a later phase).
    public func skillRunCard(forRun run: UUID) -> String? {
        state.withLock { state in
            guard let owner = state.skillRunOfRun[run], owner != run else { return nil }
            return state.skillRuns[owner]?.card
        }
    }

    public func expectNextPhase(of run: UUID, task: UUID) {
        state.withLock { state in
            guard let owner = state.skillRunOfRun[run] else { return }
            state.nextPhases[task] = owner
        }
    }

    public func cancelNextPhase(task: UUID) {
        _ = state.withLock { $0.nextPhases.removeValue(forKey: task) }
    }

    /// Once. Returns the skill run that owns `run` after the call.
    @discardableResult
    public func bindNextPhase(run: UUID, task: UUID) -> SkillRun? {
        let bound = state.withLock { state -> (SkillRun?, Bool) in
            if let owner = state.skillRunOfRun[run] { return (state.skillRuns[owner], false) }
            guard let owner = state.nextPhases.removeValue(forKey: task), var kept = state.skillRuns[owner],
                  owner != run else { return (nil, false) }
            kept.phase += 1
            kept.runs.append(run)
            state.skillRuns[owner] = kept
            state.skillRunOfRun[run] = owner
            return (kept, true)
        }
        if let made = bound.0, bound.1 {
            Trace.line("skill run phase run=\(run.uuidString.prefix(8).lowercased())"
                       + " owner=\(made.id.uuidString.prefix(8).lowercased()) phase=\(made.phase)"
                       + " label=\(made.phaseLabel ?? "none") card=\(made.card) skill=\(made.subject.skill)")
        }
        return bound.0
    }

    public func finishSkillRun(_ run: UUID, reason: String) {
        let made = state.withLock { state -> SkillRun? in
            guard let owner = state.skillRunOfRun[run], var kept = state.skillRuns[owner], !kept.done else { return nil }
            kept.done = true
            state.skillRuns[owner] = kept
            return kept
        }
        guard let made else { return }
        Trace.line("skill run done owner=\(made.id.uuidString.prefix(8).lowercased()) phase=\(made.phase)"
                   + " skill=\(made.subject.skill) subject=\(made.subject.subject) reason=\(reason)")
    }

    public func deepRunOpen(board: UUID, subject: String) -> Bool {
        deepRunsWorking(board: board).contains(subject)
    }

    public static let deepRunTimeLimit: TimeInterval = 20 * 60

    /// Done runs, subjects with their own result, and runs past `deepRunTimeLimit` are not working.
    public func deepRunsWorking(board: UUID, now: Date = Date()) -> Set<String> {
        state.withLock { state in
            let answered = state.resultSubjects[board] ?? []
            return Set(state.skillRuns.values.filter { run in
                run.subject.board == board && !run.done && !answered.contains(run.subject.subject)
                    && now.timeIntervalSince(run.startedAt) < Self.deepRunTimeLimit
            }.map(\.subject.subject))
        }
    }

    /// Open or done, as `subject` or `subject@revision`.
    public func deepRunSubjects(board: UUID) -> Set<String> {
        state.withLock { state in
            Set(state.skillRuns.values.map(\.subject).filter { $0.board == board }.flatMap { subject -> [String] in
                subject.revision.isEmpty ? [subject.subject]
                    : [subject.subject, subject.subject + "@" + subject.revision]
            })
        }
    }

    /// The finished run `run` made the change now `subject`. Not a deep run; a question about the
    /// change the context answers is answered from its report. One per board.
    public func noteChangeReport(run: UUID, subject: DeepSubject) {
        state.withLock { $0.changeReports[subject.board] = subject }
        Trace.line("change report held run=\(run.uuidString.prefix(8).lowercased()) subject=\(subject.subject)"
                   + " revision=\(subject.revision)")
    }

    /// As `subject@revision`.
    public func changeReportSubject(board: UUID) -> String? {
        state.withLock { $0.changeReports[board].map { $0.subject + "@" + $0.revision } }
    }

    /// The pack's first-pass picture was walked on the whiteboard; deeper layers go on a companion
    /// island of the same pack or on its section island.
    public func notePackWalk(skill: String, subject: String, board: UUID) {
        state.withLock { state in
            let previous = state.packWalks[board]
            state.packWalks[board] = .init(skill: skill, subject: subject,
                record: previous?.skill == skill && previous?.subject == subject ? previous?.record : nil,
                focus: previous?.skill == skill && previous?.subject == subject ? previous?.focus : nil)
        }
        Trace.line("pack walk on whiteboard skill=\(skill) board=\(board.uuidString.prefix(8))"
                   + " subject_chars=\(subject.count)")
    }

    public func packWalk(board: UUID) -> Decide.BoardState.PackWalk? {
        state.withLock { $0.packWalks[board] }
    }

    /// Only for the subject that requested it: a late writer must not become a new subject's picture.
    public func notePackExample(_ record: ExampleRecord, requested: Decide.BoardState.PackWalk,
                                board: UUID, surface: SurfaceID) {
        let accepted = state.withLock { state in
            guard let held = state.packWalks[board], held.skill == requested.skill,
                  held.subject == requested.subject else { return false }
            state.packWalks[board]?.record = record
            if let id = record.places.first?.id ?? record.items.first?.id {
                state.packWalks[board]?.focus = Address(surface: surface, part: id)
            }
            return true
        }
        Trace.line("pack example subject matched=\(accepted) board=\(board.uuidString.prefix(8))"
                   + " subject_chars=\(requested.subject.count)")
    }

    /// Only while this exact record is still the board's scoped walk: late jobs cannot borrow a new
    /// topic, and amendments cannot change a panel's identity.
    public func rememberCompanionExample(_ record: ExampleRecord, island: String, board: UUID) {
        state.withLock { state in
            guard state.companionSubjects[board]?[island] == nil,
                  let walk = state.packWalks[board], walk.record == record else { return }
            state.companionSubjects[board, default: [:]][island] = (walk.skill, walk.subject)
        }
    }

    public func companionSubject(island: String, skill: String, board: UUID) -> String? {
        state.withLock { state in
            guard let held = state.companionSubjects[board]?[island],
                  PresentationSkill.normalisedID(held.skill) == PresentationSkill.normalisedID(skill) else { return nil }
            return held.subject
        }
    }

    /// Keyed by run and subject: a board-only queue handed a cancelled run's questions to the next run.
    struct QueuedQuestion: Sendable, Equatable {
        var text: String
        var run: UUID?
        var subject: String?
    }

    // Answer now, fill later.
    /// The question was already answered as a section; the run adds its fuller answer when it lands.
    /// Queued only while the island's own run is open on the same subject and revision.
    public func queueDeepQuestion(_ question: String, board: UUID, for target: Decide.TurnPlan.QueuedForRun) {
        let count = state.withLock { state -> Int? in
            let owner = state.skillRunOfRun[target.run] ?? target.run
            guard let run = state.skillRuns[owner], run.subject.board == board, !run.done,
                  run.subject.subject == target.subject, run.subject.revision == target.revision,
                  state.deepResults[board]?.subject.subject != target.subject else { return nil }
            var queue = state.deepQuestions[board] ?? []
            if !queue.contains(where: { $0.text == question && $0.run == owner }) {
                queue.append(QueuedQuestion(text: question, run: owner, subject: target.subject))
            }
            state.deepQuestions[board] = queue
            return queue.count
        }
        Trace.line("deep run question \(count == nil ? "not queued reason=run_changed" : "queued")"
                   + " board=\(board.uuidString.prefix(8)) queued=\(count ?? 0)"
                   + " run=\(target.run.uuidString.prefix(8).lowercased())"
                   + " subject=\(target.subject)@\(target.revision) chars=\(question.count) answered_now=yes")
    }

    /// With the revision it reads.
    public func openDeepRun(board: UUID, subject: String) -> Decide.TurnPlan.QueuedForRun? {
        state.withLock { state in
            guard state.deepResults[board]?.subject.subject != subject,
                  let run = state.skillRuns.values.first(where: {
                      $0.subject.board == board && $0.subject.subject == subject && !$0.done
                  }) else { return nil }
            return Decide.TurnPlan.QueuedForRun(run: run.id, subject: subject, revision: run.subject.revision)
        }
    }

    /// All the board's with no run. A question queued while no run was open goes to any.
    private func questions(_ state: State, board: UUID, run: UUID?) -> [QueuedQuestion] {
        let queue = state.deepQuestions[board] ?? []
        guard let run else { return queue }
        let owner = state.skillRunOfRun[run] ?? run
        return queue.filter { $0.run == nil || $0.run == owner }
    }

    /// Only for a caller that answers them in the same step; anything else peeks, answers, then
    /// removes, so a question is never dropped unanswered.
    public func takeDeepQuestions(board: UUID, run: UUID? = nil) -> [String] {
        state.withLock { state in
            let taken = questions(state, board: board, run: run)
            let left = (state.deepQuestions[board] ?? []).filter { !taken.contains($0) }
            state.deepQuestions[board] = left.isEmpty ? nil : left
            return taken.map(\.text)
        }
    }

    public func peekDeepQuestions(board: UUID, run: UUID? = nil) -> [String] {
        state.withLock { questions($0, board: board, run: run).map(\.text) }
    }

    public func removeDeepQuestions(_ questions: [String], board: UUID) {
        guard !questions.isEmpty else { return }
        let left = state.withLock { state -> Int in
            let queue = (state.deepQuestions[board] ?? []).filter { !questions.contains($0.text) }
            state.deepQuestions[board] = queue.isEmpty ? nil : queue
            return queue.count
        }
        Trace.line("deep run questions removed board=\(board.uuidString.prefix(8)) removed=\(questions.count) left=\(left)")
    }

    /// So the next run of the board never gets them.
    public func dropDeepQuestions(run: UUID, board: UUID, reason: String) {
        let dropped = state.withLock { state -> Int in
            let owner = state.skillRunOfRun[run] ?? run
            let queue = state.deepQuestions[board] ?? []
            // A question with no run goes too, so no later run is handed it.
            let left = queue.filter { $0.run != owner && $0.run != nil }
            state.deepQuestions[board] = left.isEmpty ? nil : left
            return queue.count - left.count
        }
        guard dropped > 0 else { return }
        Trace.line("deep run questions dropped board=\(board.uuidString.prefix(8))"
                   + " run=\(run.uuidString.prefix(8).lowercased()) count=\(dropped) reason=\(reason)")
    }

    /// The idle clock holds while one is owed.
    public func owesDeepQuestions(board: UUID) -> Bool {
        state.withLock { !($0.deepQuestions[board] ?? []).isEmpty }
    }

    /// A quick plan never calls this, so a quick result never replaces a deep one.
    public func setDeepResult(_ result: DeepResult, board: UUID) {
        state.withLock { state in
            state.deepResults[board] = result
            state.resultSubjects[board, default: []].insert(result.subject.subject)
        }
    }

    public func holdDeepDiveOffer(_ line: String, island: String) {
        state.withLock { $0.deepDiveOffers[island] = (line, Date()) }
    }

    /// Taken once.
    public func takeDeepDiveOffer(among islands: Set<String>) -> (island: String, line: String, at: Date)? {
        state.withLock { state in
            guard let island = state.deepDiveOffers.keys.first(where: islands.contains),
                  let offer = state.deepDiveOffers.removeValue(forKey: island) else { return nil }
            return (island, offer.line, offer.at)
        }
    }

    public func deepResult(board: UUID) -> DeepResult? {
        state.withLock { $0.deepResults[board] }
    }

    public func isWriting(_ islandID: String) -> Bool {
        state.withLock { $0.writingIslands.contains(islandID) }
    }

    public func islandSkill(_ islandID: String) -> String? {
        state.withLock { $0.islandSkills[islandID] }
    }

    /// Empty for an island of no skill.
    public func walkOptions(island islandID: String) -> Set<String> {
        guard let id = islandSkill(islandID), let skill = skill(id) else { return [] }
        return skill.presentation.walkOptions
    }

    /// `general` clears it.
    public func setBoardContext(_ skill: PresentationSkill, plan: PresentationPlan?, board: UUID) {
        let kept = state.withLock { held -> String? in
            let old = held.boardContexts[board]
            var context = BoardContext(skill: skill, plan: plan, subject: old?.subject)
            if old?.skill.id == skill.id { context.islandID = old?.islandID }
            if context.islandID == nil, let written = held.boardIslands[board], written.skill == skill.id {
                context.islandID = written.island
            }
            held.boardContexts[board] = skill.isGeneral ? nil : context
            return skill.isGeneral ? nil : context.islandID
        }
        if let kept {
            Trace.line("skill board context kept island=\(kept) skill=\(skill.id) board=\(board.uuidString.prefix(8))")
        }
    }

    public func boardContext(_ board: UUID) -> BoardContext? {
        state.withLock { $0.boardContexts[board] }
    }

    /// After the fixed base prompt: voice goals, then plan summary once a plan exists. `nil` with no skill.
    public func voiceBlock(board: UUID) -> String? {
        guard let context = boardContext(board) else { return nil }
        var lines = ["PRESENTATION SKILL \(context.skill.tag). Goals for you, not lines to read out:",
                     context.skill.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let plan = context.plan {
            // The gist when the plan has it, else the field summary.
            let gist = plan.voiceGist
            let summary = gist.isEmpty ? plan.summary() : gist
            if !summary.isEmpty { lines.append("The explanation plan of the island, in short:\n" + summary) }
            // Existing sections are told per turn (ON SCREEN NOW); declared anchors are not claims about the island.
        }
        if let entry = PullRequestMaterialStore.shared.entry(board: board) {
            lines.append("Subject kind: \(entry.pr.kind.rawValue). Subject: \(entry.pr.shortName).")
            // The subject changed since the person saw its opening.
            if let key = subject(board: board),
               let record = state.withLock({ $0.openings[key] }), let previous = record.previous {
                lines.append("Subject revised: the person saw revision \(previous); it is now revision "
                             + "\(record.revision). Files changed since: "
                             + (record.changedFiles.isEmpty ? "none found" : record.changedFiles.joined(separator: ", ")))
            }
        }
        // Later questions read the deep run's analysis (also in working memory).
        if let deep = deepResult(board: board), PresentationSkill.normalisedID(deep.subject.skill)
            == PresentationSkill.normalisedID(context.skill.id) {
            let summary = deep.plan.voiceGist.isEmpty ? deep.plan.summary() : deep.plan.voiceGist
            lines.append("The deep dive analysis of \(deep.subject.subject) (revision \(deep.subject.revision)):\n" + summary)
            if let answers = deep.answers, !answers.isEmpty {
                lines.append("The deep dive answers to the queued questions:\n" + answers)
            }
            if let island = deep.islandID { lines.append("The deep-dive island: \(island)") }
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

extension PresentationSkill: CustomReflectable {}
