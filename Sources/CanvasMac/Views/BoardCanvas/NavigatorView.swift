import Base
import Stage
import SwiftUI

/// Rebuilt from the canvas model on every render, from one `NavigatorModel` projection.
struct NavigatorView: View {
    @Bindable private var model: BaseCanvasModel
    @Binding private var isCollapsed: Bool

    private let minimapSize = CGSize(width: 184, height: 112)

    init(model: BaseCanvasModel, isCollapsed: Binding<Bool>) {
        self.model = model
        _isCollapsed = isCollapsed
    }

    var body: some View {
        let navigator = NavigatorModel(
            islands: model.islands,
            viewport: model.viewport,
            viewportSize: model.viewportSize,
            minimapSize: BoardSize(minimapSize),
            areas: model.taskAreas
        )

        Group {
            if isCollapsed {
                Button {
                    isCollapsed = false
                } label: {
                    Label("Show navigator", systemImage: "map")
                        .labelStyle(.iconOnly)
                        .padding(Space.sm)
                }
                .accessibilityLabel("Show navigator")
                .controlPointerTarget(ControlPointer.minimap)
            } else {
                VStack(alignment: .leading, spacing: Space.sm) {
                    HStack(spacing: Space.sm) {
                        Label("\(navigator.islandRects.count) islands", systemImage: "map")
                            .font(Typography.label)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Space.sm)
                        Button("Fit") { _ = model.fitAll() }
                            .font(Typography.label)
                            .disabled(navigator.islandRects.isEmpty || model.focusedIslandID != nil)
                        Button {
                            isCollapsed = true
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Collapse navigator")
                    }

                    minimap(navigator)
                        .controlPointerTarget(ControlPointer.minimap)

                    if !navigator.islandRects.isEmpty || !navigator.areaRects.isEmpty {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                // Each task, then its islands indented, then the board's own.
                                ForEach(navigator.areaRects, id: \.area.id) { entry in
                                    taskRow(entry.area)
                                    ForEach(islands(of: entry.area, in: navigator), id: \.id) { island in
                                        islandRow(island, indented: true)
                                    }
                                }
                                let board = boardIslands(navigator)
                                if !navigator.areaRects.isEmpty, !board.isEmpty {
                                    Text("Board")
                                        .font(Typography.label)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, Space.xs)
                                        .padding(.top, Space.xs)
                                }
                                ForEach(board, id: \.id) { island in
                                    islandRow(island, indented: false)
                                }
                            }
                        }
                        .frame(maxHeight: navigator.areaRects.isEmpty ? 108 : 180)
                    }
                }
                .frame(width: 208)
            }
        }
        .padding(Space.sm)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Space.md))
        .overlay {
            RoundedRectangle(cornerRadius: Space.md)
                .strokeBorder(.secondary.opacity(0.24))
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    // MARK: - Rows

    private func taskRow(_ area: TaskArea) -> some View {
        Button {
            Trace.line("map fit task=\(BoardTaskStore.traceID(area.id))")
            _ = model.fitArea(area.rect)
        } label: {
            HStack(spacing: Space.sm) {
                Circle()
                    .fill(Self.statusColor(area.status))
                    .frame(width: 7, height: 7)
                Text(area.label)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Text(area.status.rawValue)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(Typography.label)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.xxs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.focusedIslandID != nil)
        .accessibilityLabel("Show task \(area.title)")
    }

    private func islandRow(_ entry: NavigatorModel.Entry, indented: Bool) -> some View {
        Button {
            Trace.line("map fit island=\(entry.id)")
            _ = model.fit(entry.id)
        } label: {
            HStack(spacing: Space.sm) {
                Circle()
                    .fill(entry.id == model.selectedIslandID ? Color.accentColor : .secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(entry.label)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(Typography.label)
            .padding(.leading, indented ? Space.lg : Space.xs)
            .padding(.trailing, Space.xs)
            .padding(.vertical, Space.xxs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.focusedIslandID != nil)
        .accessibilityLabel("Show \(entry.label)")
    }

    private func islands(of area: TaskArea, in navigator: NavigatorModel) -> [NavigatorModel.Entry] {
        let ids = Set(area.islandIDs)
        return navigator.islandRects.filter { ids.contains($0.id) }
    }

    private func boardIslands(_ navigator: NavigatorModel) -> [NavigatorModel.Entry] {
        let tasked = Set(navigator.areaRects.flatMap(\.area.islandIDs))
        return navigator.islandRects.filter { !tasked.contains($0.id) }
    }

    static func statusColor(_ status: BoardTask.AreaStatus) -> Color {
        switch status {
        case .running: .accentColor
        case .needsYou: .orange
        case .failed, .timedOut: .red
        case .done, .cancelled: .secondary.opacity(0.55)
        }
    }

    private func minimap(_ navigator: NavigatorModel) -> some View {
        Canvas { context, _ in
            context.fill(Path(CGRect(origin: .zero, size: minimapSize)), with: .color(.secondary.opacity(0.08)))
            for entry in navigator.areaRects {
                let shape = Path(roundedRect: entry.rect.cgRect, cornerRadius: 3)
                let tint = Self.statusColor(entry.area.status)
                context.fill(shape, with: .color(tint.opacity(0.12)))
                context.stroke(shape, with: .color(tint.opacity(0.5)), lineWidth: 1)
            }
            for entry in navigator.islandRects {
                let selected = entry.id == model.selectedIslandID
                context.fill(
                    Path(roundedRect: entry.rect.cgRect, cornerRadius: 2),
                    with: .color(selected ? .accentColor.opacity(0.8) : .secondary.opacity(0.5))
                )
            }
            if navigator.viewportRect != .zero {
                context.stroke(
                    Path(navigator.viewportRect.cgRect),
                    with: .color(.primary.opacity(0.85)),
                    lineWidth: 1.5
                )
            }
        }
        .frame(width: minimapSize.width, height: minimapSize.height)
        .clipShape(RoundedRectangle(cornerRadius: Space.sm))
        .contentShape(Rectangle())
        // A zero-distance drag is also a click: press to centre, drag to move the viewport. The model clamps every step.
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    _ = model.centre(on: navigator.canvasPoint(forMinimapPoint: BoardPoint(value.location)))
                }
                .onEnded { value in
                    _ = model.centre(on: navigator.canvasPoint(forMinimapPoint: BoardPoint(value.location)))
                }
        )
        .accessibilityLabel("Board minimap")
        .accessibilityHint("Click or drag to move the board")
    }
}
