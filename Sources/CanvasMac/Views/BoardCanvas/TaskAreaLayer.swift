import Base
import Stage
import SwiftUI

// Each open task owns a labelled area on the board. The coordinator lays them out.

/// Paint only: SwiftUI gestures on the label never fired, so `BaseCanvasView.taskAreaHit` resolves every click.
struct TaskAreaLayer: View {
    @Bindable var model: BaseCanvasModel
    let hitFrames: TaskAreaHitFrames
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                let zoom = model.viewport.zoom
                for area in model.taskAreas {
                    let rect = screenRect(area)
                    let shape = Path(roundedRect: rect, cornerRadius: max(6, 20 * zoom), style: .continuous)
                    let tint = Self.tint(area.status, scheme: scheme)
                    context.fill(shape, with: .color(tint.opacity(scheme == .dark ? 0.07 : 0.05)))
                    context.stroke(shape, with: .color(tint.opacity(0.28)), lineWidth: 1.2)
                }
                let linked = model.taskAreas.filter(\.linksWhiteboard).map(\.label)
                if !linked.isEmpty, let sketch = model.islands.first(where: {
                    $0.island?.islandType == NativeIslandCatalog.excalidraw.type
                }) {
                    let origin = model.viewport.toScreen(sketch.frame.origin)
                    let size = min(15, max(10, 15 * zoom))
                    let chip = Text("↔ " + linked.joined(separator: ", ")).font(.system(size: size, weight: .medium))
                        .foregroundColor(Glass.accent(scheme))
                    context.draw(chip, at: CGPoint(x: origin.x + max(6, 12 * zoom), y: origin.y - 4),
                                 anchor: .bottomLeading)
                }
            }

            ForEach(model.taskAreas) { area in
                AreaLabel(area: area, zoom: model.viewport.zoom, tint: Self.tint(area.status, scheme: scheme),
                          hitFrames: hitFrames)
                    .fixedSize()
                    .offset(x: screenRect(area).minX + max(6, 14 * model.viewport.zoom),
                            y: screenRect(area).minY + max(3, 6 * model.viewport.zoom))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Not hit-testable, so AppKit hands clicks to the gesture catcher below.
        .allowsHitTesting(false)
        .onChange(of: model.taskAreas.map(\.id)) { _, ids in hitFrames.keep(Set(ids)) }
    }

    private func screenRect(_ area: TaskArea) -> CGRect {
        let zoom = model.viewport.zoom
        var canvasOrigin = area.rect.origin
        if let drag = model.taskAreaDrag, drag.taskID == area.id {
            canvasOrigin.x += drag.offset.width
            canvasOrigin.y += drag.offset.height
        }
        let origin = model.viewport.toScreen(canvasOrigin)
        return CGRect(x: origin.x, y: origin.y, width: area.rect.width * zoom, height: area.rect.height * zoom)
    }

    static func tint(_ status: BoardTask.AreaStatus, scheme: ColorScheme) -> Color {
        switch status {
        case .running: Glass.accent(scheme)
        case .needsYou: .orange
        case .failed, .timedOut: .red
        case .done, .cancelled: Glass.ink3(scheme)
        }
    }
}

/// Never grows past its size at 100 %. Reports its frames into `hitFrames` for the gesture catcher.
private struct AreaLabel: View {
    let area: TaskArea
    let zoom: CGFloat
    let tint: Color
    let hitFrames: TaskAreaHitFrames
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let size = min(17, max(11, 17 * zoom))
        HStack(spacing: max(4, 8 * min(zoom, 1))) {
            (Text(area.label).font(.system(size: size, weight: .semibold)).foregroundColor(Glass.ink(scheme))
             + Text("  ·  " + area.status.rawValue).font(.system(size: size, weight: .medium)).foregroundColor(tint))
                .lineLimit(1)
            Image(systemName: "xmark")
                .font(.system(size: max(8, size * 0.62), weight: .bold))
                .foregroundStyle(Glass.ink3(scheme))
                .frame(width: size + 4, height: size + 4)
                .background(Circle().fill(Glass.ink3(scheme).opacity(0.12)))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TaskAreaHitFrames.space)) } action: {
                    hitFrames.closes[area.id] = $0
                }
                .accessibilityLabel("Close task \(area.label)")
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TaskAreaHitFrames.space)) } action: {
            hitFrames.labels[area.id] = $0
        }
    }
}
