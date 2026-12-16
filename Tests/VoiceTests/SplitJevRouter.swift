import Foundation
@testable import Base

/// A test router written as one method per call: the final turn call and the pause call.
protocol SplitJevRouter: VoiceTurnRouting {
    func finalAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers?
    func pauseAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers?
}

extension SplitJevRouter {
    func pauseAnswers(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        try await finalAnswers(input)
    }

    func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        switch moment {
        case .final: try await finalAnswers(input)
        case .pause: try await pauseAnswers(input)
        case .early, .post, .explain: nil
        }
    }
}
