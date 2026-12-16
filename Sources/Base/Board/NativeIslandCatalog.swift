import Foundation

/// The registry of island types the canvas can open. An unknown type gets a labeled fallback entry, never a crash.

public enum NativeIslandCatalog {

    public enum Surface: String, Equatable, Sendable {
        /// A page in a `WKWebView`; the entry's `web` descriptor says which.
        case web
        case native
    }

    public struct Entry: Equatable, Sendable {
        public let type: String
        /// Deterministic so a board that loses the create event and re-opens mints the same id and later replays reconcile.
        public let objectID: String
        /// Stamped onto the object's `label` at mint, so a rename sticks.
        public let title: String
        /// Canvas units.
        public let defaultFrame: BoardRect
        /// Canvas units. Not yet enforced: the live clamp is `IslandFrameController`'s global minimum.
        public let minSize: BoardSize
        public let surface: Surface
        public let mintedByDefault: Bool
        public let resizable: Bool
        /// True only for the synthesised entry for an unknown type; renderers key their placeholder off this.
        public let isFallback: Bool
        /// Draw nothing at all, even though the board may still carry one. Callers skip the object before building chrome.
        public let retired: Bool
        /// `nil` for native entries; kept in lockstep by `NativeIslandCatalogTests.descriptors`.
        public let web: WebIslandDescriptor?

        public init(
            type: String,
            objectID: String,
            title: String,
            defaultFrame: BoardRect,
            minSize: BoardSize,
            surface: Surface,
            mintedByDefault: Bool,
            resizable: Bool = true,
            isFallback: Bool = false,
            retired: Bool = false,
            web: WebIslandDescriptor? = nil
        ) {
            self.type = type
            self.objectID = objectID
            self.title = title
            self.defaultFrame = defaultFrame
            self.minSize = minSize
            self.surface = surface
            self.mintedByDefault = mintedByDefault
            self.resizable = resizable
            self.isFallback = isFallback
            self.retired = retired
            self.web = web
        }
    }

    // MARK: - The known types

    /// Id and frame must match boards on disk, or every board opens with a second empty sketch.
    public static let excalidraw = Entry(
        type: "excalidraw",
        objectID: "island-main",
        title: "Sketch",
        defaultFrame: BoardRect(x: 40, y: 40, width: 720, height: 480),
        minSize: BoardSize(width: 240, height: 160),
        surface: .web,
        mintedByDefault: true,
        web: WebIslandDescriptor(
            bundleName: "ExcalidrawIsland", handlerName: "island",
            protocolVersion: 1, persistence: .scene
        )
    )

    public static let activity = Entry(
        type: "activity",
        objectID: "island-activity",
        title: "Activity",
        defaultFrame: BoardRect(x: 780, y: 40, width: 300, height: 220),
        minSize: BoardSize(width: 240, height: 160),
        surface: .native,
        mintedByDefault: true
    )

    /// Retired; kept so journaled boards resolve its title and size, and `retired` draws nothing.
    public static let talk = Entry(
        type: "talk",
        objectID: "island-talk",
        title: "Talk",
        defaultFrame: BoardRect(x: 780, y: 280, width: 180, height: 72),
        minSize: BoardSize(width: 120, height: 44),
        surface: .native,
        mintedByDefault: false,
        retired: true
    )

    /// Not minted at open; exists only while debugging is on (`setDebugIslandVisible(_:)`).
    public static let debug = Entry(
        type: "debug",
        objectID: "island-debug",
        title: "Debug",
        defaultFrame: BoardRect(x: 780, y: 372, width: 360, height: 160),
        minSize: BoardSize(width: 240, height: 160),
        surface: .native,
        mintedByDefault: false
    )

    /// Renders a document the app pushes. Minted on demand with caller ids, several per board; `objectID` is only a fallback.
    public static let openui = Entry(
        type: "openui",
        objectID: "island-openui",
        title: "Answer",
        defaultFrame: BoardRect(x: 40, y: 560, width: 560, height: 420),
        minSize: BoardSize(width: 320, height: 200),
        surface: .web,
        mintedByDefault: false,
        web: WebIslandDescriptor(
            bundleName: "OpenUIIsland", handlerName: "island",
            protocolVersion: 1, persistence: .document
        )
    )

    /// Minted on demand with caller ids, several per board; `objectID` is only a fallback. The document kind is `EditableDocument.kindID`.
    public static let document = Entry(
        type: "document",
        objectID: "island-document",
        title: "Document",
        defaultFrame: BoardRect(x: 640, y: 560, width: 560, height: 480),
        minSize: BoardSize(width: 360, height: 240),
        surface: .web,
        mintedByDefault: false,
        web: WebIslandDescriptor(
            bundleName: "DocumentIsland", handlerName: "island",
            protocolVersion: 1, persistence: .document
        )
    )

    /// In-app browser tab for an external page; logins persist in `CanvasWebDataStore`. The URL is `IslandPayload.webURL`.
    public static let webview = Entry(
        type: "webview",
        objectID: "island-webview",
        title: "Web",
        // Clear of every other default frame (the catalog's no-overlap invariant).
        defaultFrame: BoardRect(x: 1260, y: 560, width: 720, height: 520),
        minSize: BoardSize(width: 320, height: 240),
        surface: .web,
        mintedByDefault: false,
        web: WebIslandDescriptor(
            bundleName: "", handlerName: "island",
            protocolVersion: 1, persistence: .document, source: .externalURL
        )
    )

    /// Native, not the trusted web surface: its WebKit view gets no IslandWebHost bridge. Minted only by explicit registration.
    public static let preview = Entry(
        type: "preview",
        objectID: "island-preview",
        title: "Preview",
        defaultFrame: BoardRect(x: 1160, y: 40, width: 640, height: 480),
        minSize: BoardSize(width: 320, height: 200),
        surface: .native,
        mintedByDefault: false
    )

    /// Bytes live on the journaled object. Only the frame's size is used; the origin keeps the no-overlap invariant.
    public static let image = Entry(
        type: "image",
        objectID: "island-image",
        title: "Image",
        defaultFrame: BoardRect(x: 40, y: 1120, width: 360, height: 270),
        minSize: BoardSize(width: 160, height: 120),
        surface: .native,
        mintedByDefault: false
    )

    /// The text rides on `IslandPayload.pastedText`.
    public static let pastedText = Entry(
        type: "pasted-text",
        objectID: "island-pasted-text",
        title: "Pasted text",
        defaultFrame: BoardRect(x: 440, y: 1120, width: 420, height: 320),
        minSize: BoardSize(width: 200, height: 120),
        surface: .native,
        mintedByDefault: false
    )

    /// A pasted GitHub PR, issue or repo, read with the GitHub CLI (`IslandPayload.github`).
    public static let github = Entry(
        type: "github",
        objectID: "island-github",
        title: "GitHub",
        defaultFrame: BoardRect(x: 900, y: 1120, width: 460, height: 360),
        minSize: BoardSize(width: 260, height: 160),
        surface: .native,
        mintedByDefault: false
    )

    /// The guide tour's closing island: demo video plus `FirstBoardPicker`. Minted once per tour board.
    public static let guideFirstBoard = Entry(
        type: "guide-first-board",
        objectID: "guide-first-board",
        title: "Watch the demo and/or start your first board",
        defaultFrame: BoardRect(x: 1400, y: 1120, width: 660, height: 900),
        minSize: BoardSize(width: 420, height: 360),
        surface: .native,
        mintedByDefault: false
    )

    /// `talk` stays listed so `entry(for:)` still resolves it.
    public static let entries: [Entry] = [excalidraw, activity, talk, debug, openui, document, webview, preview, image, pastedText, github,
                                           guideFirstBoard]

    public static var defaultMinted: [Entry] { entries.filter(\.mintedByDefault) }

    // MARK: - Lookup

    /// Never `nil`: an unknown type gets a fallback marked `isFallback`.
    public static func entry(for type: String) -> Entry {
        entries.first { $0.type == type } ?? fallback(for: type)
    }

    /// Same footprint as `activity`: big enough to read why the content cannot be drawn.
    static func fallback(for type: String) -> Entry {
        Entry(
            type: type,
            // Never minted; exists only to keep `Entry` total.
            objectID: "island-unknown",
            title: type.isEmpty ? "Unknown island" : "Unknown island: \(type)",
            defaultFrame: BoardRect(x: 780, y: 40, width: 300, height: 220),
            minSize: BoardSize(width: 240, height: 160),
            surface: .native,
            mintedByDefault: false,
            isFallback: true
        )
    }
}

// MARK: - WebIslandDescriptor

/// Everything a web island's WebKit host needs per kind (not per object).
public struct WebIslandDescriptor: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// A page in the app bundle loaded over `file://`; uses WebKit's default data store.
        case bundle
        /// A live external page; the URL is on `IslandPayload.webURL`. Uses the persistent store (`CanvasWebDataStore`).
        case externalURL
    }

        /// Bundle directory holding `index.html`. Unused for `.externalURL`.
    public let bundleName: String
    public let handlerName: String
    public let protocolVersion: Int

    public enum Persistence: Equatable, Sendable {
        /// The page owns a scene journaled element by element; change batches become canvas objects.
        case scene
        /// The host pushes a document; nothing is lifted, messages go to the inbound handler.
        case document
    }

    public let persistence: Persistence

    public let source: Source

    public init(
        bundleName: String, handlerName: String, protocolVersion: Int,
        persistence: Persistence, source: Source = .bundle
    ) {
        self.bundleName = bundleName
        self.handlerName = handlerName
        self.protocolVersion = protocolVersion
        self.persistence = persistence
        self.source = source
    }
}
