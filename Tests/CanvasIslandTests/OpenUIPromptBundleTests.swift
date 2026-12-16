import Foundation
import Testing

// The checked-in island bundle is a build artifact, and the only thing keeping
// it honest is somebody remembering to run `make openui-bundle`.
//
// `OpenUIPrompt.swift` explains why the prompt is READ from the bundle rather
// than pasted into Swift: "one `make` regenerates both halves of the bundle
// together", so the prompt and the renderer cannot drift. Nothing enforced
// that. Change `web/openui-island/src/library.js`, forget the `make`, and the
// app ships a renderer that knows `Prose` beside a prompt that does not — and
// the failure (the model never uses it) looks nothing like its cause.
//
// This reads the shipped `system-prompt.txt` as TEXT from disk, the way
// `DesignLintTests` reads the view sources: a `CanvasCore` test target
// cannot import
// `CanvasMac` (an executable target), and `Bundle.module` only exists inside
// the built app, so a file read is the correct instrument here, not a
// substitute for a better one.
@Suite("OpenUIPromptBundle")
struct OpenUIPromptBundleTests {

    /// The repo root, three levels up from this file.
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // CanvasIslandTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo root

    private static var promptFile: URL {
        repoRoot.appendingPathComponent("Sources/CanvasMac/Resources/OpenUIIsland/system-prompt.txt")
    }

    private func prompt() throws -> String {
        try String(contentsOf: Self.promptFile, encoding: .utf8)
    }

    @Test("the shipped prompt declares every component the island renders")
    func declaresOurComponents() throws {
        let text = try prompt()
        // One line per component, exactly as `Library.prompt()` writes them.
        for signature in ["Prose(text: string, terms?: Term[])",
                          "Term(text: string, explanation: string)",
                          // geui#173: findings ride on the Diff as chips; split or unified view.
                          "Diff(file: string, note: string, hunk: string, open?: boolean, findings?: DiffFinding[], "
                              + "mode?: \"unified\" | \"split\")",
                          "DiffFinding(line: number, severity: \"high\" | \"med\" | \"low\", rung: number, "
                              + "claim: string, failure?: string, fix?: string)",
                          "Evidence(paths: (string | number)[])",
                          "Loop(title: string, figure: (Flow | Sequence)[], frames: Frame[], failsAt?: number, failure?: string)",
                          "Frame(caption: string, litNodes: (string | FlowNode)[], litEdges: string[], readout: string, "
                              + "carries?: string, line?: number, states?: string[])",
                          // VOI-136, VOI-137: the unit's states, and the
                          // question asked before the answer is shown.
                          "Variants(title: string, names: string[], figures: (Flow | Sequence | Loop)[])",
                          "Reveal(question: string, choices: string[], answer: string, why: string, "
                              + "gated: (Flow | Sequence | Loop | Variants | Table | Prose)[])",
                          "World(title, inputs, readouts, fn, figure?, leavesOut?, basis?, sources?, assumptions?, summary?, chart?)",
                          "WorldChart(inputID, readoutIDs)"] {
            #expect(
                text.contains(signature),
                """
                system-prompt.txt does not declare `\(signature)`.
                Run `make openui-bundle` — the island's library and the prompt \
                it ships are out of step.
                """
            )
        }
    }

    @Test("the shipped prompt offers Prose, Diff, Loop, Variants and Reveal as children of a Card")
    func cardOffersOurComponents() throws {
        let text = try prompt()
        let cardLine = text.split(separator: "\n").first { $0.hasPrefix("Card(children:") }
        let line = try #require(cardLine.map(String.init), "no `Card(children: ...)` line in the prompt")
        // The children union is what tells the model where our components may
        // go; registering them is not enough on its own. See
        // web/openui-island/CONTRACT.md section 8.
        #expect(line.contains("| Prose"), "Card's children union omits Prose: \(line)")
        #expect(line.contains("| Diff"), "Card's children union omits Diff: \(line)")
        #expect(line.contains("| Loop"), "Card's children union omits Loop: \(line)")
        #expect(line.contains("| Variants"), "Card's children union omits Variants: \(line)")
        #expect(line.contains("| Reveal"), "Card's children union omits Reveal: \(line)")
        // Term renders nothing, so it must never be offered as a child.
        #expect(!line.contains("| Term"), "Term is data, not a Card child: \(line)")
        // A Frame is a Loop's data, the way a Term is a Prose's: never a
        // child of a Card on its own.
        #expect(!line.contains("| Frame"), "Frame is a Loop's data, not a Card child: \(line)")
    }

    @Test("the shipped prompt documents Phase 2 scenario metadata after leavesOut")
    func worldSignatureCarriesGroundingAndChartMetadata() throws {
        let text = try prompt()
        let signature = try #require(text.range(of:
            "World(title, inputs, readouts, fn, figure?, leavesOut?, basis?, sources?, assumptions?, summary?, chart?)"))
        let chart = try #require(text.range(of: "WorldChart(inputID, readoutIDs)"))
        #expect(signature.lowerBound < chart.lowerBound)
        #expect(text.contains("observed") && text.contains("sourced") && text.contains("illustrative"))
    }
}
