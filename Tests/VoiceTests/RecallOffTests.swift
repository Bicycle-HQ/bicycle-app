import Foundation
import Testing
@testable import Base
@testable import TestSupport

// With RAG off the voice pipeline has no retriever, and then there is no `recall` tool: the model is never
// offered a search that has nothing to search.
struct RecallOffTests {

    static func toolNames(_ request: URLRequest?) -> [String] {
        let body = (try? JSONSerialization.jsonObject(with: request?.httpBody ?? Data())) as? [String: Any]
        return (body?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    @Test("with no retriever the request offers no recall tool")
    func noRetrieverNoRecall() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["It runs first."])])
        let rig = await RecallToolTests.rig(sender: sender, retriever: nil)
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "where does the echo canceller run"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        let names = Self.toolNames(sender.requests.first)
        #expect(!names.contains("recall"))
    }

    @Test("with a retriever the request offers recall")
    func retrieverOffersRecall() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["It runs first."])])
        let rig = await RecallToolTests.rig(sender: sender, retriever: RecallToolTests.RecordingRetriever([]))
        await rig.pipeline.push(LLMProcessorTests.requestFrame(text: "where does the echo canceller run"))
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        #expect(Self.toolNames(sender.requests.first).contains("recall"))
    }
}
