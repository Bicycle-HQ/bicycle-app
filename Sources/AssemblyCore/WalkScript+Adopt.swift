import Foundation
import Base
import RuntimeCore
import Compose
import Stage

extension WalkPlayer {
    /// On a start over, the reset is applied before step 0.
    public func adopt(_ script: WalkScript, drawer: any CanvasDrawing,
                      live: @escaping @Sendable () async -> CanvasDocument?,
                      autoplay: Bool, startOver: Bool, pack: PresentationSkill.Presentation? = nil) async {
        let walk = script.walk
        let steps = Self.stepPlaybacks(script, drawer: drawer, live: live)
        await adopt(walk, steps: steps, reset: script.resetPlayback(using: drawer, live: live).apply,
                    autoplay: autoplay, startOver: startOver, intro: script.intro,
                    outro: script.record.flatMap { Self.outro($0, pack: pack) })
        // A walk drawn from the writer's first streamed record grows as later records arrive.
        guard let token = script.exampleNamespace,
              let entry = WalkScriptGrowth.shared.entry(drawing: script.drawingID), entry.token == token
        else { return }
        let root = walk.root
        let registration = registration(root: root)
        markGrowing(root: root)
        Task {
            var had = script.steps.count
            while true {
                guard let now = WalkScriptGrowth.shared.entry(drawing: script.drawingID), now.token == token,
                      await self.registration(root: root) == registration else {
                    await self.extend(root: root, registration: registration, steps: [], reset: nil, outro: nil,
                                      finished: true)
                    return
                }
                if now.script.steps.count > had || now.finished {
                    let grown = now.script
                    await self.extend(root: root, registration: registration,
                                      steps: Self.stepPlaybacks(grown, drawer: drawer, live: live),
                                      reset: grown.resetPlayback(using: drawer, live: live).apply,
                                      outro: now.finished ? grown.record.flatMap { Self.outro($0, pack: pack) } : nil,
                                      finished: now.finished)
                    had = grown.steps.count
                    if now.finished { return }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    public static func stepPlaybacks(_ script: WalkScript, drawer: any CanvasDrawing,
                              live: @escaping @Sendable () async -> CanvasDocument?) -> [WalkStepPlayback] {
        script.playbacks(using: drawer, live: live).map {
            WalkStepPlayback(address: $0.address, narration: $0.narration, apply: $0.apply, codeLine: $0.line,
                             beats: $0.beats.map { WalkStepPlayback.Beat(narration: $0.narration, ids: $0.ids,
                                                                         apply: $0.apply) })
        }
    }

    /// Reason unless already said, takeaway, then two offers from the pack's `walk_outro`; the Swift line is the last resort.
    public static func outro(_ record: ExampleRecord, pack: PresentationSkill.Presentation? = nil)
        -> (text: String, facts: [String], offers: [String])? {
        let spent = ExampleSpentLedger.shared.spent(record)
        let lines = record.outroLines(spent: spent)
        var facts: [String] = ["key=" + record.fingerprint]
        if let reason = record.reason, !spent.contains("reason"), lines.contains(reason) { facts.append("reason") }
        if record.takeaway != nil { facts.append("takeaway") }
        var offers = record.unspentAsks(spent).prefix(2).map { (id: $0.id, says: $0.asks) }
        let next = pack.flatMap { NextPart.parse($0.prompt("walk_outro")) }
        for offer in next?.offers ?? [] where offers.count < 2 && !offers.contains(where: { $0.id == offer.id }) {
            offers.append(offer)
        }
        if offers.count < 2 { offers.append((id: "code", says: "see the code that does this")) }
        guard !lines.isEmpty else { return nil }
        let asks = offers.prefix(2).map { $0.says.trimmingCharacters(in: CharacterSet(charactersIn: "?. ")) }
        let offerLine: String
        if let template = next?.line, asks.count == 2 {
            offerLine = template.replacingOccurrences(of: "{first}", with: asks[0])
                .replacingOccurrences(of: "{second}", with: asks[1])
        } else {
            offerLine = "You can ask " + asks.map { "\"\($0)\"" }.joined(separator: ", or ") + "."
        }
        Trace.line("walk outro offers from=\(next == nil ? "swift" : "pack") ids="
                   + offers.prefix(2).map(\.id).joined(separator: ","))
        // Each offer carries its words (`id|words`) so the held offer can be matched by name next turn.
        return ((lines + [offerLine]).joined(separator: " "), facts, offers.prefix(2).map { $0.id + "|" + $0.says })
    }

    public struct NextPart {
        public var line: String?
        public var offers: [(id: String, says: String)]

        public static func parse(_ text: String?) -> NextPart? {
            guard let text else { return nil }
            var part = NextPart(line: nil, offers: [])
            for raw in text.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("Line:") {
                    part.line = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("- ") {
                    let fields = line.dropFirst(2).split(separator: "|", maxSplits: 1)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    if fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty {
                        part.offers.append((fields[0], fields[1]))
                    }
                }
            }
            return part.line == nil && part.offers.isEmpty ? nil : part
        }
    }
}
