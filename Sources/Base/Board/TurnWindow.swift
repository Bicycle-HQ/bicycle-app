import Foundation

/// One turn's immutable byte range in one transcript, so extraction and retry re-read the same range.
/// `rootUUID` backs it up: the uuid/parentUuid chain is the only exact turn identity.
public struct TurnWindow: Codable, Sendable, Equatable {
    public let transcriptPath: String
    /// The user record carrying the correlated `promptId`; the chain's root.
    public let startOffset: UInt64
    /// `event.transcriptEndOffset ?? <file size then>`, stamped by `StopEventWatcher`; never re-derived.
    public let endOffset: UInt64
    public let rootUUID: String
    /// Diagnostics only; extraction keys off `startOffset`/`rootUUID`.
    public let promptID: String

    public init(transcriptPath: String,
                startOffset: UInt64,
                endOffset: UInt64,
                rootUUID: String,
                promptID: String) {
        self.transcriptPath = transcriptPath
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.rootUUID = rootUUID
        self.promptID = promptID
    }

    /// False when the end was stamped before the root record was flushed; such a window reads as empty.
    public var isBounded: Bool { endOffset > startOffset }
}
