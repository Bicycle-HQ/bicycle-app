import AppKit
import Base
import Observation
import SwiftUI

/// A floating panel, so it stays in front of the board and System Settings; macOS's own prompt shows once and may hide.
@MainActor
final class PermissionCard {
    static let shared = PermissionCard()

    enum Phase: Equatable {
        case asking
        case waiting
        /// Some macOS versions apply Screen Recording only after a relaunch.
        case relaunch
        case allowed
    }

    @MainActor
    @Observable
    final class Model {
        let kind: PermissionAsks.Kind
        var phase: Phase = .asking
        init(kind: PermissionAsks.Kind) { self.kind = kind }
    }

    private var model: Model?
    private var panel: NSPanel?
    private var answer: CheckedContinuation<Bool, Never>?
    private var pressedAt: Date?
    private var lastCheck: Bool?
    private var closedBy = "other"
    private var besideSettings = false
    private var placementTask: Task<Void, Never>?
    private var accessibilityObserver: NSObjectProtocol?

    /// A second ask while a card is up waits for that card to close.
    func present(_ kind: PermissionAsks.Kind) async -> Bool {
        while model != nil {
            try? await Task.sleep(for: .milliseconds(250))
        }
        if await Self.isGranted(kind, thorough: true) { return true }
        let model = Model(kind: kind)
        self.model = model
        pressedAt = nil
        lastCheck = false
        closedBy = "other"
        besideSettings = false
        Trace.line("permission card shown kind=\(kind.rawValue)")
        open(model)
        if kind == .accessibility { observeAccessibility(model) }
        let watch = Task { [weak self] in await self?.watch(model) }
        let granted = await withCheckedContinuation { answer = $0 }
        watch.cancel()
        close()
        Trace.line("permission card closed kind=\(kind.rawValue) granted=\(granted) by=\(closedBy)")
        if granted { PermissionAsks.shared.granted(kind) }
        return granted
    }

    // MARK: - Buttons

    /// A kind macOS has never asked about gets its own prompt too.
    fileprivate func openSettings() {
        guard let model else { return }
        let kind = model.kind
        pressedAt = Date()
        if model.phase == .asking {
            model.phase = .waiting
            Trace.line("permission card waiting kind=\(kind.rawValue)")
        }
        if model.phase == .waiting {
            besideSettings = true
            resize()
            followSettingsWindow()
        }
        let defaults = UserDefaults.standard
        switch kind {
        case .microphone:
            Task {
                if MacPermissions.microphoneStatus == .notDetermined {
                    await MacPermissions.requestMicrophone()
                    if MacPermissions.microphoneStatus == .authorized { return }
                }
                MacPermissions.openMicrophoneSettings()
            }
        case .notifications:
            Task {
                if await MacPermissions.notificationStatus() == .notDetermined {
                    await MacPermissions.requestNotifications()
                    if await Self.isGranted(.notifications, thorough: false) { return }
                }
                MacPermissions.openNotificationSettings()
            }
        case .accessibility:
            if !defaults.bool(forKey: PermissionAsks.Keys.accessibilityRequested) {
                defaults.set(true, forKey: PermissionAsks.Keys.accessibilityRequested)
                MacPermissions.requestAccessibility()
            }
            MacPermissions.openAccessibilitySettings()
        case .screenRecording:
            if !defaults.bool(forKey: PermissionAsks.Keys.screenRecordingAsked) {
                defaults.set(true, forKey: PermissionAsks.Keys.screenRecordingAsked)
                MacPermissions.requestScreenRecording()
            }
            MacPermissions.openScreenRecordingSettings()
        }
    }

    fileprivate func notNow() {
        closedBy = "not-now"
        finish(false)
    }

    fileprivate func relaunch() {
        Trace.line("permission card relaunch")
        // A tour in progress picks up with no prompt on the next launch.
        if let kind = model?.kind { GuideTourV2.markRelaunchExpected(kind: kind.rawValue) }
        let path = Bundle.main.bundlePath
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? process.run()
        NSApp.terminate(nil)
    }

    // MARK: - Watching

    private func watch(_ model: Model) async {
        while !Task.isCancelled, self.model === model {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self.model === model else { return }
            await check(model)
        }
    }

    private func check(_ model: Model) async {
        guard self.model === model, model.phase != .allowed else { return }
        var granted = await Self.isGranted(model.kind, thorough: false)
        if !granted, model.kind == .screenRecording,
           model.phase == .asking || model.phase == .waiting,
           let pressedAt, Date().timeIntervalSince(pressedAt) > 8 {
            granted = await MacPermissions.screenRecordingWorks()
            if !granted {
                model.phase = .relaunch
                resize()
            }
        }
        guard self.model === model, model.phase != .allowed else { return }
        if granted != lastCheck {
            lastCheck = granted
            Trace.line("permission card check kind=\(model.kind.rawValue) granted=\(granted)")
        }
        if granted {
            model.phase = .allowed
            resize()
            try? await Task.sleep(for: .milliseconds(1200))
            closedBy = "grant"
            finish(true)
        }
    }

    /// macOS updates the trust a moment after posting "com.apple.accessibility.api", so check again shortly after.
    private func observeAccessibility(_ model: Model) {
        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                for delay in [300, 1000] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    await self?.check(model)
                }
            }
        }
    }

    private func finish(_ granted: Bool) {
        guard let answer else { return }
        self.answer = nil
        model = nil
        answer.resume(returning: granted)
    }

    /// `thorough` asks ScreenCaptureKit itself: the Screen Recording preflight can read off after the grant.
    static func isGranted(_ kind: PermissionAsks.Kind, thorough: Bool) async -> Bool {
        switch kind {
        case .microphone:
            return MacPermissions.microphoneStatus == .authorized
        case .notifications:
            let status = await MacPermissions.notificationStatus()
            return status == .authorized || status == .provisional
        case .accessibility:
            // Asked fresh every time; nothing cached.
            return AXIsProcessTrusted()
        case .screenRecording:
            return thorough ? await MacPermissions.screenRecordingWorks() : MacPermissions.screenRecordingAllowed
        }
    }

    // MARK: - The panel

    private func open(_ model: Model) {
        let hosting = NSHostingView(rootView: PermissionCardView(model: model, card: self))
        hosting.layout()
        let size = hosting.fittingSize
        let panel = CardPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.panel = panel
        place(size)
        panel.orderFrontRegardless()
    }

    private func place(_ size: NSSize) {
        guard let panel else { return }
        let origin = besideSettings ? Self.originBesideSettings(size) : nil
        if let origin {
            panel.setFrame(NSRect(origin: origin, size: size), display: true)
            return
        }
        let screen = NSApp.mainWindow?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 24,
                              width: size.width, height: size.height), display: true)
    }

    private func followSettingsWindow() {
        placementTask?.cancel()
        placementTask = Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, self.panel != nil else { return }
                self.resize()
            }
        }
    }

    /// Window bounds need no Screen Recording permission.
    private static func originBesideSettings(_ size: NSSize) -> NSPoint? {
        let margin: CGFloat = 16
        guard let window = settingsWindowFrame() else {
            let screen = NSApp.mainWindow?.screen ?? NSScreen.main
            guard let frame = screen?.visibleFrame else { return nil }
            return NSPoint(x: frame.minX + 24, y: frame.maxY - size.height - 24)
        }
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: window.midX, y: window.midY)) }
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return nil }
        let top = min(window.maxY, visible.maxY) - size.height
        let y = max(visible.minY + margin, top)
        if visible.maxX - window.maxX >= size.width + 2 * margin {
            return NSPoint(x: window.maxX + margin, y: y)
        }
        if window.minX - visible.minX >= size.width + 2 * margin {
            return NSPoint(x: window.minX - margin - size.width, y: y)
        }
        return NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 24)
    }

    private static func settingsWindowFrame() -> NSRect? {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
            .map(\.processIdentifier))
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: CGRect?
        for info in list {
            let owner = info[kCGWindowOwnerName as String] as? String
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            guard owner == "System Settings" || (pid.map { pids.contains($0) } ?? false),
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  bounds.width > 100, bounds.height > 100 else { continue }
            if best.map({ $0.width * $0.height < bounds.width * bounds.height }) ?? true { best = bounds }
        }
        guard let best, let primary = NSScreen.screens.first else { return nil }
        // CG bounds are top-left origin from the primary screen's top.
        return NSRect(x: best.minX, y: primary.frame.maxY - best.maxY, width: best.width, height: best.height)
    }

    private func resize() {
        guard let panel, let hosting = panel.contentView as? NSHostingView<PermissionCardView> else { return }
        hosting.layout()
        place(hosting.fittingSize)
    }

    private func close() {
        placementTask?.cancel()
        placementTask = nil
        if let accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
        panel?.orderOut(nil)
        panel = nil
    }
}

/// Takes clicks without Bicycle coming forward.
private final class CardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

extension PermissionAsks.Kind {
    var settingsName: String {
        switch self {
        case .microphone: "Microphone"
        case .notifications: "Notifications"
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }

    var why: String {
        switch self {
        case .microphone: "So Bicycle can hear you."
        case .notifications: "So Bicycle can tell you when work finishes."
        case .accessibility: "So you can press Option to start and stop talking."
        case .screenRecording: "So the laser can point at what's on your screen."
        }
    }

    var whereToSwitch: String {
        switch self {
        case .accessibility, .screenRecording:
            "Find Bicycle in the list and switch it on. macOS will ask for Touch ID or your password."
        case .notifications: "Find Bicycle and turn on Allow notifications."
        case .microphone: "Find Bicycle in the list and switch it on."
        }
    }

    var symbol: String {
        switch self {
        case .microphone: "mic.fill"
        case .notifications: "bell.fill"
        case .accessibility: "option"
        case .screenRecording: "rectangle.dashed.badge.record"
        }
    }
}

struct PermissionCardView: View {
    let model: PermissionCard.Model
    let card: PermissionCard

    var body: some View {
        HStack(alignment: .top, spacing: Space.xl) {
            Image(systemName: model.phase == .allowed ? "checkmark" : model.kind.symbol)
                .font(Typography.title)
                .foregroundStyle(model.phase == .allowed ? Palette.success : Color.accentColor)
                .frame(width: 36, height: 36)
                .background((model.phase == .allowed ? Palette.success : Color.accentColor).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: Space.md))
            VStack(alignment: .leading, spacing: Space.md) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    HStack(spacing: Space.md) {
                        Text(title).font(Typography.prose.weight(.semibold))
                        if model.phase == .waiting {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Text(detail).font(Typography.body).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                buttons
            }
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.xl)
        .frame(width: 400, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Space.xl))
        .overlay(RoundedRectangle(cornerRadius: Space.xl).stroke(.quaternary))
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        switch model.phase {
        case .allowed: "✓ Allowed"
        case .waiting: "Turn on Bicycle"
        case .asking, .relaunch: "Allow \(model.kind.settingsName)"
        }
    }

    private var detail: String {
        switch model.phase {
        case .allowed: "\(model.kind.settingsName) is on for Bicycle."
        case .asking: model.kind.why + " Turn on Bicycle in System Settings."
        case .waiting: model.kind.whereToSwitch
        case .relaunch: "Quit and reopen Bicycle to finish."
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch model.phase {
        case .allowed:
            EmptyView()
        case .asking:
            HStack(spacing: Space.md) {
                Button("Open System Settings") { card.openSettings() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Not now") { card.notNow() }
                    .buttonStyle(.borderless)
                    .controlSize(.large)
            }
        case .waiting:
            HStack(spacing: Space.md) {
                Button("Open again") { card.openSettings() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Not now") { card.notNow() }
                    .buttonStyle(.borderless)
                    .controlSize(.large)
            }
        case .relaunch:
            HStack(spacing: Space.md) {
                Button("Quit and reopen") { card.relaunch() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Open System Settings") { card.openSettings() }
                    .buttonStyle(.borderless)
                    .controlSize(.large)
                Button("Not now") { card.notNow() }
                    .buttonStyle(.borderless)
                    .controlSize(.large)
            }
        }
    }
}
