import Base
import Stage
import SwiftUI

/// Never touches `CanvasDocument`: gestures go to `IslandFrameController` in canvas points, so a drag does not write on every mouse-move.
/// The host container's local origin must be the viewport's screen origin (the `CanvasViewport.toScreen` contract).
struct IslandChromeView<Content: View>: View {
    let object: CanvasObject
    let viewport: CanvasViewport
    let controller: IslandFrameController
    /// False hides the remove button: a default island cannot be removed (the next open would mint an empty replacement).
    var canRemove: Bool = false
    /// Called after the person confirms; this view owns the confirmation, the caller the deletion.
    var onRemove: () -> Void = {}
    /// Set on an island that presents a run but is not the run's live working island.
    var onShowRun: (() -> Void)?
    var onShowBrief: (() -> Void)?
    var isPresented = false
    var onTogglePresentation: () -> Void = {}
    /// Screen points; 0 while the name is lifted above the frame.
    var onTitleBarHeight: ((Double) -> Void)?
    @ViewBuilder var content: () -> Content

    /// `@State`, not computed: `IslandFrameController` is not `@Observable`, and only this view's gestures change it.
    @State private var liveFrame: BoardRect?

    /// A confirmation, not undo: removal deletes journaled work and the canvas has no undo stack.
    @State private var confirmingRemoval = false

    @Environment(\.colorScheme) private var scheme

    private var minimized: Bool { object.island?.minimized ?? false }

    /// Canvas units so it scales with the board, never below `Space.sm` on screen.
    private var cardShape: AnyShape {
        if minimized { return AnyShape(Capsule()) }
        let radius = max(Space.sm, Glass.islandRadius * viewport.zoom)
        return AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// Zoomed out, the in-frame bar truncates the name and its buttons are misclick targets, so the name is drawn above. Never while minimized.
    private var lifted: Bool {
        !minimized && viewport.zoom < IslandHostModel.placardZoomThreshold
    }
    private var label: String { object.label ?? "Island" }
    private var canvasFrame: BoardRect { liveFrame ?? object.frame }

    var body: some View {
        let screen = screenFrame

        VStack(alignment: .leading, spacing: 0) {
            if !lifted {
                titleBar
                    .onGeometryChange(for: Double.self) { Double($0.size.height) } action: { onTitleBarHeight?($0) }
            }
            if !minimized {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .frame(width: screen.width, height: minimized ? nil : screen.height)
        // The shadow is cast by a shape below the material, so it shows round the card and not through it.
        .clipShape(cardShape)
        .background(Glass.island(scheme), in: cardShape)
        .background(.ultraThinMaterial, in: cardShape)
        .background(
            cardShape
                .fill(Glass.island(scheme))
                .shadow(color: Glass.shadow, radius: 22 * min(viewport.zoom, 1), x: 0, y: 16 * min(viewport.zoom, 1))
        )
        .overlay(cardShape.stroke(Glass.edge(scheme), lineWidth: 1))
        .overlay(alignment: .topLeading) {
            if lifted { liftedLabel }
        }
        .overlay(alignment: .bottomTrailing) {
            if !minimized && !isPresented { resizeHandle }
        }
        .position(x: screen.midX, y: screen.midY)
        .onChange(of: lifted, initial: true) { _, isLifted in
            if isLifted { onTitleBarHeight?(0) }
        }
    }

    private var screenFrame: CGRect {
        let origin = viewport.toScreen(canvasFrame.origin)
        return CGRect(
            x: origin.x, y: origin.y,
            width: canvasFrame.width * viewport.zoom,
            height: canvasFrame.height * viewport.zoom
        )
    }

    /// One line, no wider than the card; the alignment guide lifts it clear of the frame's top edge.
    private var liftedLabel: some View {
        Text(label)
            .font(Typography.label)
            .lineLimit(1)
            .frame(maxWidth: screenFrame.width, alignment: .leading)
            .alignmentGuide(.top) { dimensions in dimensions[.bottom] + Space.xs }
            .contentShape(Rectangle())
            .gesture(dragGesture)
            .help("Drag to move")
    }

    // MARK: - Title bar

    private var titleBar: some View {
        HStack(spacing: Space.sm) {
            Image(systemName: "line.3.horizontal")
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)

            Text(label)
                .font(Typography.body.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if canRemove {
                Button {
                    confirmingRemoval = true
                } label: {
                    Image(systemName: "xmark")
                        .font(Typography.labelSmall)
                }
                .buttonStyle(.plain)
                .help("Remove this island")
            }

            if let onShowRun {
                Button("Show", action: onShowRun)
                    .font(Typography.labelSmall)
                    .buttonStyle(.plain)
                    .help("Watch what this agent is doing")
            }
            if let onShowBrief {
                Button("Brief", action: onShowBrief)
                    .font(Typography.labelSmall)
                    .buttonStyle(.plain)
                    .help("Open the brief sent to this agent")
            }
            Button(action: onTogglePresentation) {
                Image(systemName: isPresented ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(Typography.labelSmall)
            }
            .buttonStyle(.plain)
            .help(isPresented ? "Restore board view" : "Fill the board with this island")

            Button {
                controller.toggleMinimized(id: object.id)
            } label: {
                Image(systemName: minimized ? "arrow.up.left.and.arrow.down.right" : "minus")
                    .font(Typography.labelSmall)
            }
            .buttonStyle(.plain)
            .help(minimized ? "Restore" : "Minimize")
        }
        .padding(.horizontal, Space.xxl)
        .padding(.top, Space.xl)
        .padding(.bottom, Space.sm)
        .contentShape(Rectangle())
        .gesture(dragGesture, including: isPresented ? .subviews : .all)
        .help(isPresented ? "" : "Drag to move")
        // A `Button` consumes its click before the bar's `DragGesture`, so the remove button needs no gesture exclusion.
        .confirmationDialog(
            "Remove \(label)?",
            isPresented: $confirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { onRemove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the island and every arrow that touched it. It cannot be undone.")
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .local)
            .onChanged { value in
                if liveFrame == nil { controller.beginDrag(id: object.id) }
                // The first point anchors the drag, so a point built from `translation` alone is equivalent to the true canvas position.
                let point = BoardPoint(x: value.translation.width / viewport.zoom,
                                     y: value.translation.height / viewport.zoom)
                controller.drag(to: point)
                liveFrame = controller.overlayFrame(for: object.id)
            }
            .onEnded { _ in
                controller.endDrag()
                liveFrame = nil
            }
    }

    // MARK: - Resize

    private var resizeHandle: some View {
        Image(systemName: "arrow.down.right")
            .font(Typography.labelSmall)
            .foregroundStyle(.secondary)
            .padding(Space.md)
            .contentShape(Rectangle())
            .gesture(resizeGesture)
            .help("Drag to resize")
    }

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .local)
            .onChanged { value in
                if liveFrame == nil { controller.beginResize(id: object.id, corner: .bottomRight) }
                // `resize(to:)` is not anchor-relative: it needs a genuine canvas point, the handle's start corner plus the translation.
                let point = BoardPoint(
                    x: object.frame.maxX + value.translation.width / viewport.zoom,
                    y: object.frame.maxY + value.translation.height / viewport.zoom
                )
                controller.resize(to: point)
                liveFrame = controller.overlayFrame(for: object.id)
            }
            .onEnded { _ in
                controller.endResize()
                liveFrame = nil
            }
    }
}
