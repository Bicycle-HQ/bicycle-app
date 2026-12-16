import Base
import SwiftUI

@MainActor
@Observable
final class ControlPointerStore {
    static let shared = ControlPointerStore()

    struct Lit: Equatable {
        let key: String
        let id: UUID
    }

    var frames: [String: CGRect] = [:]
    /// Only the owner clears a frame: a rebuilt view's old `onDisappear` could delete the new one's frame.
    @ObservationIgnored private var owners: [String: UUID] = [:]
    private(set) var lit: Lit?

    static let hold: Duration = .milliseconds(2600)
    static let retryFor: Duration = .seconds(1)
    static let retryEvery: Duration = .milliseconds(100)

    func report(_ key: String, frame: CGRect, owner: UUID) {
        frames[key] = frame
        if owners[key] != owner {
            Trace.line("pointer target registered key=\(key) frame=\(Self.describe(frame))")
        }
        owners[key] = owner
    }

    func clear(_ key: String, owner: UUID) {
        guard owners[key] == owner else { return }
        frames[key] = nil
        owners[key] = nil
        Trace.line("pointer target cleared key=\(key)")
    }

    private static func describe(_ frame: CGRect) -> String {
        "(\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height)))"
    }

    private func missing(_ key: String) -> String? {
        guard let frame = frames[key] else { return "no_frame" }
        return frame.width > 0 ? nil : "zero_width"
    }

    /// False when the control is not on screen; a control with no frame yet is retried for up to `retryFor`.
    func point(_ key: String) -> Bool {
        if missing(key) == nil {
            light(key)
            return true
        }
        Task { @MainActor in
            let started = Date()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Self.retryFor)
            while clock.now < deadline {
                try? await Task.sleep(for: Self.retryEvery)
                if self.missing(key) == nil {
                    self.light(key)
                    Trace.line("pointer shown after retry key=\(key)"
                               + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                    return
                }
            }
            Trace.line("pointer not shown key=\(key) reason=\(self.missing(key) ?? "none")")
        }
        return false
    }

    private func light(_ key: String) {
        let mark = Lit(key: key, id: UUID())
        withAnimation(.easeOut(duration: 0.25)) { lit = mark }
        Task { @MainActor in
            try? await Task.sleep(for: Self.hold)
            guard self.lit == mark else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.lit = nil }
        }
    }

    /// Called once at launch.
    static func install() {
        ControlPointer.point = { shared.point($0) }
    }
}

extension View {
    func controlPointerTarget(_ key: String) -> some View {
        modifier(ControlPointerTarget(key: key))
    }
}

/// A control re-made with `.id` must carry this modifier inside that `.id`, or the old view's `onDisappear` clears the new frame.
private struct ControlPointerTarget: ViewModifier {
    let key: String
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { geometry in
                Color.clear
                    .onAppear {
                        ControlPointerStore.shared.report(key, frame: geometry.frame(in: .global), owner: token)
                    }
                    .onChange(of: geometry.frame(in: .global)) { _, frame in
                        ControlPointerStore.shared.report(key, frame: frame, owner: token)
                    }
                    .onDisappear { ControlPointerStore.shared.clear(key, owner: token) }
            }
        )
    }
}

/// Takes no clicks.
struct ControlPointerOverlay: View {
    private var store: ControlPointerStore { ControlPointerStore.shared }
    @State private var pulse = false

    var body: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            if let lit = store.lit, let frame = store.frames[lit.key] {
                let ring = Self.ringSize(for: frame)
                // A capsule with equal sides is a circle, so one shape covers both.
                Capsule()
                    .stroke(Color.red, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .shadow(color: .red.opacity(0.8), radius: 6)
                    .shadow(color: .red.opacity(0.4), radius: 14)
                    .frame(width: ring.width, height: ring.height)
                    .scaleEffect(pulse ? 1.06 : 0.96)
                    .position(x: frame.midX - origin.x, y: frame.midY - origin.y)
                    .transition(.scale(scale: 1.6).combined(with: .opacity))
                    .id(lit.id)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) { pulse.toggle() }
                    }
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }

    static let ringPadding: CGFloat = 11
    static let capsuleAspect: CGFloat = 1.3

    static func ringSize(for frame: CGRect) -> CGSize {
        if frame.width > frame.height * capsuleAspect {
            return CGSize(width: frame.width + ringPadding * 2,
                          height: frame.height + ringPadding * 2)
        }
        let side = max(frame.width, frame.height) + ringPadding * 2
        return CGSize(width: side, height: side)
    }
}
