import AppKit
import Base
import CanvasAssembly
import Compose
import Foundation
import Runtime
import Stage
import Work

@MainActor
enum GuideTour {

    struct Agent: Sendable {
        let id: HarnessID
        let name: String
        let signedIn: Bool
    }

    struct OpeningWalk {
        let root: Address
        let sketchID: SurfaceID
        let maximized: Bool
    }

    // MARK: - Fixed lines

    static let continueLine = "Sure, carrying on."
    static let carryOnLine = "Shall I carry on?"
    static let stallSeconds: Double = 20

    static let boardName = "Bicycle tour"
    static let speechOwner = "guide"
    /// Not `WalkPlayer.speechOwner`, so the words-only floor and a walk stop affect only this walk.
    static let walkSpeechOwner = "guide-walk"

    // MARK: - The opening walk

    static func panelOps(_ id: String, _ label: String, _ examples: [String], x: Double,
                         y: Double) -> [CollaborationOp] {
        var ops: [CollaborationOp] = [
            .createNode(id: id, label: label, kind: .container, parent: nil, source: nil),
        ]
        for (index, example) in examples.enumerated() {
            ops.append(.createNode(id: "\(id)_\(index + 1)", label: example, kind: .action, parent: id,
                                   source: nil))
        }
        ops.append(.move(id: id, to: .point(x: x, y: y)))
        return ops
    }

    /// A container holds its nodes in one row (24 padding, 180-wide nodes, 40 apart) under a 50-pt label band.
    enum Opening {
        static let left: Double = 80
        static let top: Double = 80
        static let padding: Double = 24
        static let nodeWidth: Double = 180
        static let nodeGap: Double = 40
        static func boxWidth(_ nodes: Int) -> Double {
            2 * padding + Double(nodes) * nodeWidth + Double(max(0, nodes - 1)) * nodeGap
        }
        static let boxHeight: Double = 50 + 24 + 80 + 24
        static let panelGap: Double = 40

        static let ideation = ["Weigh options", "Pick an approach", "Plan a launch"]
        static let review = ["Review a PR", "Understand a paper or code", "Outbound emails", "Frontend or slides"]
        static let learning = ["Architecture, explained", "One board, no tabs"]
    }

    /// Nil when there is no canvas or whiteboard, or the script does not build: the caller then says the lines alone.
    static func prepareOpeningWalk(app: AppModel, boardID: UUID, drafts: [WalkScript.Draft],
                                   paint: [String: [DrawOperation]]) async -> OpeningWalk? {
        guard let coordinator = app.canvasRegistry.coordinator(for: boardID) else {
            Trace.line("guide opening walk: no canvas")
            return nil
        }
        let registry = app.canvasRegistry
        let sketchID = coordinator.sketchIslandID
        guard coordinator.document[sketchID]?.kind == .island else {
            Trace.line("guide opening walk: no whiteboard on the board")
            return nil
        }
        let drawer = CanvasDrawer(registry: registry, boardID: boardID,
                                  journalAuthor: CollaborationRunner.journalAuthor)
        let live: @Sendable () async -> CanvasDocument? = {
            await MainActor.run { registry.coordinator(for: boardID)?.document }
        }
        var script = WalkScript.build(drafts, drawingID: sketchID, after: CollaborationBoard())
        for (key, operations) in paint { script = script.adding(operations, toStep: key) }
        if let document = await live() { script = script.recordingStart(from: document) }
        if !script.problems.isEmpty {
            Trace.line("guide tour opening problems=\(script.problems.joined(separator: " | "))")
        }
        guard script.isPlayable else {
            Trace.line("guide opening walk: not playable")
            return nil
        }
        _ = coordinator.showRequested(Address(surface: sketchID))
        // The whiteboard is maximized while the opening draws.
        let maximized = coordinator.presentIsland(sketchID)
        Trace.line("guide tour opening whiteboard maximized=\(maximized)")
        // The page lays out at its new size before the walk's first fit.
        if maximized { try? await Task.sleep(for: maximizeSettle) }
        let player = app.stagingFactory.walkPlayer(for: boardID)
        await player.adopt(script, drawer: drawer, live: live, autoplay: false, startOver: false)
        await player.speak(as: walkSpeechOwner, root: script.walk.root)
        return OpeningWalk(root: script.walk.root, sketchID: sketchID, maximized: maximized)
    }

    static func restoreWhiteboard(app: AppModel, boardID: UUID, walk: OpeningWalk) {
        guard walk.maximized, let coordinator = app.canvasRegistry.coordinator(for: boardID),
              coordinator.canvas.presentedIslandID == walk.sketchID else { return }
        coordinator.canvas.endPresentation("guide tour restored the whiteboard")
        Trace.line("guide tour opening whiteboard restored")
    }

    static let maximizeSettle: Duration = .milliseconds(400)

    // MARK: - The first board

    enum Choice: CustomStringConvertible {
        case newSession, folder, session(RecentAgentSession)

        var description: String {
            switch self {
            case .newSession: "new_session"
            case .folder: "folder"
            case let .session(session): "continue_\(session.harness.rawValue):\(session.id.prefix(8))"
            }
        }
    }

    // MARK: - Reading words

    nonisolated static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    nonisolated static func wordCount(_ text: String) -> Int { tokens(text).count }

    static func wantsToContinue(_ text: String) -> Bool {
        let spaced = " " + tokens(text).joined(separator: " ") + " "
        if [" continue ", " carry on ", " go on ", " keep going ", " go ahead ", " resume ", " sounds good ",
            " please do ", " tell me more "].contains(where: spaced.contains) { return true }
        if wantsToMoveOn(text) { return false }
        let first = tokens(text).first ?? ""
        return ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "alright", "please", "next", "go"].contains(first)
    }

    static func wantsToMoveOn(_ text: String) -> Bool {
        let spaced = " " + tokens(text).joined(separator: " ") + " "
        if [" skip ", " move on ", " no ", " nope ", " enough ", " that s enough ", " stop ", " i get it ",
            " got it "].contains(where: spaced.contains) { return true }
        return false
    }
}

/// A list row has no icon slot, so the icon travels as the row's image. Paths are lucide's (ISC licence), 24-unit grid.
struct GuideIcon: Sendable {
    enum Glyph: Sendable {
        case bot, plug

        var body: String {
            switch self {
            case .bot:
                #"<path d="M12 8V4H8"/><rect width="16" height="12" x="4" y="8" rx="2"/><path d="M2 14h2"/>"#
                    + #"<path d="M20 14h2"/><path d="M15 13v2"/><path d="M9 13v2"/>"#
            case .plug:
                #"<path d="M12 22v-5"/><path d="M9 8V2"/><path d="M15 8V2"/>"#
                    + #"<path d="M17 8a1 1 0 0 1 1 1v4a4 4 0 0 1-4 4h-4a4 4 0 0 1-4-4V9a1 1 0 0 1 1-1z"/>"#
            }
        }
    }

    let glyph: Glyph
    let ink: String
    let tint: String

    init(_ glyph: Glyph, ink: String, tint: String) {
        self.glyph = glyph
        self.ink = ink
        self.tint = tint
    }

    var svg: String {
        #"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40" viewBox="0 0 40 40">"#
            + #"<rect width="40" height="40" rx="10" fill="\#(tint)"/>"#
            + #"<g transform="translate(8 8)" fill="none" stroke="\#(ink)" color="\#(ink)" stroke-width="2" "#
            + #"stroke-linecap="round" stroke-linejoin="round">"# + glyph.body + "</g></svg>"
    }

    var dataURL: String {
        "data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()
    }
}
