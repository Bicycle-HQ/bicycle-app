import Foundation
import Base

/// Thrown by a stub whose seam has no real implementation yet; it names the seam.
public struct NotImplemented: Error, Sendable, Equatable {
    /// The seam that was reached, e.g. `"EvidenceReading"`.
    public let seam: String
    public init(seam: String) { self.seam = seam }
}

/// Stub until the real reader distills transcripts, tickets and PRs.
public struct StubEvidenceReader: EvidenceReading {
    public init() {}
    public func gather(for anchor: EvidenceBundle.Anchor) async throws -> EvidenceBundle {
        throw NotImplemented(seam: "EvidenceReading")
    }
}

/// Stub until the real composer turns an `EvidenceBundle` into typed blocks.
public struct StubBriefComposer: BriefComposing {
    public init() {}
    public func compose(from bundle: EvidenceBundle) async throws -> BriefDocument {
        throw NotImplemented(seam: "BriefComposing")
    }
}
