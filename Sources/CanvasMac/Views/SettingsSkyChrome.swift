import AppKit
import SwiftUI

enum SettingsSky {
    static func title(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Glass.ink(.dark) : .white
    }

    static func subtitle(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Glass.ink2(.dark) : Color.white.opacity(0.88)
    }

    static let textShadow = Color(.sRGB, red: 20 / 255, green: 40 / 255, blue: 90 / 255, opacity: 0.25)

    static let cardShadow = Color(.sRGB, red: 20 / 255, green: 40 / 255, blue: 90 / 255, opacity: 0.10)

    static let ring = Color(.sRGB, red: 47 / 255, green: 111 / 255, blue: 228 / 255, opacity: 1)

    static func pill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.6)
    }

    static func field(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.45)
    }
}

extension View {
    func settingsGlassCard(radius: CGFloat = 12, tint: Color? = nil) -> some View {
        modifier(SettingsGlassCard(radius: radius, tint: tint))
    }
}

private struct SettingsGlassCard: ViewModifier {
    let radius: CGFloat
    let tint: Color?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(tint ?? Glass.island(scheme), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Glass.edge(scheme), lineWidth: 0.5))
            .shadow(color: SettingsSky.cardShadow, radius: 8, y: 4)
    }
}

/// A static gradient, not the Metal sky, so form text never sits over moving clouds and the window costs no GPU.
struct SettingsSkyBackground: View {
    var body: some View {
        let palette = SkyClock.shared.palette
        let cloud = Color(sky: palette.cloud)
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color(sky: palette.zenith), location: 0),
                    .init(color: Color(sky: palette.middle), location: 0.5),
                    .init(color: Color(sky: palette.horizon), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
            GeometryReader { geo in
                let size = geo.size
                glow(cloud, amount: Double(palette.cloudAmount) * 0.55)
                    .frame(width: size.width * 1.2, height: size.height * 0.6)
                    .position(x: size.width * 0.7, y: size.height * 0.3)
                glow(cloud, amount: Double(palette.cloudAmount) * 0.45)
                    .frame(width: size.width, height: size.height * 0.5)
                    .position(x: size.width * 0.25, y: size.height * 0.75)
            }
            if !palette.isDay { SettingsStars() }
        }
        .allowsHitTesting(false)
    }

    private func glow(_ color: Color, amount: Double) -> some View {
        EllipticalGradient(colors: [color.opacity(amount), color.opacity(0)], center: .center,
                           startRadiusFraction: 0, endRadiusFraction: 0.5)
    }
}

/// Placed by a hash so the field is the same on every draw.
private struct SettingsStars: View {
    var body: some View {
        Canvas { context, size in
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            func next() -> Double {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Double(seed >> 11) / Double(1 << 53)
            }
            for _ in 0..<90 {
                let x = next() * size.width
                let y = next() * size.height * 0.75
                let big = next() > 0.9
                let r = big ? 1.2 : 0.7
                let fade = 1 - y / (size.height * 0.75)
                let alpha = (0.35 + 0.45 * next()) * (0.3 + 0.7 * fade)
                context.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                             with: .color(.white.opacity(alpha)))
            }
        }
    }
}

struct SettingsSidebar: View {
    @Environment(SettingsRouter.self) private var router
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        @Bindable var router = router
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: Space.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Glass.ink3(scheme))
                TextField("Search", text: $router.query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(Glass.ink(scheme))
                if !router.query.isEmpty {
                    Button { router.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Glass.ink3(scheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, Space.md)
            .frame(height: 28)
            .background(SettingsSky.field(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, Space.xs)
            .padding(.bottom, Space.lg)

            row(.overview)
            Spacer().frame(height: Space.lg)
            row(.conversation)
            row(.islands)
            row(.notifications)
            row(.camera)
            row(.decisions)
            row(.agent)
            row(.connectedApps)
            row(.memory)
            Spacer().frame(height: Space.lg)
            row(.accounts)
            row(.permissions)
            row(.developer)
            // Shown or hidden live while this window is open.
            if DevMode.shared.isOn { row(.devMode) }
            Spacer(minLength: 0)
        }
        // Clear of the window buttons, which sit over the sidebar.
        .padding(.top, 46)
        .padding(.horizontal, Space.lg)
        .padding(.bottom, Space.xl)
        .frame(width: 210)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            Rectangle()
                .fill(Glass.panel(scheme))
                .background(.ultraThinMaterial)
                .overlay(alignment: .trailing) {
                    Rectangle().fill(Glass.edge(scheme)).frame(width: 0.5)
                }
                .ignoresSafeArea()
        }
    }

    private func row(_ page: SettingsPage) -> some View {
        let selected = router.query.isEmpty && router.page == page
        return Button { router.open(page) } label: {
            HStack(spacing: 9) {
                Image(systemName: page.systemImage)
                    .foregroundStyle(Glass.accent(scheme))
                    .frame(width: 18)
                Text(page.title)
                    .fontWeight(selected ? .semibold : .regular)
                    .foregroundStyle(Glass.ink(scheme))
                Spacer(minLength: 0)
            }
            .padding(.vertical, Space.sm)
            .padding(.horizontal, Space.lg)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(SettingsSky.pill(scheme))
                        .shadow(color: SettingsSky.cardShadow, radius: 1, y: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// SwiftUI resets the style mask and title bar after attaching content, so this reapplies on join, next run-loop turn, and every layout or key change.
struct TransparentTitlebarChrome: NSViewRepresentable {
    /// The board window leaves it to SwiftUI; changing it there could move controls below the bar.
    var extendsContent = true

    func makeNSView(context: Context) -> ChromeView { ChromeView(extendsContent: extendsContent) }
    func updateNSView(_ nsView: ChromeView, context: Context) { nsView.apply() }

    final class ChromeView: NSView {
        private let extendsContent: Bool

        init(extendsContent: Bool) {
            self.extendsContent = extendsContent
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            apply()
            DispatchQueue.main.async { [weak self] in self?.apply() }
            // AppKit drops selector observers when this view goes.
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowChanged(_:)), name: name, object: window)
            }
        }

        @objc private func windowChanged(_ note: Notification) { apply() }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let window else { return }
            if extendsContent, !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
        }
    }
}

struct SettingsTitlebarFade: View {
    /// The title bar's height on macOS 15.
    static let titlebarHeight: CGFloat = 28
    static let pageTop: CGFloat = titlebarHeight + 32

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.45),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .frame(height: Self.titlebarHeight + 22)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
