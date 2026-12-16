import Testing
@testable import Compose

/// A finished answer without a usable root keeps the blocks that parse.
struct RootRebuildTests {
    /// What `landingWhatRenders` lands after local repair, or `nil` for the error card.
    private func landed(_ document: String) -> String? {
        let fixed = AuthoringCoordinator.fixingInCode(AuthoringCoordinator.mendingStructure(document).text)
        if AuthoringCoordinator.structuralErrors(in: fixed).isEmpty { return fixed }
        return AuthoringCoordinator.droppingBroken(fixed)?.text
    }

    @Test("a missing root line is rebuilt over the top blocks, header first")
    func missingRootIsRebuilt() {
        let text = landed("""
        body = TextContent("Hello")
        header = CardHeader("Title", "Sub")
        more = TextContent("World")
        """)
        #expect(text?.components(separatedBy: "\n").first == "root = Card([header, body, more])")
    }

    @Test("follow-ups come last in a rebuilt root")
    func followUpsComeLast() {
        let text = landed("""
        asked = TextContent("Asked")
        followUps = TextContent("Next")
        body = TextContent("Hello")
        header = CardHeader("Title", "Sub")
        """)
        #expect(text?.components(separatedBy: "\n").first == "root = Card([header, body, asked, followUps])")
    }

    @Test("a garbage first line with valid blocks lands the blocks")
    func garbageFirstLineLands() {
        let text = landed("""
        ro
        header = CardHeader("Title", "Sub")
        list = Stack([a])
        a = TextContent("A")
        """)
        #expect(text?.components(separatedBy: "\n").first == "root = Card([header, list])")
        #expect(text?.contains("ro\n") == false)
    }

    @Test("nothing valid still fails")
    func nothingValidFails() {
        #expect(landed("ro\nnot a statement") == nil)
    }
}
