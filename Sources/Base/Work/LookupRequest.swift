import Foundation

/// `runID` is minted before the spawn and is the run's identity everywhere. See `sessionID`.
public struct LookupRequest: Sendable, Equatable {
    public let runID: UUID
    /// Exactly what the agent is sent: the board's brief with the run's skill and done-line sections.
    public var brief: String
    /// `var`: a run that makes its board's worktree learns its folder after the request is built.
    public var cwd: String
    /// The main session to fork; `nil` starts cold in `cwd`. Ignored when `resumeID` is set or the harness cannot fork.
    public let parentSessionID: String?
    /// The task session this run continues rather than forks. Only a task's next run resumes, after its last ended.
    public let resumeID: String?
    /// Explicit same-harness fork, distinct from the conversation parent.
    public let forkSessionID: String?
    /// Decides `sessionID`. From the standard registry when not given.
    public let resumeModel: ResumeModel
    public let verb: LookupVerb

    /// The resumed session when `ResumeModel.pinnedAtStart`, else the run id.
    public var sessionID: String {
        (resumeModel == .pinnedAtStart ? resumeID : nil) ?? runID.uuidString.lowercased()
    }

    /// The run works in Bicycle's empty default workspace; the prompt says to look things up.
    public var noProject: Bool = false
    /// Jev's `needs_images` reached its cut: ask for each subject's main image from pages read.
    public var wantsImages: Bool = false
    /// Logged by `PrivacyGuard` so a refusal is announced on that board.
    public var boardID: UUID?
    /// A question changes no files: read-only harness, the brief says so. `false` only for a change request.
    public var readOnly: Bool = false
    /// Handed to the agent as an MCP server. nil when no board or the tools could not start.
    public var browserTools: BrowserToolsEndpoint?
    /// Extra read/write folders, passed as `--add-dir`.
    public var addedDirectories: [String] = []
    /// Named in standing instructions so any run can make a deck. `nil` on runs Canvas starts itself.
    public var slidesWorkspace: String?
    /// Set when not `general`: `--json-schema` then requires `plan`. Its method is in the brief.
    public var presentationSkill: PresentationSkill?

    /// The public `init(runID:…)` in CanvasCore fills harness defaults and calls this.
    public init(runID: UUID, brief: String, cwd: String, parentSessionID: String?,
                 resumeID: String?, forkSessionID: String? = nil, resolvedResumeModel: ResumeModel, verb: LookupVerb) {
        self.runID = runID
        self.brief = brief
        self.cwd = cwd
        self.parentSessionID = parentSessionID
        self.resumeID = resumeID
        self.forkSessionID = forkSessionID
        self.resumeModel = resolvedResumeModel
        self.verb = verb
    }
}

/// The local MCP server's address and a bearer token naming this run's board.
public struct BrowserToolsEndpoint: Sendable, Equatable {
    /// Appears in tool names (`mcp__bicycle_browser__browser_click`).
    public static let serverName = "bicycle_browser"

    public var url: String
    public var token: String
    /// At run start.
    public var boardHasTab: Bool

    public init(url: String, token: String, boardHasTab: Bool) {
        self.url = url
        self.token = token
        self.boardHasTab = boardHasTab
    }
}
