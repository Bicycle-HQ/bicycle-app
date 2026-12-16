import Foundation
import Testing
@testable import Stage

// VOI-28, the generative-UI ticket — web islands become plural. One board can
// now carry any number of web islands, so the single `IslandHostModel` the
// coordinator used to own becomes a table of them keyed by island id. These
// tests pin the two properties everything downstream rests on: identity (one
// host per id, created on first ask) and addressing (every send says which
// island it is for).

@Suite("IslandHostRegistry")
@MainActor struct IslandHostRegistryTests {
    @Test("one host per island id, created on first ask, and sends carry the island id")
    func perIsland() {
        var sent: [(String, IslandOutbound)] = []
        let registry = IslandHostRegistry(sendToPage: { id, msg in sent.append((id, msg)) })
        let a = registry.host(for: "island-main", changeSink: { _ in }, onInbound: nil, onReady: nil)
        let a2 = registry.host(for: "island-main", changeSink: { _ in }, onInbound: nil, onReady: nil)
        let b = registry.host(for: "working-1", changeSink: { _ in }, onInbound: nil, onReady: nil)
        #expect(a === a2)
        #expect(a !== b)
        #expect(registry.islandIDs.sorted() == ["island-main", "working-1"])
        b.handle(inbound: .unknown(type: "ready", raw: Data()))   // flush path
        b.send(.setDocument(text: "root = Card([])", streaming: false))
        #expect(sent.count == 1)
        #expect(sent[0].0 == "working-1")
        registry.remove(islandID: "working-1")
        #expect(registry.existingHost(for: "working-1") == nil)
    }

    @Test("a non-scene inbound reaches onInbound; ready does not")
    func inboundRouting() {
        let registry = IslandHostRegistry(sendToPage: { _, _ in })
        var seen: [IslandInbound] = []
        let host = registry.host(for: "x", changeSink: { _ in }, onInbound: { seen.append($0) }, onReady: nil)
        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        host.handle(inbound: .action(actionType: "ToAssistant", paramsJSON: "{}", message: "why:s1"))
        #expect(seen == [.action(actionType: "ToAssistant", paramsJSON: "{}", message: "why:s1")])
    }
}
