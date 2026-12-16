import AppKit
import Base
import Foundation
import Observation
import Perceive
import Stage

/// Acts only while tracking is on, Canvas is active and the board window is key; anything else is a look-away and stops at once. Frames never leave the Mac.
@MainActor
@Observable
final class CameraRouter {

    /// Off by default.
    var eyeScrollingEnabled: Bool {
        didSet {
            guard eyeScrollingEnabled != oldValue else { return }
            UserDefaults.standard.set(eyeScrollingEnabled, forKey: Self.enabledKey)
            if !eyeScrollingEnabled { stopTracking() }
        }
    }

    private(set) var isTracking = false
    private(set) var isCalibrating = false
    private(set) var cameraStatus: CameraStatus = .off
    private(set) var calibrationSummary: String?

    @ObservationIgnored var onRefusal: ((String) -> Void)?
    @ObservationIgnored var currentCanvas: (() -> (boardID: UUID, coordinator: BoardCanvasCoordinator)?)?

    private static let enabledKey = "eyeScrollingEnabled"

    @ObservationIgnored private let source = CameraSource(capture: AVCameraCapture())
    @ObservationIgnored private let runner: CameraFeatureRunner
    @ObservationIgnored private let gaze = GazeFeature()
    @ObservationIgnored private let store = GazeCalibrationStore()
    @ObservationIgnored private var intent = GazeIntent()
    @ObservationIgnored private var action: GazeIntent.Action = .none
    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var lastTick: TimeInterval?
    @ObservationIgnored private var pendingScroll: CGFloat = 0
    @ObservationIgnored private var canvasViews: [UUID: WeakView] = [:]
    @ObservationIgnored private var calibrationWindow: GazeCalibrationWindow?
    @ObservationIgnored private var trackedDisplay: String?
    @ObservationIgnored private var observers: [(NotificationCenter, any NSObjectProtocol)] = []

    private final class WeakView {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    init() {
        eyeScrollingEnabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? false
        runner = CameraFeatureRunner(source: source)
        source.onStatusChange = { [weak self] status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.cameraStatus = status
                    Trace.line("camera status \(status)")
                }
            }
        }
        observeSleepAndLock()
    }

    // MARK: - The canvas views

    func register(canvasView: NSView?, boardID: UUID) {
        if let canvasView { canvasViews[boardID] = WeakView(canvasView) } else { canvasViews[boardID] = nil }
    }

    // MARK: - Start and stop

    func toggleTracking() {
        if isTracking || isCalibrating { stopTracking() } else { startTracking() }
    }

    func startTracking() {
        guard eyeScrollingEnabled else {
            refuse("Eye scrolling is off. Turn it on in Settings ▸ Camera.")
            return
        }
        guard !isTracking, !isCalibrating else { return }
        guard let screen = canvasScreen() else {
            refuse(Self.noBoardWindow)
            return
        }
        let display = Self.displayKey(screen)
        guard let calibration = store.load(display: display) else {
            calibrate(thenTrack: true)
            return
        }
        trackedDisplay = display
        gaze.setCalibration(calibration, screen: CGRect(origin: .zero, size: screen.frame.size))
        gaze.onOutput = { [weak self] output in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(output) } }
        }
        gaze.onFeatures = nil
        runner.add(gaze)
        intent.reset()
        action = .none
        isTracking = true
        startTicking()
        Trace.line("gaze tracking on display=\(display) calibration: \(calibration.summary)")
    }

    func stopTracking() {
        if isCalibrating { cancelCalibration() }
        guard isTracking else { return }
        isTracking = false
        stopTicking()
        runner.remove(gaze)
        gaze.onOutput = nil
        intent.reset()
        action = .none
        Trace.line("gaze tracking off")
    }

    // MARK: - Calibration

    func calibrate(thenTrack: Bool = false) {
        guard !isCalibrating else { return }
        // A calibration for a display with no board window could never be used.
        guard let screen = canvasScreen() else {
            refuse(Self.noBoardWindow)
            return
        }
        let wasTracking = isTracking
        if wasTracking { stopTracking() }
        let display = Self.displayKey(screen)
        isCalibrating = true
        gaze.setCalibration(nil, screen: CGRect(origin: .zero, size: screen.frame.size))
        let window = GazeCalibrationWindow(screen: screen) { [weak self] result in
            self?.finishCalibration(result, display: display, thenTrack: thenTrack || wasTracking)
        }
        gaze.onFeatures = { [weak window] features, time in
            DispatchQueue.main.async { MainActor.assumeIsolated { window?.receive(features, at: time) } }
        }
        calibrationWindow = window
        runner.add(gaze)
        window.begin()
        Trace.line("gaze calibration started display=\(display)")
    }

    private func cancelCalibration() {
        calibrationWindow?.cancel()
    }

    private static let noBoardWindow = "Open a board in Bicycle first: eye scrolling works on the board's window."

    private func refuse(_ reason: String) {
        Trace.line("gaze refused — \(reason)")
        calibrationSummary = reason
        onRefusal?(reason)
    }

    private func finishCalibration(_ result: GazeCalibrationWindow.Result?, display: String, thenTrack: Bool) {
        calibrationWindow = nil
        isCalibrating = false
        gaze.onFeatures = nil
        runner.remove(gaze)
        guard let result else {
            Trace.line("gaze calibration cancelled")
            return
        }
        if result.noFace {
            calibrationSummary = "The camera did not see your face. Check the camera light and that your face is lit, then try again."
            Trace.line("gaze calibration failed — no face within 20 s")
            return
        }
        let dots = result.eyeDots
        let seen = dots.map { "\($0.samples.count)" }.joined(separator: ",")
            + " head pass " + result.headDots.map { "\($0.samples.count)" }.joined(separator: ",")
        guard let calibration = GazeCalibration.fit(dots, headDots: result.headDots) else {
            calibrationSummary = "Calibration failed: the camera did not see your face at enough dots."
            Trace.line("gaze calibration failed display=\(display) samples per dot=\(seen)")
            return
        }
        store.save(calibration, display: display)
        calibrationSummary = "Measured error: \(Int(calibration.meanHeldOutError.rounded())) pt on average."
        Trace.line("gaze calibration display=\(display) samples per dot=\(seen) \(calibration.summary)")
        if thenTrack { startTracking() }
    }

    // MARK: - Gaze to action

    private func handle(_ output: GazeFilter.Output) {
        guard isTracking else { return }
        guard let context = gazeContext() else {
            intent.reset()
            action = .none
            return
        }
        switch output {
        case let .gaze(sample):
            action = intent.update(sample.point.cgPoint, at: sample.time, layout: context.layout)
        case .away, .offScreen:
            intent.reset()
            action = .none
        }
    }

    private struct GazeContext {
        let layout: GazeIntent.Layout
        let coordinator: BoardCanvasCoordinator
    }

    private func gazeContext() -> GazeContext? {
        guard NSApp.isActive,
              let current = currentCanvas?(),
              let view = canvasViews[current.boardID]?.view,
              let window = view.window, window.isKeyWindow,
              let screen = window.screen,
              Self.displayKey(screen) == trackedDisplay
        else { return nil }
        let display = screen.frame
        let viewOnScreen = window.convertToScreen(view.convert(view.bounds, to: nil))
        let offset = CGPoint(x: viewOnScreen.minX - display.minX, y: display.maxY - viewOnScreen.maxY)
        let canvas = current.coordinator.canvas
        var island: CGRect?
        if let id = canvas.focusedIslandID, let object = canvas.islands.first(where: { $0.id == id }) {
            let frame = canvas.islandScreenFrame(object).cgRect.offsetBy(dx: offset.x, dy: offset.y)
            let visible = frame.intersection(CGRect(origin: offset, size: viewOnScreen.size))
            island = visible.isNull || visible.isEmpty ? nil : visible
        }
        return GazeContext(layout: .init(screen: CGRect(origin: .zero, size: display.size), island: island),
                           coordinator: current.coordinator)
    }

    // MARK: - Applying the action, 60 times a second

    private func startTicking() {
        stopTicking()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
        lastTick = nil
        pendingScroll = 0
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(lastTick.map { now - $0 } ?? 0, 0.05)
        lastTick = now
        guard dt > 0, action != .none else { return }
        // Re-checked: a scroll must not continue behind another app.
        guard let context = gazeContext() else {
            action = .none
            return
        }
        let canvas = context.coordinator.canvas
        switch action {
        case .none:
            return
        case let .scroll(direction, speed):
            guard let id = canvas.focusedIslandID else { return }
            pendingScroll += CGFloat(speed * dt) * (direction == .down ? 1 : -1)
            let whole = pendingScroll.rounded(.towardZero)
            guard whole != 0 else { return }
            pendingScroll -= whole
            let host = context.coordinator.host(for: id)
            guard host.state == .ready else { return }
            host.send(.scrollBy(dy: Double(whole)))
        case let .pan(dx, dy, speed):
            let step = CGFloat(speed * dt)
            if canvas.focusedIslandID != nil { Trace.line("gaze pan at the screen edge — unfocusing the island") }
            canvas.gazePan(by: BoardSize(width: CGFloat(dx) * step, height: CGFloat(dy) * step))
        }
    }

    // MARK: - Displays

    private func canvasScreen() -> NSScreen? {
        if let current = currentCanvas?(), let screen = canvasViews[current.boardID]?.view?.window?.screen {
            return screen
        }
        return NSApp.mainWindow?.screen ?? NSApp.keyWindow?.screen
    }

    /// Id plus size, so a different monitor on the same port does not reuse a calibration.
    static func displayKey(_ screen: NSScreen) -> String {
        let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        return "\(number)-\(Int(screen.frame.width))x\(Int(screen.frame.height))"
    }

    // MARK: - Sleep and lock

    private func observeSleepAndLock() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let pairs: [(NotificationCenter, Notification.Name, @Sendable (CameraSource) -> Void)] = [
            (workspace, NSWorkspace.willSleepNotification, { $0.pause(.systemSleep) }),
            (workspace, NSWorkspace.didWakeNotification, { $0.resume(.systemSleep) }),
            (workspace, NSWorkspace.screensDidSleepNotification, { $0.pause(.displaySleep) }),
            (workspace, NSWorkspace.screensDidWakeNotification, { $0.resume(.displaySleep) }),
            (distributed, Notification.Name("com.apple.screenIsLocked"), { $0.pause(.screenLocked) }),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), { $0.resume(.screenLocked) }),
        ]
        for (center, name, act) in pairs {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [source] _ in act(source) }
            observers.append((center, token))
        }
    }
}
