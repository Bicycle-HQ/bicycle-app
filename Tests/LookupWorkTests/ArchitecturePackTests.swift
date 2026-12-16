import Foundation
import Testing
@testable import Base

/// Architecture pack: the `codebase` subject, the contract's `visuals` and
/// `sketch` keys, and the pack folder itself.
@Suite
struct ArchitecturePackTests {

    static func packsRoot(sourceFile: String = #filePath) -> URL {
        URL(fileURLWithPath: sourceFile).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/PresentationSkills", isDirectory: true)
    }

    static func pack(_ id: String) throws -> PresentationSkill {
        try PresentationSkill.load(folder: packsRoot().appendingPathComponent(id, isDirectory: true), layer: .builtIn)
    }

    @Test("visuals parse in the contract's order, with required and lights read")
    func visualsParseInOrder() {
        let presentation = PresentationSkill.Presentation([
            "visuals": [
                ["role": "system-map", "surface": "sketch", "field": "system_map", "required": true],
                ["role": "walk", "surface": "island", "component": "Loop", "field": "walk", "section": "walk",
                 "required": "full", "lights": "sketch"],
                ["role": "hotspots", "surface": "island", "component": "TaggedItem", "field": "hotspots",
                 "section": "hotspots", "required": false],
                ["role": "timeline", "surface": "island", "field": "sequence", "required_at": "full"],
                ["role": "broken", "surface": "nowhere", "field": "x"],
            ] as [[String: Any]],
        ])
        #expect(presentation.visuals.map(\.role) == ["system-map", "walk", "hotspots", "timeline"])
        #expect(presentation.visuals[0].surface == .sketch)
        #expect(presentation.visuals[0].requiredAt == "always")
        #expect(presentation.visuals[1].requiredAt == "full")
        #expect(presentation.visuals[1].lightsSketch)
        #expect(presentation.visuals[1].component == "Loop")
        #expect(presentation.visuals[2].requiredAt == nil)
        #expect(!presentation.visuals[2].lightsSketch)
        #expect(presentation.visuals[3].requiredAt == "full")
    }

    @Test("the sketch binding parses")
    func sketchBindingParses() {
        let presentation = PresentationSkill.Presentation(["sketch": ["field": "system_map", "section": "map"]])
        #expect(presentation.sketch == .init(field: "system_map", section: "map"))
        #expect(PresentationSkill.Presentation(["sketch": ["field": "x"]]).sketch == nil)
    }

    @Test("learn, read and code-change have no visuals and no sketch")
    func packsWithoutVisualsUnchanged() throws {
        for id in ["learn", "read", "code-change"] {
            let skill = try Self.pack(id)
            #expect(skill.presentation.visuals.isEmpty, "\(id)")
            #expect(skill.presentation.sketch == nil, "\(id)")
            #expect(skill.sketchField == nil, "\(id)")
        }
    }

    @Test("the architecture pack's subject is codebase")
    func architectureSubjectIsCodebase() throws {
        let skill = try Self.pack("architecture")
        #expect(PresentationSkill.codebaseSubject == "codebase")
        #expect(skill.subjects == [PresentationSkill.codebaseSubject])
        #expect(PresentationSkill.Presentation.quickSourceNames.contains("docs"))
    }

    @Test("the architecture pack loads from Resources with its visuals, sketch and offers")
    func architecturePackLoads() throws {
        let skill = try Self.pack("architecture")
        let p = skill.presentation
        #expect(skill.walkAnchor == "walk")
        #expect(skill.sketchField == "system_map")
        #expect(p.sketch?.section == "map")
        #expect(p.visuals.first?.surface == .sketch)
        #expect(p.visuals.map(\.role) == ["system-map", "walk", "timeline", "drill-down", "inventory",
                                          "hotspots", "doc-drift", "start-here"])
        #expect(p.visuals.filter(\.lightsSketch).map(\.role) == ["walk", "timeline"])
        #expect(p.deepTarget == .sameIsland)
        #expect(Set(p.quickSources).isSubset(of: Set(PresentationSkill.Presentation.quickSourceNames)))
        #expect(p.offers.first { $0.id == "review" }?.target == "code-change")
        #expect(!skill.islandRecipe.isEmpty)
        #expect(!skill.voiceGoals.isEmpty)
    }

    @Test("the quick and full sample plans meet the contract's required keys")
    func contractValidatesSampleFullAndQuick() throws {
        let folder = Self.packsRoot().appendingPathComponent("architecture", isDirectory: true)
        let contract = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: folder.appendingPathComponent("contract.json"))) as? [String: Any])
        let required = try #require(contract["required"] as? [String])
        let properties = try #require(contract["properties"] as? [String: Any])
        for depth in ["quick", "full"] {
            let url = Self.packsRoot().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("internal/evals/skill-packs/architecture/fixtures/geui-self-\(depth).plan.json")
            let plan = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            #expect(plan["depth"] as? String == depth)
            for key in required { #expect(plan[key] != nil, "\(depth) misses \(key)") }
            for key in plan.keys { #expect(properties[key] != nil, "\(depth) has unknown \(key)") }
            if depth == "full" {
                for key in ["walk", "sequence", "drill_down"] { #expect(plan[key] != nil, "full misses \(key)") }
            }
            let map = try #require(plan["system_map"] as? [String: Any])
            let nodes = try #require(map["nodes"] as? [[String: Any]])
            #expect(nodes.count <= 12)
        }
    }
}
