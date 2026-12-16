import Base
import SwiftUI
import Work

/// One model per board for the app's life, so comments survive closing the panel.
@MainActor
final class BoardFilesRegistry {
    static let shared = BoardFilesRegistry()
    private var models: [UUID: BoardFilesModel] = [:]

    func model(for boardID: UUID) -> BoardFilesModel {
        if let model = models[boardID] { return model }
        let model = BoardFilesModel(boardID: boardID)
        models[boardID] = model
        return model
    }
}

enum FilesPanelStorage {
    static let collapsedKey = "filesPanelCollapsed"
    static let widthKey = "filesPanelWidth"
    static let minWidth: Double = 260
    static let maxWidth: Double = 900
}

extension EnvironmentValues {
    /// The changes panel's width as it is drawn, live while it is dragged.
    @Entry var filesPanelWidth: Double = 330
}

/// The canvas origin does not move when the panel opens, so no camera pan is needed.
struct BoardFilesDock<Content: View>: View {
    let board: Board
    @ViewBuilder let content: () -> Content

    @Environment(AppModel.self) private var app
    @AppStorage(FilesPanelStorage.collapsedKey) private var collapsed = true
    @AppStorage(FilesPanelStorage.widthKey) private var width: Double = 330
    /// The width while the edge is being dragged; written to storage on release,
    /// so a drag is not one defaults write and one diff relayout per frame.
    @State private var liveWidth: Double?
    @State private var dragStartWidth: Double?
    @State private var systemAppearance = SystemAppearance.shared

    private var files: BoardFilesModel { BoardFilesRegistry.shared.model(for: board.id) }

    private var liveRun: Bool {
        app.manager.lookups.runs.contains { $0.scope.boardID == board.id && !$0.state.isTerminal }
    }

    var body: some View {
        HStack(spacing: 0) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !collapsed {
                BoardFilesPanel(board: board, files: files, close: { collapsed = true })
                    // Code reads in the Mac's own light or dark, not the sky's.
                    .environment(\.colorScheme, systemAppearance.scheme)
                    .environment(\.filesPanelWidth, liveWidth ?? width)
                    .frame(width: liveWidth ?? width)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .leading) { resizeHandle }
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeOut(duration: Motion.base), value: collapsed)
        .onAppear {
            attach()
            files.setVisible(!collapsed)
        }
        .onDisappear { files.setVisible(false) }
        .onChange(of: collapsed) { _, now in files.setVisible(!now) }
        .onChange(of: board.cwd) { _, _ in attach() }
        .onChange(of: liveRun) { _, _ in attach() }
        .onChange(of: board.latestChangeRun) { _, _ in attach() }
    }

    private func attach() {
        files.attach(folder: board.cwd.isEmpty ? nil : board.cwd, liveRun: liveRun,
                     run: board.latestChangeRun)
    }

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 8)
            .contentShape(Rectangle())
            // Straddle the edge so the grab area is not only inside the panel.
            .offset(x: -4)
            .pointerStyle(.columnResize)
            .gesture(
                // Global space: the handle moves with the edge it drags, so a
                // local translation would chase itself and jitter.
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? width
                        if dragStartWidth == nil { dragStartWidth = width }
                        liveWidth = min(FilesPanelStorage.maxWidth,
                                        max(FilesPanelStorage.minWidth, start - value.translation.width))
                    }
                    .onEnded { _ in
                        if let liveWidth { width = liveWidth }
                        liveWidth = nil
                        dragStartWidth = nil
                    }
            )
            .accessibilityHidden(true)
    }
}

extension SessionManager {
    /// None on a board with no folder or on the default workspace folder.
    func hasFilesPanel(_ board: Board) -> Bool {
        !board.cwd.isEmpty && !isDefaultWorkspace(board.cwd)
    }
}

/// `preferredColorScheme` overrides the window's appearance, so read the system setting directly.
@MainActor @Observable
final class SystemAppearance {
    static let shared = SystemAppearance()
    private(set) var scheme: ColorScheme = SystemAppearance.read()

    private init() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { SystemAppearance.shared.scheme = SystemAppearance.read() }
        }
    }

    private static func read() -> ColorScheme {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .dark : .light
    }
}
