import AppKit
import Observation
import Perceive
import SwiftUI

/// Two passes over five dots: eyes only (the eye map), then head turns (the head-tilt fallback). Escape cancels.
@MainActor
final class GazeCalibrationWindow: NSWindow {

    struct Result {
        let eyeDots: [GazeCalibration.Dot]
        let headDots: [GazeCalibration.Dot]
        var noFace = false
    }

    @Observable
    @MainActor
    final class Progress {
        let targets: [CGPoint]
        var index = 0
        var collecting = false
        var headPass = false
        var starting = true

        init(targets: [CGPoint]) { self.targets = targets }
    }

    /// The head pass is shorter: it only feeds the fallback.
    private static let settle: Duration = .milliseconds(900)
    private static let collect: Duration = .milliseconds(1300)
    private static let headSettle: Duration = .milliseconds(900)
    private static let headCollect: Duration = .milliseconds(800)
    private static let faceTimeout: Duration = .seconds(20)

    private let progress: Progress
    private var dots: [GazeCalibration.Dot]
    private var headDots: [GazeCalibration.Dot]
    private let onFinish: (Result?) -> Void
    private var sequence: Task<Void, Never>?
    private var keyMonitor: Any?
    private var finished = false
    private var faceSeen = false

    init(screen: NSScreen, onFinish: @escaping (Result?) -> Void) {
        let targets = GazeCalibration.dotTargets(in: CGRect(origin: .zero, size: screen.frame.size))
        progress = Progress(targets: targets)
        dots = targets.map { GazeCalibration.Dot(target: $0, samples: []) }
        headDots = dots
        self.onFinish = onFinish
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        isReleasedWhenClosed = false
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = NSHostingView(rootView: CalibrationDotsView(progress: progress))
    }

    override var canBecomeKey: Bool { true }

    func begin() {
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }  // Escape
            self?.cancel()
            return nil
        }
        sequence = Task { [weak self] in
            guard let self else { return }
            // The camera and Vision take seconds to warm up, so wait for the first face before dot 1.
            let deadline = ContinuousClock.now + Self.faceTimeout
            while !faceSeen {
                guard ContinuousClock.now < deadline else {
                    finish(Result(eyeDots: dots, headDots: headDots, noFace: true))
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
            }
            progress.starting = false
            for headPass in [false, true] {
                progress.headPass = headPass
                for index in progress.targets.indices {
                    progress.index = index
                    for _ in 0..<2 {
                        progress.collecting = false
                        try? await Task.sleep(for: headPass ? Self.headSettle : Self.settle)
                        guard !Task.isCancelled else { return }
                        progress.collecting = true
                        try? await Task.sleep(for: headPass ? Self.headCollect : Self.collect)
                        guard !Task.isCancelled else { return }
                        let collected = headPass ? headDots[index].samples : dots[index].samples
                        if !collected.isEmpty { break }
                    }
                }
            }
            progress.collecting = false
            finish(Result(eyeDots: dots, headDots: headDots))
        }
    }

    func receive(_ features: GazeFeatures?, at time: TimeInterval) {
        if features != nil { faceSeen = true }
        guard progress.collecting, let features, dots.indices.contains(progress.index) else { return }
        if progress.headPass {
            headDots[progress.index].samples.append(features)
        } else {
            dots[progress.index].samples.append(features)
        }
    }

    func cancel() {
        sequence?.cancel()
        finish(nil)
    }

    private func finish(_ result: Result?) {
        guard !finished else { return }
        finished = true
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        orderOut(nil)
        onFinish(result)
    }
}

private struct CalibrationDotsView: View {
    let progress: GazeCalibrationWindow.Progress

    var body: some View {
        ZStack {
            Color.black.opacity(0.82)
            if progress.starting {
                Text("Starting camera…")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
            } else {
                VStack(spacing: Space.sm) {
                    Text(progress.headPass ? "Now turn your head to point your nose at each dot"
                                           : "Look at each dot until it moves on")
                        .font(.title2.weight(.semibold))
                    Text((progress.headPass ? "Head pass. " : "Keep your head still. ")
                         + "Dot \(progress.index + 1) of \(progress.targets.count). Esc to cancel.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 72)
                if progress.targets.indices.contains(progress.index) {
                    Circle()
                        .fill(progress.collecting ? Color.green : Color.white)
                        .frame(width: progress.collecting ? 14 : 28, height: progress.collecting ? 14 : 28)
                        .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 2).frame(width: 44, height: 44))
                        .position(progress.targets[progress.index])
                        .animation(.easeInOut(duration: 0.25), value: progress.collecting)
                        .animation(.easeInOut(duration: 0.35), value: progress.index)
                }
            }
        }
        .ignoresSafeArea()
    }
}
