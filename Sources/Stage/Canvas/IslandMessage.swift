import Foundation
import Base

// Every JSON envelope across the WKWebView bridge. An unrecognised `type` decodes to `.unknown`, so
// a newer page cannot take down the bridge.

// MARK: - IslandElement

/// Deliberately minimal decode; unknown keys are silently ignored, which is load-bearing (see tests).
public struct IslandElement: Codable, Equatable, Sendable {
    public var id: String
    public var type: String
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var text: String?
    /// Narrowed to strings: every value this app writes is a string.
    public var customData: [String: String]?
    public var startBindingElementID: String?
    public var endBindingElementID: String?
    public var containerId: String?
    /// Excalidraw keeps deleted elements with `isDeleted: true`; without it an erased shape comes back on remount.
    public var isDeleted: Bool
    /// Read so a recolour by the person is seen. `nil` when the page did not send it.
    public var strokeColor: String?
    public var backgroundColor: String?
    /// `[x, y]` relative to `x`/`y`.
    public var points: [[Double]]?

    public init(
        id: String,
        type: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        text: String? = nil,
        customData: [String: String]? = nil,
        startBindingElementID: String? = nil,
        endBindingElementID: String? = nil,
        containerId: String? = nil,
        isDeleted: Bool = false,
        strokeColor: String? = nil,
        backgroundColor: String? = nil,
        points: [[Double]]? = nil
    ) {
        self.points = points
        self.id = id
        self.type = type
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.text = text
        self.customData = customData
        self.startBindingElementID = startBindingElementID
        self.endBindingElementID = endBindingElementID
        self.containerId = containerId
        self.isDeleted = isDeleted
        self.strokeColor = strokeColor
        self.backgroundColor = backgroundColor
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, x, y, width, height, text, customData, containerId
        case startBinding, endBinding, isDeleted
        case strokeColor, backgroundColor, points
    }

    private struct PointBinding: Codable {
        var elementId: String
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        type = try container.decode(String.self, forKey: .type)
        x = try container.decode(Double.self, forKey: .x)
        y = try container.decode(Double.self, forKey: .y)
        width = try container.decode(Double.self, forKey: .width)
        height = try container.decode(Double.self, forKey: .height)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        customData = try container.decodeIfPresent([String: String].self, forKey: .customData)
        containerId = try container.decodeIfPresent(String.self, forKey: .containerId)
        isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        strokeColor = try container.decodeIfPresent(String.self, forKey: .strokeColor)
        backgroundColor = try container.decodeIfPresent(String.self, forKey: .backgroundColor)
        points = try? container.decodeIfPresent([[Double]].self, forKey: .points)
        startBindingElementID = try container
            .decodeIfPresent(PointBinding.self, forKey: .startBinding)?.elementId
        endBindingElementID = try container
            .decodeIfPresent(PointBinding.self, forKey: .endBinding)?.elementId
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(type, forKey: .type)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(customData, forKey: .customData)
        try container.encodeIfPresent(containerId, forKey: .containerId)
        if isDeleted { try container.encode(true, forKey: .isDeleted) }
        try container.encodeIfPresent(strokeColor, forKey: .strokeColor)
        try container.encodeIfPresent(backgroundColor, forKey: .backgroundColor)
        try container.encodeIfPresent(points, forKey: .points)
        if let startBindingElementID {
            try container.encode(PointBinding(elementId: startBindingElementID), forKey: .startBinding)
        }
        if let endBindingElementID {
            try container.encode(PointBinding(elementId: endBindingElementID), forKey: .endBinding)
        }
    }
}

// MARK: - Document page payloads

/// Field names are the page's wire contract.
public struct DocumentLoad: Codable, Equatable, Sendable {
    public struct Focus: Codable, Equatable, Sendable {
        public var active: Bool
        public var blockID: String?

        public init(active: Bool, blockID: String?) {
            self.active = active
            self.blockID = blockID
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(active, forKey: .active)
            try container.encode(blockID, forKey: .blockID)
        }
    }

    public struct Action: Codable, Equatable, Sendable {
        public var id: String
        public var label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public var docID: String
    public var kindID: String
    public var title: String
    public var version: Int
    public var blocks: [EditableBlock]
    public var marked: [String]
    public var strip: String?
    public var focus: Focus
    public var status: String?
    public var actions: [Action]
    public var assets: [String: String]

    public init(
        docID: String, kindID: String, title: String, version: Int, blocks: [EditableBlock],
        marked: [String] = [], strip: String? = nil, focus: Focus = Focus(active: false, blockID: nil),
        status: String? = nil, actions: [Action] = [], assets: [String: String] = [:]
    ) {
        self.docID = docID
        self.kindID = kindID
        self.title = title
        self.version = version
        self.blocks = blocks
        self.marked = marked
        self.strip = strip
        self.focus = focus
        self.status = status
        self.actions = actions
        self.assets = assets
    }
}

public struct DocumentAsset: Codable, Equatable, Sendable {
    public var path: String
    public var dataURL: String

    public init(path: String, dataURL: String) {
        self.path = path
        self.dataURL = dataURL
    }
}

// MARK: - IslandOutbound

/// Every case encodes to `{ v: 1, type: "...", ...fields }`.
public enum IslandOutbound: Equatable, Sendable {
    /// `elementsJSON` is carried, not re-parsed. `appState` is the stored viewport; `nil` leaves it
    /// alone.
    case updateScene(elementsJSON: String, appState: IslandScene.AppState?)
    /// `requestID` round-trips into `IslandInbound.snapshot`.
    case exportSnapshot(requestID: String)
    case setTheme(dark: Bool)
    /// `text` is an OpenUI program; `streaming` lets the page render a partial document without a syntax error.
    case setDocument(text: String, streaming: Bool)
    /// `statementID`/`index` are the wire names the page's `cm-loop-setframe` event reads.
    case setFrame(statementID: String, index: Int)
    /// Holds the loop on its current frame while the host says that frame's line.
    case holdLoop(statementID: String)
    case revealAnchor(id: String)
    case setExampleExperiment(configJSON: String?)
    case setScenarioValues(states: [IslandDocument.ScenarioState])
    /// Marks one pseudocode line during a walk step; `nil` clears. Line 1 is the first.
    case codeLine(Int?)
    /// Must never go out before the `setDocument` it follows. `keep`: the glow holds until
    /// `clearShow`. `label`: at most 40 characters.
    case show(blockID: String, emphasis: Emphasis, keep: Bool = false, label: String? = nil)
    case showMany(blockIDs: [String], emphasis: Emphasis, keep: Bool = false, label: String? = nil)
    /// The page drops it when the Loop is not on `mark.frame`, and clears it on any `setFrame` for that Loop.
    case markFrame(FrameMark)
    /// `nil` removes every Loop's marks on the island.
    case clearFrameMarks(statementID: String?)
    /// A timed highlight that scrolls only when the element is not wholly on screen.
    case showInPlace(blockID: String)
    case clearShow
    /// `text` nil, or not found by the page, tints the whole block.
    case readAlong(blockID: String, text: String?)
    case clearReadAlong
    case readAlongElement(id: String)
    /// `hold` true fits `blockIDs` once and keeps later shows from scrolling or zooming; false lets the camera go.
    case walkCamera(hold: Bool, blockIDs: [String])
    /// The page posts the press back as an `action` "decision" with `{ id, choice }`. `typed`
    /// allows an answer in the person's own words; `multiSelect` several options.
    case decision(id: String, question: String, options: [String], typed: Bool = false, multiSelect: Bool = false)
    case closeDecision(id: String)
    /// Down when positive. Sent many times a second, so never queued for a page that is not ready.
    case scrollBy(dy: Double)

    // Document page: each case is delivered as `window.islandAPI.<type>?.(<the whole encoded message>)`.

    case loadDocument(DocumentLoad)
    /// `byModel` goes out as `by: "model" | "person"`; `asset` encodes as `null` when absent.
    case applyBlock(version: Int, block: EditableBlock, insertAfter: String?, byModel: Bool, mark: Bool,
                    asset: DocumentAsset? = nil)
    case removeBlock(version: Int, blockID: String)
    case setVersion(Int)
    case insertPending(pendingID: String, blockID: String, text: String, atCaret: Bool)
    case settlePending(pendingID: String, text: String?)
    case setStrip(String?)
    case setFocus(active: Bool, blockID: String?)
    case setStatus(String?)
    case setActions([DocumentLoad.Action])
    case commitDocumentAction(String)
    case imageFailed(text: String, afterBlockID: String?)
    case clearMarks

    /// A sibling factory, since Swift has no default associated values.
    public static func updateScene(elementsJSON: String) -> IslandOutbound {
        .updateScene(elementsJSON: elementsJSON, appState: nil)
    }

    private enum MessageType: String {
        case updateScene, exportSnapshot, setTheme, setDocument, setFrame, holdLoop, revealAnchor, setScenarioValues, show, clearShow
        case codeLine, walkCamera, markFrame, clearFrameMarks
        case decision, closeDecision, scrollBy
        case readAlong, clearReadAlong
        case loadDocument, applyBlock, removeBlock, setVersion, insertPending, settlePending
        case setStrip, setFocus, setStatus, setActions, clearMarks, commitDocumentAction, imageFailed, setExampleExperiment
    }

    private enum CodingKeys: String, CodingKey {
        case v, type, elementsJSON, requestID, dark, appState
        case text, streaming, statementID, index, states, blockID, blockIDs, emphasis, keep, stayIfVisible
        case id, question, options, typed, multiSelect
        case dy, line, hold
        case docID, kindID, title, version, blocks, marked, strip, focus, status, actions, assets
        case kind, markdown, insertAfter, by, mark, asset, pendingID, at, active
        case frame, nodes, edges, readouts, carries, style, label, lifetime, adds, configJSON
    }

    public var documentPageFunction: String? {
        switch self {
        case .setExampleExperiment: MessageType.setExampleExperiment.rawValue
        case .loadDocument: MessageType.loadDocument.rawValue
        case .applyBlock: MessageType.applyBlock.rawValue
        case .removeBlock: MessageType.removeBlock.rawValue
        case .setVersion: MessageType.setVersion.rawValue
        case .insertPending: MessageType.insertPending.rawValue
        case .settlePending: MessageType.settlePending.rawValue
        case .setStrip: MessageType.setStrip.rawValue
        case .setFocus: MessageType.setFocus.rawValue
        case .setStatus: MessageType.setStatus.rawValue
        case .setActions: MessageType.setActions.rawValue
        case .commitDocumentAction: MessageType.commitDocumentAction.rawValue
        case .imageFailed: MessageType.imageFailed.rawValue
        case .clearMarks: MessageType.clearMarks.rawValue
        default: nil
        }
    }
}

extension IslandOutbound: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .type)
        guard let type = MessageType(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unrecognized IslandOutbound type \(raw)"
            )
        }
        switch type {
        case .updateScene:
            self = .updateScene(
                elementsJSON: try container.decode(String.self, forKey: .elementsJSON),
                appState: try container.decodeIfPresent(IslandScene.AppState.self, forKey: .appState)
            )
        case .exportSnapshot:
            self = .exportSnapshot(requestID: try container.decode(String.self, forKey: .requestID))
        case .setTheme:
            self = .setTheme(dark: try container.decode(Bool.self, forKey: .dark))
        case .setDocument:
            self = .setDocument(
                text: try container.decode(String.self, forKey: .text),
                streaming: try container.decode(Bool.self, forKey: .streaming)
            )
        case .setFrame:
            self = .setFrame(
                statementID: try container.decode(String.self, forKey: .statementID),
                index: try container.decode(Int.self, forKey: .index)
            )
        case .holdLoop:
            self = .holdLoop(statementID: try container.decode(String.self, forKey: .statementID))
        case .revealAnchor:
            self = .revealAnchor(id: try container.decode(String.self, forKey: .statementID))
        case .setExampleExperiment:
            self = .setExampleExperiment(configJSON: try container.decodeIfPresent(String.self, forKey: .configJSON))
        case .setScenarioValues:
            self = .setScenarioValues(states: try container.decode([IslandDocument.ScenarioState].self, forKey: .states))
        case .show:
            let emphasis = try container.decode(Emphasis.self, forKey: .emphasis)
            let keep = try container.decodeIfPresent(Bool.self, forKey: .keep) ?? false
            let label = try container.decodeIfPresent(String.self, forKey: .label)
            if let blockIDs = try container.decodeIfPresent([String].self, forKey: .blockIDs) {
                self = .showMany(blockIDs: blockIDs, emphasis: emphasis, keep: keep, label: label)
            } else if try container.decodeIfPresent(Bool.self, forKey: .stayIfVisible) == true {
                let blockID = try container.decode(String.self, forKey: .blockID)
                self = keep ? .readAlongElement(id: blockID) : .showInPlace(blockID: blockID)
            } else {
                self = .show(blockID: try container.decode(String.self, forKey: .blockID), emphasis: emphasis,
                             keep: keep, label: label)
            }
        case .markFrame:
            self = .markFrame(FrameMark(
                statementID: try container.decode(String.self, forKey: .statementID),
                frame: try container.decode(Int.self, forKey: .frame),
                nodes: try container.decodeIfPresent([String].self, forKey: .nodes) ?? [],
                edges: try container.decodeIfPresent([String].self, forKey: .edges) ?? [],
                readouts: try container.decodeIfPresent([String].self, forKey: .readouts) ?? [],
                carries: try container.decodeIfPresent(Bool.self, forKey: .carries) ?? false,
                style: try container.decodeIfPresent(String.self, forKey: .style) ?? "answer",
                label: try container.decodeIfPresent(String.self, forKey: .label),
                lifetime: try container.decodeIfPresent(FrameMark.Lifetime.self, forKey: .lifetime) ?? .untilNextReply,
                adds: try container.decodeIfPresent(Bool.self, forKey: .adds) ?? false))
        case .clearFrameMarks:
            self = .clearFrameMarks(statementID: try container.decodeIfPresent(String.self, forKey: .statementID))
        case .clearShow:
            self = .clearShow
        case .readAlong:
            self = .readAlong(blockID: try container.decode(String.self, forKey: .blockID),
                              text: try container.decodeIfPresent(String.self, forKey: .text))
        case .clearReadAlong:
            self = .clearReadAlong
        case .codeLine:
            self = .codeLine(try container.decodeIfPresent(Int.self, forKey: .line))
        case .walkCamera:
            self = .walkCamera(hold: try container.decode(Bool.self, forKey: .hold),
                               blockIDs: try container.decodeIfPresent([String].self, forKey: .blockIDs) ?? [])
        case .decision:
            self = .decision(id: try container.decode(String.self, forKey: .id),
                             question: try container.decode(String.self, forKey: .question),
                             options: try container.decode([String].self, forKey: .options),
                             typed: try container.decodeIfPresent(Bool.self, forKey: .typed) ?? false,
                             multiSelect: try container.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false)
        case .closeDecision:
            self = .closeDecision(id: try container.decode(String.self, forKey: .id))
        case .scrollBy:
            self = .scrollBy(dy: try container.decode(Double.self, forKey: .dy))
        case .loadDocument:
            self = .loadDocument(try DocumentLoad(from: decoder))
        case .applyBlock:
            let block = EditableBlock(id: try container.decode(String.self, forKey: .blockID),
                                      kind: try container.decode(EditableBlock.Kind.self, forKey: .kind),
                                      markdown: try container.decode(String.self, forKey: .markdown))
            self = .applyBlock(version: try container.decode(Int.self, forKey: .version), block: block,
                               insertAfter: try container.decodeIfPresent(String.self, forKey: .insertAfter),
                               byModel: try container.decode(String.self, forKey: .by) == "model",
                               mark: try container.decode(Bool.self, forKey: .mark),
                               asset: try container.decodeIfPresent(DocumentAsset.self, forKey: .asset))
        case .removeBlock:
            self = .removeBlock(version: try container.decode(Int.self, forKey: .version),
                                blockID: try container.decode(String.self, forKey: .blockID))
        case .setVersion:
            self = .setVersion(try container.decode(Int.self, forKey: .version))
        case .insertPending:
            self = .insertPending(pendingID: try container.decode(String.self, forKey: .pendingID),
                                  blockID: try container.decode(String.self, forKey: .blockID),
                                  text: try container.decode(String.self, forKey: .text),
                                  atCaret: try container.decode(String.self, forKey: .at) == "caret")
        case .settlePending:
            self = .settlePending(pendingID: try container.decode(String.self, forKey: .pendingID),
                                  text: try container.decodeIfPresent(String.self, forKey: .text))
        case .setStrip:
            self = .setStrip(try container.decodeIfPresent(String.self, forKey: .text))
        case .setFocus:
            self = .setFocus(active: try container.decode(Bool.self, forKey: .active),
                             blockID: try container.decodeIfPresent(String.self, forKey: .blockID))
        case .setStatus:
            self = .setStatus(try container.decodeIfPresent(String.self, forKey: .text))
        case .setActions:
            self = .setActions(try container.decode([DocumentLoad.Action].self, forKey: .actions))
        case .commitDocumentAction:
            self = .commitDocumentAction(try container.decode(String.self, forKey: .text))
        case .imageFailed:
            self = .imageFailed(text: try container.decode(String.self, forKey: .text),
                                afterBlockID: try container.decodeIfPresent(String.self, forKey: .blockID))
        case .clearMarks:
            self = .clearMarks
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .v)
        switch self {
        case .updateScene(let elementsJSON, let appState):
            try container.encode(MessageType.updateScene.rawValue, forKey: .type)
            try container.encode(elementsJSON, forKey: .elementsJSON)
            try container.encodeIfPresent(appState, forKey: .appState)
        case .exportSnapshot(let requestID):
            try container.encode(MessageType.exportSnapshot.rawValue, forKey: .type)
            try container.encode(requestID, forKey: .requestID)
        case .setTheme(let dark):
            try container.encode(MessageType.setTheme.rawValue, forKey: .type)
            try container.encode(dark, forKey: .dark)
        case .setDocument(let text, let streaming):
            try container.encode(MessageType.setDocument.rawValue, forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encode(streaming, forKey: .streaming)
        case .setFrame(let statementID, let index):
            try container.encode(MessageType.setFrame.rawValue, forKey: .type)
            try container.encode(statementID, forKey: .statementID)
            try container.encode(index, forKey: .index)
        case .holdLoop(let statementID):
            try container.encode(MessageType.holdLoop.rawValue, forKey: .type)
            try container.encode(statementID, forKey: .statementID)
        case .revealAnchor(let id):
            try container.encode(MessageType.revealAnchor.rawValue, forKey: .type)
            try container.encode(id, forKey: .statementID)
        case .setExampleExperiment(let configJSON):
            try container.encode(MessageType.setExampleExperiment.rawValue, forKey: .type)
            try container.encode(configJSON, forKey: .configJSON)
        case .setScenarioValues(let states):
            try container.encode(MessageType.setScenarioValues.rawValue, forKey: .type)
            try container.encode(states, forKey: .states)
        case .show(let blockID, let emphasis, let keep, let label):
            try container.encode(MessageType.show.rawValue, forKey: .type)
            try container.encode(blockID, forKey: .blockID)
            try container.encode(emphasis, forKey: .emphasis)
            if keep { try container.encode(true, forKey: .keep) }
            try container.encodeIfPresent(label, forKey: .label)
        case .showMany(let blockIDs, let emphasis, let keep, let label):
            try container.encode(MessageType.show.rawValue, forKey: .type)
            try container.encode(blockIDs, forKey: .blockIDs)
            try container.encode(emphasis, forKey: .emphasis)
            if keep { try container.encode(true, forKey: .keep) }
            try container.encodeIfPresent(label, forKey: .label)
        case .markFrame(let mark):
            try container.encode(MessageType.markFrame.rawValue, forKey: .type)
            try container.encode(mark.statementID, forKey: .statementID)
            try container.encode(mark.frame, forKey: .frame)
            try container.encode(mark.nodes, forKey: .nodes)
            try container.encode(mark.edges, forKey: .edges)
            try container.encode(mark.readouts, forKey: .readouts)
            try container.encode(mark.carries, forKey: .carries)
            try container.encode(mark.style, forKey: .style)
            if let label = mark.label { try container.encode(label, forKey: .label) } else {
                try container.encodeNil(forKey: .label)
            }
            try container.encode(mark.lifetime, forKey: .lifetime)
            try container.encode(mark.adds, forKey: .adds)
        case .clearFrameMarks(let statementID):
            try container.encode(MessageType.clearFrameMarks.rawValue, forKey: .type)
            if let statementID { try container.encode(statementID, forKey: .statementID) } else {
                try container.encodeNil(forKey: .statementID)
            }
        case .showInPlace(let blockID):
            try container.encode(MessageType.show.rawValue, forKey: .type)
            try container.encode(blockID, forKey: .blockID)
            try container.encode(Emphasis.highlight, forKey: .emphasis)
            try container.encode(true, forKey: .stayIfVisible)
        case .clearShow:
            try container.encode(MessageType.clearShow.rawValue, forKey: .type)
        case .readAlong(let blockID, let text):
            try container.encode(MessageType.readAlong.rawValue, forKey: .type)
            try container.encode(blockID, forKey: .blockID)
            try container.encodeIfPresent(text, forKey: .text)
        case .clearReadAlong:
            try container.encode(MessageType.clearReadAlong.rawValue, forKey: .type)
        case .readAlongElement(let id):
            try container.encode(MessageType.show.rawValue, forKey: .type)
            try container.encode(id, forKey: .blockID)
            try container.encode(Emphasis.highlight, forKey: .emphasis)
            try container.encode(true, forKey: .keep)
            try container.encode(true, forKey: .stayIfVisible)
        case .walkCamera(let hold, let blockIDs):
            try container.encode(MessageType.walkCamera.rawValue, forKey: .type)
            try container.encode(hold, forKey: .hold)
            try container.encode(blockIDs, forKey: .blockIDs)
        case .codeLine(let line):
            try container.encode(MessageType.codeLine.rawValue, forKey: .type)
            try container.encode(line, forKey: .line)
        case .decision(let id, let question, let options, let typed, let multiSelect):
            try container.encode(MessageType.decision.rawValue, forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(question, forKey: .question)
            try container.encode(options, forKey: .options)
            try container.encode(typed, forKey: .typed)
            try container.encode(multiSelect, forKey: .multiSelect)
        case .closeDecision(let id):
            try container.encode(MessageType.closeDecision.rawValue, forKey: .type)
            try container.encode(id, forKey: .id)
        case .scrollBy(let dy):
            try container.encode(MessageType.scrollBy.rawValue, forKey: .type)
            try container.encode(dy, forKey: .dy)
        // Optional fields are written as `null`, never left out: the page's contract spells them `string | null`.
        case .loadDocument(let load):
            try container.encode(MessageType.loadDocument.rawValue, forKey: .type)
            try container.encode(load.docID, forKey: .docID)
            try container.encode(load.kindID, forKey: .kindID)
            try container.encode(load.title, forKey: .title)
            try container.encode(load.version, forKey: .version)
            try container.encode(load.blocks, forKey: .blocks)
            try container.encode(load.marked, forKey: .marked)
            try container.encode(load.strip, forKey: .strip)
            try container.encode(load.focus, forKey: .focus)
            try container.encode(load.status, forKey: .status)
            try container.encode(load.actions, forKey: .actions)
            try container.encode(load.assets, forKey: .assets)
        case .applyBlock(let version, let block, let insertAfter, let byModel, let mark, let asset):
            try container.encode(MessageType.applyBlock.rawValue, forKey: .type)
            try container.encode(version, forKey: .version)
            try container.encode(block.id, forKey: .blockID)
            try container.encode(block.kind, forKey: .kind)
            try container.encode(block.markdown, forKey: .markdown)
            try container.encode(insertAfter, forKey: .insertAfter)
            try container.encode(byModel ? "model" : "person", forKey: .by)
            try container.encode(mark, forKey: .mark)
            try container.encode(asset, forKey: .asset)
        case .removeBlock(let version, let blockID):
            try container.encode(MessageType.removeBlock.rawValue, forKey: .type)
            try container.encode(version, forKey: .version)
            try container.encode(blockID, forKey: .blockID)
        case .setVersion(let version):
            try container.encode(MessageType.setVersion.rawValue, forKey: .type)
            try container.encode(version, forKey: .version)
        case .insertPending(let pendingID, let blockID, let text, let atCaret):
            try container.encode(MessageType.insertPending.rawValue, forKey: .type)
            try container.encode(pendingID, forKey: .pendingID)
            try container.encode(blockID, forKey: .blockID)
            try container.encode(text, forKey: .text)
            try container.encode(atCaret ? "caret" : "end", forKey: .at)
        case .settlePending(let pendingID, let text):
            try container.encode(MessageType.settlePending.rawValue, forKey: .type)
            try container.encode(pendingID, forKey: .pendingID)
            try container.encode(text, forKey: .text)
        case .setStrip(let text):
            try container.encode(MessageType.setStrip.rawValue, forKey: .type)
            try container.encode(text, forKey: .text)
        case .setFocus(let active, let blockID):
            try container.encode(MessageType.setFocus.rawValue, forKey: .type)
            try container.encode(active, forKey: .active)
            try container.encode(blockID, forKey: .blockID)
        case .setStatus(let text):
            try container.encode(MessageType.setStatus.rawValue, forKey: .type)
            try container.encode(text, forKey: .text)
        case .setActions(let actions):
            try container.encode(MessageType.setActions.rawValue, forKey: .type)
            try container.encode(actions, forKey: .actions)
        case .commitDocumentAction(let action):
            try container.encode(MessageType.commitDocumentAction.rawValue, forKey: .type)
            try container.encode(action, forKey: .text)
        case .imageFailed(let text, let afterBlockID):
            try container.encode(MessageType.imageFailed.rawValue, forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(afterBlockID, forKey: .blockID)
        case .clearMarks:
            try container.encode(MessageType.clearMarks.rawValue, forKey: .type)
        }
    }
}

// MARK: - IslandChangeBatch

public struct IslandChangeBatch: Equatable, Sendable {
    public var elements: [IslandElement]
    public var appStateVersion: Int?
    public var appState: IslandScene.AppState?
    public var elementsJSON: String?

    public init(
        elements: [IslandElement],
        appStateVersion: Int? = nil,
        appState: IslandScene.AppState? = nil,
        elementsJSON: String? = nil
    ) {
        self.elements = elements
        self.appStateVersion = appStateVersion
        self.appState = appState
        self.elementsJSON = elementsJSON
    }
}

// MARK: - IslandInbound

/// Matches `main.jsx`'s `postToHost` exactly, with no `v` tag.
public enum IslandInbound: Equatable, Sendable {
    /// `elementsJSON` is captured verbatim because the `[IslandElement]` decode is lossy.
    /// Persistence needs the bytes; the lift needs the types.
    case change(
        elements: [IslandElement],
        appStateVersion: Int?,
        appState: IslandScene.AppState?,
        elementsJSON: String?
    )
    /// Optional: the page does not thread the request id back yet.
    case snapshot(requestID: String?, dataURL: String)
    /// The page's free-text diagnostic of what it just applied.
    case debug(text: String)
    /// `paramsJSON` is carried verbatim, never re-parsed.
    case action(actionType: String, paramsJSON: String, message: String)
    case documentError(errors: [String])
    /// Both nil when the selection has collapsed. `text` is capped by the page at 500 characters.
    case selection(blockID: String?, text: String?)
    /// `ids` are render-stamped `customData.id`s; `elementIDs` are Excalidraw ids of every selected
    /// element, so an unlifted hand drawing can still be read.
    case sketchSelection(ids: [String], elementIDs: [String] = [])
    case scenarioChanged(statementID: String, schemaKey: String, values: [String: Double], documentText: String)
    /// CSS px. `figureWidth` is 0 when no figure wraps.
    case contentSize(width: Double, height: Double, contentHeight: Double, figureWidth: Double)

    /// Raw values are the page's `SAVE_REASONS`.
    public enum DocSaveReason: String, Codable, Sendable {
        case typing, structure, undo, settled, image
    }

    // Document page (`web/document-island`).

    /// `base` is the version the page last loaded, applied or was told by `setVersion`.
    case docSaved(base: Int, blocks: [EditableBlock], changed: [String], reason: DocSaveReason, pendingID: String?)
    /// The page's empty string decodes to `nil`.
    case docCaret(blockID: String?, selectedText: String?)
    case docUndoBlock(blockID: String)
    case docAction(String)
    case docEscape
    case docTyping(blockID: String)
    case docImage(afterBlockID: String?, filename: String, mediaType: String, base64: String)
    /// `raw` is the message re-serialized as JSON, not the original bytes, but it keeps every key and value.
    case unknown(type: String, raw: Data)

    public static func change(elements: [IslandElement], appStateVersion: Int?) -> IslandInbound {
        .change(elements: elements, appStateVersion: appStateVersion, appState: nil, elementsJSON: nil)
    }

    private enum MessageType: String {
        case change, snapshot, debug, action, documentError, selection, scenarioChanged, contentSize
        case docSaved, docCaret, docUndoBlock, docAction, docEscape, docTyping, docImage
    }

    private enum CodingKeys: String, CodingKey {
        case type, elements, appStateVersion, requestID, dataURL, appState, text
        // The page spells it `params`; the Swift case keeps it as a JSON string.
        case actionType, params, message, errors
        // Only the sketch sends `ids`; only a document island sends `blockID`.
        case blockID, ids, elementIds, statementID, schemaKey, values, documentText
        // `docAction` spells its button id `action`.
        case action, base, blocks, changed, reason, pendingID, selectedText, afterBlockID, filename, mediaType, base64
        case width, height, contentHeight, figureWidth
    }
}

extension IslandInbound: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .type)
        switch MessageType(rawValue: raw) {
        case .change:
            let elements = try container.decode([IslandElement].self, forKey: .elements)
            let appStateVersion = try container.decodeIfPresent(Int.self, forKey: .appStateVersion)
            // Tolerant on purpose; see `IslandScene.AppState.Wire`.
            let appState = try container
                .decodeIfPresent(IslandScene.AppState.Wire.self, forKey: .appState)?.appState
            // Read again as untyped JSON: the lossless copy persistence stores.
            let raw = try container.decode([JSONValue].self, forKey: .elements)
            let elementsJSON = (try? JSONSerialization.data(
                withJSONObject: raw.map(\.jsonObject), options: [.sortedKeys]
            )).flatMap { String(data: $0, encoding: .utf8) }
            self = .change(
                elements: elements, appStateVersion: appStateVersion,
                appState: appState, elementsJSON: elementsJSON
            )
        case .snapshot:
            let requestID = try container.decodeIfPresent(String.self, forKey: .requestID)
            let dataURL = try container.decode(String.self, forKey: .dataURL)
            self = .snapshot(requestID: requestID, dataURL: dataURL)
        case .debug:
            self = .debug(text: try container.decode(String.self, forKey: .text))
        case .action:
            self = .action(
                actionType: try container.decode(String.self, forKey: .actionType),
                paramsJSON: try container.decode(String.self, forKey: .params),
                message: try container.decode(String.self, forKey: .message)
            )
        case .documentError:
            self = .documentError(errors: try container.decode([String].self, forKey: .errors))
        case .selection:
            // The sketch always sends `ids`, so its presence decides.
            if container.contains(.ids) {
                self = .sketchSelection(
                    ids: try container.decode([String].self, forKey: .ids),
                    elementIDs: try container.decodeIfPresent([String].self, forKey: .elementIds) ?? [])
            } else {
                self = .selection(
                    blockID: try container.decodeIfPresent(String.self, forKey: .blockID),
                    text: try container.decodeIfPresent(String.self, forKey: .text)
                )
            }
        case .scenarioChanged:
            self = .scenarioChanged(statementID: try container.decode(String.self, forKey: .statementID),
                                    schemaKey: try container.decode(String.self, forKey: .schemaKey),
                                    values: try container.decode([String: Double].self, forKey: .values),
                                    documentText: try container.decode(String.self, forKey: .documentText))
        case .contentSize:
            self = .contentSize(width: try container.decode(Double.self, forKey: .width),
                                height: try container.decode(Double.self, forKey: .height),
                                contentHeight: try container.decode(Double.self, forKey: .contentHeight),
                                figureWidth: try container.decodeIfPresent(Double.self, forKey: .figureWidth) ?? 0)
        case .docSaved:
            self = .docSaved(base: try container.decode(Int.self, forKey: .base),
                             blocks: try container.decode([EditableBlock].self, forKey: .blocks),
                             changed: try container.decode([String].self, forKey: .changed),
                             reason: try container.decode(DocSaveReason.self, forKey: .reason),
                             pendingID: try container.decodeIfPresent(String.self, forKey: .pendingID))
        case .docCaret:
            let selected = try container.decodeIfPresent(String.self, forKey: .selectedText)
            self = .docCaret(blockID: try container.decodeIfPresent(String.self, forKey: .blockID),
                             selectedText: selected?.isEmpty == true ? nil : selected)
        case .docUndoBlock:
            self = .docUndoBlock(blockID: try container.decode(String.self, forKey: .blockID))
        case .docAction:
            self = .docAction(try container.decode(String.self, forKey: .action))
        case .docEscape:
            self = .docEscape
        case .docTyping:
            self = .docTyping(blockID: try container.decode(String.self, forKey: .blockID))
        case .docImage:
            self = .docImage(afterBlockID: try container.decodeIfPresent(String.self, forKey: .afterBlockID),
                             filename: try container.decode(String.self, forKey: .filename),
                             mediaType: try container.decode(String.self, forKey: .mediaType),
                             base64: try container.decode(String.self, forKey: .base64))
        case nil:
            let value = try JSONValue(from: decoder)
            let data = try JSONSerialization.data(withJSONObject: value.jsonObject, options: [.sortedKeys])
            self = .unknown(type: raw, raw: data)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .change(let elements, let appStateVersion, let appState, _):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.change.rawValue, forKey: .type)
            try container.encode(elements, forKey: .elements)
            try container.encodeIfPresent(appStateVersion, forKey: .appStateVersion)
            try container.encodeIfPresent(appState, forKey: .appState)
            // `elementsJSON` is a decode-time capture, not a wire field, so it is not re-encoded.
        case .snapshot(let requestID, let dataURL):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.snapshot.rawValue, forKey: .type)
            try container.encodeIfPresent(requestID, forKey: .requestID)
            try container.encode(dataURL, forKey: .dataURL)
        case .debug(let text):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.debug.rawValue, forKey: .type)
            try container.encode(text, forKey: .text)
        case .action(let actionType, let paramsJSON, let message):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.action.rawValue, forKey: .type)
            try container.encode(actionType, forKey: .actionType)
            try container.encode(paramsJSON, forKey: .params)
            try container.encode(message, forKey: .message)
        case .documentError(let errors):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.documentError.rawValue, forKey: .type)
            try container.encode(errors, forKey: .errors)
        case .contentSize(let width, let height, let contentHeight, let figureWidth):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.contentSize.rawValue, forKey: .type)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
            try container.encode(contentHeight, forKey: .contentHeight)
            try container.encode(figureWidth, forKey: .figureWidth)
        case .selection(let blockID, let text):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.selection.rawValue, forKey: .type)
            try container.encodeIfPresent(blockID, forKey: .blockID)
            try container.encodeIfPresent(text, forKey: .text)
        case .sketchSelection(let ids, let elementIDs):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.selection.rawValue, forKey: .type)
            try container.encode(ids, forKey: .ids)
            if !elementIDs.isEmpty { try container.encode(elementIDs, forKey: .elementIds) }
        case .scenarioChanged(let statementID, let schemaKey, let values, let documentText):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.scenarioChanged.rawValue, forKey: .type)
            try container.encode(statementID, forKey: .statementID)
            try container.encode(schemaKey, forKey: .schemaKey)
            try container.encode(values, forKey: .values)
            try container.encode(documentText, forKey: .documentText)
        case .docSaved(let base, let blocks, let changed, let reason, let pendingID):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docSaved.rawValue, forKey: .type)
            try container.encode(base, forKey: .base)
            try container.encode(blocks, forKey: .blocks)
            try container.encode(changed, forKey: .changed)
            try container.encode(reason, forKey: .reason)
            try container.encodeIfPresent(pendingID, forKey: .pendingID)
        case .docCaret(let blockID, let selectedText):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docCaret.rawValue, forKey: .type)
            try container.encode(blockID, forKey: .blockID)
            try container.encode(selectedText, forKey: .selectedText)
        case .docUndoBlock(let blockID):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docUndoBlock.rawValue, forKey: .type)
            try container.encode(blockID, forKey: .blockID)
        case .docAction(let action):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docAction.rawValue, forKey: .type)
            try container.encode(action, forKey: .action)
        case .docEscape:
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docEscape.rawValue, forKey: .type)
        case .docTyping(let blockID):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docTyping.rawValue, forKey: .type)
            try container.encode(blockID, forKey: .blockID)
        case .docImage(let afterBlockID, let filename, let mediaType, let base64):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MessageType.docImage.rawValue, forKey: .type)
            try container.encode(afterBlockID, forKey: .afterBlockID)
            try container.encode(filename, forKey: .filename)
            try container.encode(mediaType, forKey: .mediaType)
            try container.encode(base64, forKey: .base64)
        case .unknown(_, let raw):
            // Goes through the captured value tree, not `CodingKeys`, which do not apply to an unknown message.
            let object = try JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])
            try JSONValue(jsonObject: object).encode(to: encoder)
        }
    }
}

private enum JSONValue: Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    init(jsonObject: Any) throws {
        switch jsonObject {
        case is NSNull:
            self = .null
        case let bool as Bool:
            self = .bool(bool)
        case let number as NSNumber:
            self = .number(number.doubleValue)
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(try array.map { try JSONValue(jsonObject: $0) })
        case let object as [String: Any]:
            self = .object(try object.mapValues { try JSONValue(jsonObject: $0) })
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "Unsupported JSON value \(jsonObject)")
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var jsonObject: Any {
        switch self {
        case .string(let value): value
        case .number(let value): value
        case .bool(let value): value
        case .null: NSNull()
        case .array(let value): value.map(\.jsonObject)
        case .object(let value): value.mapValues(\.jsonObject)
        }
    }
}

extension IslandOutbound {
    /// `keep: true` is spelled only when set. `nil` for any other message or an id that will not encode.
    public func pageScript(literal: (String) -> String?) -> String? {
        func call(_ target: String, _ emphasis: Emphasis, _ keep: Bool, _ label: String?) -> String? {
            var labelField = ""
            if let label {
                guard let text = literal(label) else { return nil }
                labelField = ", label: " + text
            }
            return "window.islandAPI.show?.({ \(target), emphasis: \"\(emphasis.rawValue)\"\(keep ? ", keep: true" : "")"
                + labelField + " });"
        }
        switch self {
        case let .show(blockID, emphasis, keep, label):
            guard let id = literal(blockID) else { return nil }
            return call("blockID: \(id)", emphasis, keep, label)
        case let .showMany(blockIDs, emphasis, keep, label):
            var ids: [String] = []
            for blockID in blockIDs {
                guard let id = literal(blockID) else { return nil }
                ids.append(id)
            }
            return call("blockIDs: [" + ids.joined(separator: ",") + "]", emphasis, keep, label)
        case .markFrame:
            guard let data = try? JSONEncoder().encode(self), let json = String(data: data, encoding: .utf8)
            else { return nil }
            return "window.islandAPI.markFrame?.(\(json));"
        case let .clearFrameMarks(statementID):
            guard let statementID else { return "window.islandAPI.clearFrameMarks?.(null);" }
            guard let id = literal(statementID) else { return nil }
            return "window.islandAPI.clearFrameMarks?.(\(id));"
        case let .showInPlace(blockID):
            guard let id = literal(blockID) else { return nil }
            return "window.islandAPI.show?.({ blockID: \(id), emphasis: \"\(Emphasis.highlight.rawValue)\", "
                + "stayIfVisible: true });"
        case .clearShow:
            return "window.islandAPI.clearShow?.();"
        case let .readAlong(blockID, text):
            guard let id = literal(blockID) else { return nil }
            var textField = ""
            if let text {
                guard let encoded = literal(text) else { return nil }
                textField = ", text: " + encoded
            }
            return "window.islandAPI.readAlong?.({ blockID: \(id)" + textField + " });"
        case .clearReadAlong:
            return "window.islandAPI.clearReadAlong?.();"
        case let .readAlongElement(id):
            guard let element = literal(id) else { return nil }
            return "window.islandAPI.show?.({ blockID: \(element), emphasis: \"\(Emphasis.highlight.rawValue)\", "
                + "keep: true, stayIfVisible: true });"
        case let .codeLine(line):
            return "window.islandAPI.codeLine?.(\(line.map(String.init) ?? "null"));"
        case let .walkCamera(hold, blockIDs):
            var ids: [String] = []
            for blockID in blockIDs {
                guard let id = literal(blockID) else { return nil }
                ids.append(id)
            }
            return "window.islandAPI.walkCamera?.({ hold: \(hold), blockIDs: [" + ids.joined(separator: ",") + "] });"
        case let .decision(id, question, options, typed, multiSelect):
            guard let id = literal(id), let question = literal(question) else { return nil }
            var items: [String] = []
            for option in options {
                guard let item = literal(option) else { return nil }
                items.append(item)
            }
            return "window.islandAPI.showDecision?.({ id: \(id), question: \(question), options: ["
                + items.joined(separator: ",") + "], typed: \(typed), multiSelect: \(multiSelect) });"
        case let .closeDecision(id):
            guard let id = literal(id) else { return nil }
            return "window.islandAPI.closeDecision?.(\(id));"
        case let .scrollBy(dy):
            // The page's own `scrollBy` when it has one, else `#root` when it overflows, else the document.
            guard dy.isFinite else { return nil }
            return """
                (function (dy) {
                  var api = window.islandAPI;
                  if (api && api.scrollBy) return api.scrollBy(dy);
                  var root = document.getElementById("root");
                  var el = root && root.scrollHeight > root.clientHeight
                    ? root : (document.scrollingElement || document.documentElement);
                  if (!el) return false;
                  var before = el.scrollTop;
                  el.scrollTop = before + dy;
                  return el.scrollTop !== before;
                })(\(dy));
                """
        default:
            return nil
        }
    }
}

extension IslandOutbound {
    /// `true` for what each host derives from its own board (document, scene, editor state); `false` for cues a turn plays.
    public var carriesBoardState: Bool {
        switch self {
        case .updateScene, .exportSnapshot, .setTheme, .setDocument, .setExampleExperiment, .setScenarioValues,
             .loadDocument, .applyBlock, .removeBlock, .setVersion, .insertPending, .settlePending, .setStrip,
             .setFocus, .setStatus, .setActions, .commitDocumentAction, .imageFailed:
            true
        case .setFrame, .holdLoop, .revealAnchor, .codeLine, .show, .showMany, .markFrame, .clearFrameMarks,
             .showInPlace, .clearShow, .readAlong, .clearReadAlong, .readAlongElement, .walkCamera, .decision,
             .closeDecision, .scrollBy, .clearMarks:
            false
        }
    }
}
