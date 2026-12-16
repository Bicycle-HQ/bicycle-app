import AppKit
import Base
import Runtime
import Stage
import Work
import SwiftUI

/// One row, so none of the top-right controls can land on another.
struct TopRightCluster: View {
    @Environment(AppModel.self) private var model

    /// The sidebar toggle's insets, mirrored, so the corners line up.
    static let inset: CGFloat = 20
    static let buttonTop: CGFloat = 18

    var body: some View {
        HStack(spacing: Space.md) {
            CameraOnIndicator(router: model.cameraRouter)
            if let board = model.selectedBoard {
                // The pointer target sits inside `.id` so each board's button reports with its own token.
                NewBriefButton(boardID: board.id)
                    .controlPointerTarget(ControlPointer.docButton)
                    .id(board.id)
                NewBrowserTabButton(boardID: board.id)
                    .controlPointerTarget(ControlPointer.browserButton)
                if !board.cwd.isEmpty {
                    TerminalButton(boardID: board.id)
                        .id("terminal-\(board.id.uuidString)")
                }
            }
            if let board = model.selectedBoard {
                LaserButton(boardID: board.id)
                    .controlPointerTarget(ControlPointer.laserButton)
                    // Clear Board replaces the coordinator but keeps the board ID, so replace the cached LaserSession too.
                    .id("\(board.id.uuidString)-\(model.manager.clearGeneration(for: board.id))")
            }
            if let board = model.selectedBoard, model.manager.hasFilesPanel(board) {
                FilesPanelButton(boardID: board.id)
                    .id("files-\(board.id.uuidString)")
            }
            DemoRecordingButton(recorder: model.demoRecorder)
            EmailFoundersButton()
                .controlPointerTarget(ControlPointer.emailFoundersButton)
        }
        .padding(.top, Self.buttonTop)
        .padding(.trailing, Self.inset)
    }
}

private struct FilesPanelButton: View {
    let boardID: UUID
    @AppStorage(FilesPanelStorage.collapsedKey) private var collapsed = true

    var body: some View {
        let files = BoardFilesRegistry.shared.model(for: boardID)
        let totals = files.totals
        Button {
            collapsed.toggle()
        } label: {
            Image(systemName: "plusminus")
                .overlay(alignment: .topTrailing) {
                    if totals.added + totals.removed > 0 {
                        Circle().fill(Palette.success).frame(width: 7, height: 7).offset(x: 5, y: -4)
                    }
                }
        }
        .buttonStyle(TopChromeButtonStyle())
        .keyboardShortcut("d", modifiers: [.command, .shift])
        .help((collapsed ? "Show changes" : "Hide changes")
              + (totals.added + totals.removed > 0 ? " · +\(totals.added) −\(totals.removed)" : "") + " (⇧⌘D)")
        .accessibilityLabel(collapsed ? "Show changes" : "Hide changes")

    }
}

/// A mail to the founders for bug reports.
struct EmailFoundersButton: View {
    static let url = URL(string: "mailto:marmik@usebicycle.app?subject=Bicycle%20bug%20report")!

    var body: some View {
        Button {
            Trace.line("email founders button pressed")
            NSWorkspace.shared.open(Self.url)
        } label: {
            Image(systemName: "envelope")
        }
        .buttonStyle(TopChromeButtonStyle())
        .help("Email founders")
        .accessibilityLabel("Email founders")
    }
}

/// Each finished stroke screenshots the Canvas window for a voice model that sees images.
private struct LaserButton: View {
    @Environment(AppModel.self) private var model
    let boardID: UUID
    /// Held here: the registry is not observable and can register after the first `body`, so a `body` read could stay nil.
    @State private var laser: LaserSession?

    var body: some View {
        let isOn = laser?.isOn ?? false
        Button {
            guard let laser = resolveLaser() else {
                Trace.line("laser button: no coordinator for board \(boardID)")
                return
            }
            // Without Screen Recording every stroke's screenshot fails, so ask first.
            if !laser.isOn {
                Task {
                    guard await PermissionAsks.shared.laserScreenRecording() else { return }
                    guard !laser.isOn else { return }
                    laser.setOn(true)
                    if !Self.voiceSeesImages {
                        model.manager.notifications.post(sessionLabel: "Laser", kind: .error,
                                                         detail: "The voice model cannot see the laser marks.")
                    }
                }
                return
            }
            laser.setOn(!laser.isOn)
        } label: {
            Label(isOn ? "Laser on" : "Laser", systemImage: "highlighter")
        }
        .buttonStyle(TopChromeButtonStyle(tint: isOn ? Palette.warning : nil))
        .help(isOn ? "Turn the laser off" : "Mark anything on the board for your next question")
        .accessibilityValue(isOn ? "On" : "Off")
        .onAppear { _ = resolveLaser() }
    }

    private func resolveLaser() -> LaserSession? {
        if laser == nil { laser = model.canvasRegistry.coordinator(for: boardID)?.laser }
        return laser
    }

    private static var voiceSeesImages: Bool {
        let settings = AppSettings.current
        return VoiceImageModels.voiceSeesImages(onBicycleCloud: settings.usesBicycleVoice,
                                                bicycleDeclares: BicycleVoiceCapabilities.declaredVoiceImages,
                                                list: settings.voiceImageModels, model: settings.voiceModelID)
    }
}

private struct NewBriefButton: View {
    @Environment(AppModel.self) private var model
    let boardID: UUID

    var body: some View {
        Button {
            let kind = DocumentKind.brief
            model.canvasRegistry.coordinator(for: boardID)?
                .mintEditable(kind: kind, title: kind.displayName, cause: "menu")
        } label: {
            Label("New doc", systemImage: "plus")
        }
        .buttonStyle(TopChromeButtonStyle(shape: .capsule))
        .help("Start a new doc on this board")
    }
}

private struct NewBrowserTabButton: View {
    @Environment(AppModel.self) private var model
    let boardID: UUID

    var body: some View {
        Button {
            try? model.canvasRegistry.coordinator(for: boardID)?.revealBrowserTab()
        } label: {
            Label("New browser tab", systemImage: "globe")
        }
        .buttonStyle(TopChromeButtonStyle())
        .help("Open a browser tab on this board")
    }
}

/// Shows or hides the board's own terminal panel.
private struct TerminalButton: View {
    @AppStorage private var shown: Bool

    init(boardID: UUID) {
        _shown = AppStorage(wrappedValue: false, BoardPaneStorage.terminalShownKey(boardID: boardID))
    }

    var body: some View {
        Button {
            Trace.line("terminal button pressed")
            shown.toggle()
        } label: {
            Label(shown ? "Hide terminal" : "Show terminal", systemImage: "terminal")
        }
        .buttonStyle(TopChromeButtonStyle())
        .help((shown ? "Hide" : "Show") + " this board's terminal")
    }
}

struct TopChromeButtonStyle: ButtonStyle {
    enum Shape { case circle, capsule }

    var shape: Shape = .circle
    var tint: Color?

    static let size: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        TopChromeButton(configuration: configuration, shape: shape, tint: tint)
    }
}

private struct TopChromeButton: View {
    let configuration: ButtonStyleConfiguration
    let shape: TopChromeButtonStyle.Shape
    let tint: Color?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        surface
            .opacity(isEnabled ? 1 : 0.5)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.18), value: hovering)
            .animation(.easeOut(duration: 0.18), value: configuration.isPressed)
    }

    @ViewBuilder
    private var surface: some View {
        switch shape {
        case .circle:
            label
                .labelStyle(.iconOnly)
                .frame(width: TopChromeButtonStyle.size, height: TopChromeButtonStyle.size)
                .background(hover, in: Circle())
                .glassSurface(Circle(), tint: Glass.panel(scheme), edge: Glass.edge(scheme))
                .contentShape(Circle())
        case .capsule:
            label
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, Space.xxl)
                .frame(height: TopChromeButtonStyle.size)
                .background(hover, in: Capsule())
                .glassSurface(Capsule(), tint: Glass.panel(scheme), edge: Glass.edge(scheme))
                .contentShape(Capsule())
        }
    }

    private var label: some View {
        configuration.label
            .font(shape == .circle ? Typography.title : Typography.prose.weight(.medium))
            .foregroundStyle(tint ?? Glass.ink(scheme))
    }

    private var hover: Color {
        hovering && isEnabled ? Glass.chip(scheme) : .clear
    }
}
