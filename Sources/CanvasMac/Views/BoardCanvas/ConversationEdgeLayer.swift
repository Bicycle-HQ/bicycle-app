import Stage
import SwiftUI

/// Belongs below the island `ForEach`, with hit testing off. Traces nothing: `addConversationEdge` already traced the edge.
public struct ConversationEdgeLayer: View {
    @Bindable private var model: BaseCanvasModel
    @Environment(\.colorScheme) private var scheme

    public init(model: BaseCanvasModel) {
        self.model = model
    }

    public var body: some View {
        Canvas { context, _ in
            let islandsByID = Dictionary(uniqueKeysWithValues: model.islands.map { ($0.id, $0) })
            for edge in model.conversationEdges {
                guard let payload = edge.edge,
                      let from = islandsByID[payload.from],
                      let to = islandsByID[payload.to]
                else { continue }

                let fromFrame = model.islandScreenFrame(from).cgRect
                let toFrame = model.islandScreenFrame(to).cgRect
                let lit = edge.id == model.litEdgeID
                if Self.joinsBelow(from: fromFrame, to: toFrame) {
                    drawDown(from: CGPoint(x: fromFrame.midX, y: fromFrame.maxY),
                             to: CGPoint(x: toFrame.midX, y: toFrame.minY),
                             label: payload.edgeLabel, lit: lit, in: &context)
                    continue
                }
                let start = CGPoint(x: fromFrame.maxX, y: fromFrame.midY)
                let end = CGPoint(x: toFrame.minX, y: toFrame.midY)

                draw(from: start, to: end, label: payload.edgeLabel, lit: lit, in: &context)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Drawing

    /// Control point above the midpoint by an eighth of the run; ends meet the cards rather than running under their glass.
    private func draw(from start: CGPoint, to end: CGPoint, label: String?, lit: Bool = false,
                      in context: inout GraphicsContext) {
        let control = CGPoint(x: (start.x + end.x) / 2,
                              y: (start.y + end.y) / 2 - abs(end.x - start.x) * 0.12)
        var line = Path()
        line.move(to: start)
        line.addQuadCurve(to: end, control: control)
        if lit {
            context.stroke(line, with: .color(.accentColor),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round))
        } else {
            context.stroke(line, with: .color(Glass.line(scheme)),
                           style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [2, 7]))
        }

        if let label, !label.isEmpty {
            let mid = CGPoint(x: 0.25 * start.x + 0.5 * control.x + 0.25 * end.x,
                              y: 0.25 * start.y + 0.5 * control.y + 0.25 * end.y)
            drawLabel(Self.capped(label), at: mid, in: &context)
        }
    }

    /// A child directly below its parent is joined bottom to top, so the line stays in the gap instead of looping across both.
    static func joinsBelow(from: CGRect, to: CGRect) -> Bool {
        to.minY >= from.maxY && to.minX < from.maxX && to.maxX > from.minX
    }

    /// Both control points sit at the gap's middle height, so the curve never leaves the gap.
    private func drawDown(from start: CGPoint, to end: CGPoint, label: String?, lit: Bool,
                          in context: inout GraphicsContext) {
        let midY = (start.y + end.y) / 2
        var line = Path()
        line.move(to: start)
        line.addCurve(to: end, control1: CGPoint(x: start.x, y: midY), control2: CGPoint(x: end.x, y: midY))
        if lit {
            context.stroke(line, with: .color(.accentColor), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        } else {
            context.stroke(line, with: .color(Glass.line(scheme)),
                           style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [2, 7]))
        }
        if let label, !label.isEmpty {
            drawLabel(Self.capped(label), at: CGPoint(x: (start.x + end.x) / 2, y: midY), in: &context)
        }
    }

    /// A full brief does not fit a pill; cut on a word boundary.
    static let maxLabelLength = 60

    private static func capped(_ text: String) -> String {
        guard text.count > maxLabelLength else { return text }
        let head = text.prefix(maxLabelLength)
        if let lastSpace = head.lastIndex(of: " ") {
            return String(head[..<lastSpace]) + "…"
        }
        return String(head) + "…"
    }

    private func drawLabel(_ text: String, at midpoint: CGPoint, in context: inout GraphicsContext) {
        let resolved = context.resolve(Text(text).font(Typography.labelSmall).foregroundStyle(.secondary))
        let textSize = resolved.measure(in: CGSize(width: 220, height: CGFloat.infinity))
        let pillSize = CGSize(width: textSize.width + Space.lg * 2, height: textSize.height + Space.xxs * 2)
        let pillRect = CGRect(
            x: midpoint.x - pillSize.width / 2, y: midpoint.y - pillSize.height / 2,
            width: pillSize.width, height: pillSize.height
        )
        context.fill(
            Path(roundedRect: pillRect, cornerRadius: pillSize.height / 2),
            with: .color(Glass.island(scheme))
        )
        // `draw(_:in:)` lays out in the measured rect, so wrapping matches the pill.
        let textRect = CGRect(
            x: midpoint.x - textSize.width / 2, y: midpoint.y - textSize.height / 2,
            width: textSize.width, height: textSize.height
        )
        context.draw(resolved, in: textRect)
    }
}
