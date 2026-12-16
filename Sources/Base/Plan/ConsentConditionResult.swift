import Foundation

/// What an agent reported about the condition a person put on their yes.
public struct ConsentConditionResult: Sendable, Equatable, Codable {
    public var met: Bool
    public var evidence: String

    public init(met: Bool, evidence: String) {
        self.met = met
        self.evidence = evidence
    }
}
