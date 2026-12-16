import Foundation
@testable import Base

/// A model these tests never reach: every call fails as HTTP 500 "unused".
/// Used by `BoardContextGateTests` and `BoardMemoryAtCreationTests`.
struct UnusedModel: ModelCalling {
    func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
        .failure(.http(status: 500, body: "unused"))
    }
}
