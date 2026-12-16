import Foundation
import Testing
@testable import Base

/// Phase 3a: the web host has no bundle (`Bundle.main` traps on WASI), so it passes the skill packs as files
/// in memory. Runs on the Mac and under wasmtime.
@Suite("Skill packs load from memory")
struct SkillPackMemoryLoadTests {
    static func files(_ map: [String: String]) -> [String: Data] {
        map.mapValues { Data($0.utf8) }
    }

    static let packs = files([
        "teach/SKILL.md": """
            ---
            name: teach
            description: Teaches one idea with a tiny example.
            version: 3
            triggers: explain, teach
            ---
            Walk the example first.
            """,
        "teach/contract.json": #"{"type":"object","required":["idea"],"x-bicycle":{"layers":["memtest-code"]}}"#,
        "teach/island.md": "1. #idea\nThe idea, in one line.\n",
        "_layers/memtest-code.md": """
            ---
            says: The code, walked line by line.
            label: The code
            walks: true
            parts: code=CodeBlock
            voice: One sentence on what the code does.
            ---
            One CodeBlock with the process.
            """,
        "_research/pr.md": "Read the diff.",
        "broken/SKILL.md": "no front matter",
        ".hidden/SKILL.md": "---\nname: .hidden\n---\n",
    ])

    @Test("built-in packs from memory: skills, shared layers and methods, a broken pack skipped")
    func builtIn() throws {
        let registry = PresentationSkillRegistry()
        registry.load(packs: Self.packs)

        #expect(registry.skills().map(\.id) == ["teach"])
        let skill = try #require(registry.skill("teach"))
        #expect(skill.version == 3)
        #expect(skill.layer == .builtIn)
        #expect(skill.contractRequired == ["idea"])
        // The shared layer is added after the pack's own sections.
        #expect(skill.sectionAnchors == ["idea", "memtest-code"])
        #expect(skill.islandRecipe.contains("One CodeBlock with the process."))
        #expect(skill.presentation.offers.contains { $0.id == "memtest-code" && $0.walks })
        // A pack read later finds the shared file from memory too.
        #expect(PresentationSkill.sharedFile("memtest-code")?.contains("One CodeBlock") == true)
    }

    @Test("one pack read from its files by name, as from a folder")
    func onePack() throws {
        let files = ["SKILL.md": "---\nname: solo\n---\nBody.", "contract.json": #"{"type":"object"}"#]
        let skill = try PresentationSkill.load(id: "solo", layer: .personal, read: { files[$0] }, sharedFile: { _ in nil })
        #expect(skill.id == "solo")
        #expect(skill.body == "Body.")
        #expect(skill.layer == .personal)
        #expect(throws: PresentationSkill.LoadError.self) {
            try PresentationSkill.load(id: "other", layer: .builtIn, read: { files[$0] }, sharedFile: { _ in nil })
        }
    }
}
