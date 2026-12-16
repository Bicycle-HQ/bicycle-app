import Foundation

/// Everything on the canvas is one `CanvasObject`. `id` is a string so agent-named ids round-trip losslessly.
public struct CanvasObject: Equatable, Sendable, Identifiable {
    public let id: String
    public var kind: Kind
    public var frame: BoardRect
    public var label: String?
    public var style: Style
    /// Monotonic, bumped by the last writer; not enforced here.
    public var revision: Int
    public var author: Author
    public var parentID: String?
    /// Set by `collapse` on descendants; the object stays in the document so `expand` restores exactly these ids.
    public var hidden: Bool
    public var edge: EdgePayload?
    public var island: IslandPayload?

    public init(
        id: String,
        kind: Kind,
        frame: BoardRect,
        label: String? = nil,
        style: Style = Style(),
        revision: Int = 0,
        author: Author,
        parentID: String? = nil,
        hidden: Bool = false,
        edge: EdgePayload? = nil,
        island: IslandPayload? = nil
    ) {
        self.id = id
        self.kind = kind
        self.frame = frame
        self.label = label
        self.style = style
        self.revision = revision
        self.author = author
        self.parentID = parentID
        self.hidden = hidden
        self.edge = edge
        self.island = island
    }

    // MARK: - Kind

    /// Six shapes plus an unknown quarantine case, so an object of a kind this build never heard of still decodes.
    public enum Kind: Equatable, Sendable {
        case node
        case edge
        case group
        case note
        case text
        case island
        /// Preserved verbatim so re-encoding never invents a different kind (like `JournalEvent.Kind.quarantined`).
        case unknown(raw: String)
    }

    public struct EdgePayload: Codable, Equatable, Sendable {
        public var from: String
        public var to: String
        public var edgeLabel: String?

        public init(from: String, to: String, edgeLabel: String? = nil) {
            self.from = from
            self.to = to
            self.edgeLabel = edgeLabel
        }
    }

    public struct IslandPayload: Codable, Equatable, Sendable {
        public var minimized: Bool
            /// A string, not an enum, so a new embed type decodes without a `CanvasCore` release.
        public var islandType: String
            /// Every element the page held plus its viewport. See `IslandScene`.
        public var scene: IslandScene?
            /// The streamed openui-lang document, for generative-UI islands.
        public var document: IslandDocument?
            /// The explicitly opened local development site.
        public var preview: PreviewDescriptor?
        public var editable: EditableDocument?

            /// A `webview` island's page URL. Cookies and storage live in `CanvasWebDataStore`.
        public var webURL: URL?
            /// Kept on the object so pasted or dropped images survive close/reopen without their original source.
        public var imageData: Data?
        public var imageFilename: String?
        public var pastedText: String?
        public var github: GitHubCard?

        public init(
            minimized: Bool, islandType: String = "excalidraw",
            scene: IslandScene? = nil, document: IslandDocument? = nil,
            preview: PreviewDescriptor? = nil, editable: EditableDocument? = nil,
            webURL: URL? = nil,
            imageData: Data? = nil, imageFilename: String? = nil,
            pastedText: String? = nil,
            github: GitHubCard? = nil
        ) {
            self.github = github
            self.minimized = minimized
            self.islandType = islandType
            self.scene = scene
            self.document = document
            self.preview = preview
            self.editable = editable
            self.webURL = webURL
            self.imageData = imageData
            self.imageFilename = imageFilename
            self.pastedText = pastedText
        }
    }

    // MARK: - Style

    /// Token names (`"model"`, `"good"`), never hex, so the app's palette decides pixels and objects on disk need no migration.
    public struct Style: Codable, Equatable, Sendable {
        public var fill: String?
        public var stroke: String?
        public var text: String?
        /// `"diamond"` draws a decision node; `nil` is a rectangle.
        public var shape: String?
        /// `"unverified"` (`DrawPlanner.unverifiedMarker`): drawn with no source, rendered dashed.
        public var marker: String?
        public var geometry: Geometry?
        /// 0…100, how opaque every element of the object draws. `nil` is fully opaque.
        public var opacity: Int?
        /// `"travel"`: a `move` of this object travels in a straight line to its new place. `nil`: moves land at once.
        public var motion: String?

        public init(fill: String? = nil, stroke: String? = nil, text: String? = nil, shape: String? = nil,
                    marker: String? = nil, geometry: Geometry? = nil, opacity: Int? = nil, motion: String? = nil) {
            self.fill = fill
            self.stroke = stroke
            self.text = text
            self.shape = shape
            self.marker = marker
            self.geometry = geometry
            self.opacity = opacity
            self.motion = motion
        }
    }

    /// App-compiled geometry kept across scene echoes: the model supplies samples, the compiler owns screen coordinates.
    public struct Geometry: Codable, Equatable, Sendable {
        public struct Caption: Codable, Equatable, Sendable {
            public var text: String
            public var x: Double
            public var y: Double
            public init(_ text: String, x: Double, y: Double) { self.text = text; self.x = x; self.y = y }
        }
        public var width: Double
        public var height: Double
        public var paths: [[[Double]]]
        public var captions: [Caption]
        public var dot: Bool
        public init(width: Double, height: Double, paths: [[[Double]]] = [], captions: [Caption] = [], dot: Bool = false) {
            self.width = width; self.height = height; self.paths = paths; self.captions = captions; self.dot = dot
        }
    }

    // MARK: - Author

    public enum Author: String, Codable, Equatable, Sendable {
        case user
        case model
    }

    // MARK: - Codable

    /// `frame` codes flat (`x`, `y`, `width`, `height`), never via `BoardRect`'s nested-array `Codable`.
    private enum CodingKeys: String, CodingKey {
        case id, kind
        case x, y, width, height
        case label, style, revision, author, parentID, hidden
        case from, to, edgeLabel
        case minimized, islandType, scene, document, editable, webURL
        case previewURL, previewTitle, previewProjectPath, previewTaskID, previewViewport, previewRecipe
        case imageData, imageFilename, pastedText, github
    }
}

// MARK: - CanvasObject.Codable

extension CanvasObject: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)

        let x = try c.decode(Double.self, forKey: .x)
        let y = try c.decode(Double.self, forKey: .y)
        let width = try c.decode(Double.self, forKey: .width)
        let height = try c.decode(Double.self, forKey: .height)
        frame = BoardRect(x: x, y: y, width: width, height: height)

        label = try c.decodeIfPresent(String.self, forKey: .label)
        style = try c.decodeIfPresent(Style.self, forKey: .style) ?? Style()
        revision = try c.decode(Int.self, forKey: .revision)
        author = try c.decode(Author.self, forKey: .author)
        parentID = try c.decodeIfPresent(String.self, forKey: .parentID)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false

        // Read whenever present, not gated on `kind`, so an `.unknown` kind keeps its payload.
        if let from = try c.decodeIfPresent(String.self, forKey: .from),
           let to = try c.decodeIfPresent(String.self, forKey: .to) {
            let edgeLabel = try c.decodeIfPresent(String.self, forKey: .edgeLabel)
            edge = EdgePayload(from: from, to: to, edgeLabel: edgeLabel)
        } else {
            edge = nil
        }

        if let minimized = try c.decodeIfPresent(Bool.self, forKey: .minimized) {
            let islandType = try c.decodeIfPresent(String.self, forKey: .islandType) ?? "excalidraw"
            let scene = try c.decodeIfPresent(IslandScene.self, forKey: .scene)
            let document = try c.decodeIfPresent(IslandDocument.self, forKey: .document)
            let preview: PreviewDescriptor?
            if let url = try c.decodeIfPresent(URL.self, forKey: .previewURL) {
                preview = try PreviewDescriptor(
                    url: url,
                    title: try c.decode(String.self, forKey: .previewTitle),
                    projectPath: try c.decodeIfPresent(String.self, forKey: .previewProjectPath),
                    taskID: try c.decodeIfPresent(String.self, forKey: .previewTaskID),
                    viewport: try c.decodeIfPresent(PreviewViewport.self, forKey: .previewViewport) ?? .desktop,
                    recipe: try c.decodeIfPresent(ServeRecipe.self, forKey: .previewRecipe)
                )
            } else {
                preview = nil
            }
            let editable = try c.decodeIfPresent(EditableDocument.self, forKey: .editable)
            let webURL = try c.decodeIfPresent(URL.self, forKey: .webURL)
            island = IslandPayload(
                minimized: minimized, islandType: islandType, scene: scene,
                document: document, preview: preview, editable: editable, webURL: webURL,
                imageData: try c.decodeIfPresent(Data.self, forKey: .imageData),
                imageFilename: try c.decodeIfPresent(String.self, forKey: .imageFilename),
                pastedText: try c.decodeIfPresent(String.self, forKey: .pastedText),
                github: try c.decodeIfPresent(GitHubCard.self, forKey: .github)
            )
        } else {
            island = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)

        try c.encode(frame.origin.x, forKey: .x)
        try c.encode(frame.origin.y, forKey: .y)
        try c.encode(frame.size.width, forKey: .width)
        try c.encode(frame.size.height, forKey: .height)

        try c.encodeIfPresent(label, forKey: .label)
        try c.encode(style, forKey: .style)
        try c.encode(revision, forKey: .revision)
        try c.encode(author, forKey: .author)
        try c.encodeIfPresent(parentID, forKey: .parentID)
        // Written only when true; absence means false.
        if hidden { try c.encode(true, forKey: .hidden) }

        if let edge {
            try c.encode(edge.from, forKey: .from)
            try c.encode(edge.to, forKey: .to)
            try c.encodeIfPresent(edge.edgeLabel, forKey: .edgeLabel)
        }
        if let island {
            try c.encode(island.minimized, forKey: .minimized)
            try c.encode(island.islandType, forKey: .islandType)
            try c.encodeIfPresent(island.scene, forKey: .scene)
            try c.encodeIfPresent(island.document, forKey: .document)
            try c.encodeIfPresent(island.editable, forKey: .editable)
            try c.encodeIfPresent(island.webURL, forKey: .webURL)
            if let preview = island.preview {
                try c.encode(preview.url, forKey: .previewURL)
                try c.encode(preview.title, forKey: .previewTitle)
                try c.encodeIfPresent(preview.projectPath, forKey: .previewProjectPath)
                try c.encodeIfPresent(preview.taskID, forKey: .previewTaskID)
                try c.encode(preview.viewport, forKey: .previewViewport)
                try c.encodeIfPresent(preview.recipe, forKey: .previewRecipe)
            }
            try c.encodeIfPresent(island.imageData, forKey: .imageData)
            try c.encodeIfPresent(island.imageFilename, forKey: .imageFilename)
            try c.encodeIfPresent(island.pastedText, forKey: .pastedText)
            try c.encodeIfPresent(island.github, forKey: .github)
        }
    }
}

// MARK: - CanvasObject.Kind Codable

extension CanvasObject.Kind: Codable {
    /// Every other string decodes to `.unknown(raw:)`, never throws.
    private static let known: [String: CanvasObject.Kind] = [
        "node": .node, "edge": .edge, "group": .group,
        "note": .note, "text": .text, "island": .island,
    ]

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self.known[raw] ?? .unknown(raw: raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .node: try container.encode("node")
        case .edge: try container.encode("edge")
        case .group: try container.encode("group")
        case .note: try container.encode("note")
        case .text: try container.encode("text")
        case .island: try container.encode("island")
        case let .unknown(raw): try container.encode(raw)
        }
    }
}
