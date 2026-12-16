import Base
import Foundation

/// Carries the question and spoken gist to the island or whiteboard builder. The voice model never calls a tool for this.
public struct PresentationRequest: Sendable, Equatable {
    public enum Place: String, Sendable, Equatable {
        case island
        case whiteboardNamed
        case whiteboardCollaborate
    }

    public let place: Place
    public let question: String
    /// Used as the outline so what is shown matches what was said.
    public let spokenGist: String
    public let operationID: UUID?
    /// An island is written from the whole reply, so its request waits for the text to finish. Empty on a whiteboard request.
    public let spokenReply: String
    /// Without the voice's preamble and turn-plan line, which are about speaking.
    public var voiceContext: String
    public let conversation: [ConversationMessage]
    /// On an anchored island turn, the island the answer amends in place.
    public let anchorIslandID: String?
    public let anchorBlockID: String?
    /// Resolved or failed by whoever builds what is shown.
    public let visual: PendingVisual?
    /// Whiteboard ids the voice pointed at before they were drawn; the drawer uses them so the cue lights.
    public let reservedParts: [ReservedPart]
    /// Nil on paths that do not come from a TurnPlan yet.
    public var placement: Decide.Placement?
    /// The island is minted under this id so the plan, its walk and the board name one island. `nil` mints under the job's id.
    public var islandID: String?
    /// `.new` draws beside existing drawings; `.edit` changes the drawing at that element. `nil` on an island.
    public var drawing: Decide.DrawingMode?
    public var walkRoot: Address?
    public var presentation: JevAnswers.Presentation?
    /// Those Jev scored as needed, plus every passage the voice's `recall` found.
    public var passages: [AuthorPassage] = []
    public var explanation: Decide.Explanation?
    /// Carried rather than inferred again from an older board topic.
    public var teachingExample: Decide.BoardState.PackWalk? = nil
    /// The example that picture walked is walked again; no new example is written.
    public var redrawOf: Address? = nil
    public var explainPiece: Decide.ExplainWay?
    // Only a drawing that is the turn's answer is said aloud when it fails.
    public var drawingIsAnswer = true
    // The voice speaks scene, tension and idea before the walk; the writer's opening sits inside
    // it.
    public var voiceSpeaksScene = false
    /// Nil when the voice's first two sentences did not stream before the writer's wait ran out.
    public var voiceScene: String?
    // An explain-added drawing is skipped when the collaboration model says it is not a process.
    public var drawingAddedByExplain = false

    public init(place: Place, question: String, spokenGist: String, operationID: UUID? = nil,
                spokenReply: String = "", voiceContext: String = "",
                conversation: [ConversationMessage] = [],
                anchorIslandID: String? = nil, anchorBlockID: String? = nil,
                visual: PendingVisual? = nil, reservedParts: [ReservedPart] = [],
                placement: Decide.Placement? = nil, drawing: Decide.DrawingMode? = nil,
                presentation: JevAnswers.Presentation? = nil) {
        self.presentation = presentation
        self.placement = placement
        self.drawing = drawing
        self.visual = visual
        self.reservedParts = reservedParts
        self.anchorIslandID = anchorIslandID
        self.anchorBlockID = anchorBlockID
        self.place = place
        self.question = question
        self.spokenGist = spokenGist
        self.operationID = operationID
        self.spokenReply = spokenReply
        self.voiceContext = voiceContext
        self.conversation = conversation
    }
}

/// Exactly what the voice model was given, less its speaking rules, so island and voice share material.
public struct VoiceTurnContext: Sendable, Equatable {
    public var conversation: [ConversationMessage]
    public var blocks: String
    public var passages: [AuthorPassage]
    /// Sent only to a model that sees images; empty otherwise.
    public var images: [VoiceImage] = []

    public init(conversation: [ConversationMessage] = [], blocks: String = "", passages: [AuthorPassage] = []) {
        self.conversation = conversation
        self.blocks = blocks
        self.passages = passages
    }
}

/// Carries the source path the island's `Evidence` cites.
public struct AuthorPassage: Sendable, Equatable {
    public var source: String
    public var title: String
    public var text: String

    public init(source: String, title: String, text: String) {
        self.source = source
        self.title = title
        self.text = text
    }
}

/// For an island, after the reply text finishes; for the whiteboard, after its first sentence.
public struct PresentationRequestFrame: Frame {
    public let request: PresentationRequest
    public init(_ request: PresentationRequest) { self.request = request }
}

public protocol PresentationBuilding: Sendable {
    func present(_ request: PresentationRequest) async
}
