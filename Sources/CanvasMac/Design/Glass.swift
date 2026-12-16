import SwiftUI

// Values are the mockup's CSS tokens. Day or night follows the sky's clock, applied as the window's colour scheme.

enum Glass {
    /// The top-bar pill, the sidebar, the caption, the composer.
    static func panel(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(26, 30, 46, 0.58) : rgba(255, 255, 255, 0.38)
    }

    static func island(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(24, 28, 44, 0.62) : rgba(255, 255, 255, 0.70)
    }

    static func edge(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(255, 255, 255, 0.10) : rgba(255, 255, 255, 0.55)
    }

    static func bubble(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(30, 34, 50, 0.74) : rgba(255, 255, 255, 0.88)
    }

    static func mine(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(255, 255, 255, 0.14) : rgba(255, 255, 255, 0.40)
    }

    static func chip(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(255, 255, 255, 0.12) : rgba(23, 32, 47, 0.08)
    }

    static func pillOn(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(243, 245, 251, 1) : rgba(23, 32, 47, 1)
    }

    static func pillOnInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(21, 26, 40, 1) : rgba(255, 255, 255, 1)
    }

    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(243, 245, 251, 1) : rgba(23, 32, 47, 1)
    }

    static func ink2(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(243, 245, 251, 0.66) : rgba(23, 32, 47, 0.72)
    }

    static func ink3(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(243, 245, 251, 0.40) : rgba(23, 32, 47, 0.52)
    }

    static func line(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(243, 245, 251, 0.55) : rgba(23, 32, 47, 0.55)
    }

    /// The small square beside an island's name in the sidebar.
    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(159, 184, 255, 1) : rgba(58, 100, 200, 1)
    }

    /// A failure mark: muted brick red.
    static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(240, 146, 136, 1) : rgba(192, 84, 76, 1)
    }

    /// A waiting-on-you mark: muted amber.
    static func caution(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(240, 192, 122, 1) : rgba(196, 128, 48, 1)
    }

    /// The sky's scheme, not the system's, decides light or dark.
    static func codeSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(20, 23, 35, 1) : rgba(255, 255, 255, 1)
    }

    static func codeHeader(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? rgba(30, 34, 50, 1) : rgba(245, 246, 250, 1)
    }

    static let shadow = rgba(10, 16, 40, 0.35)

    static let islandRadius: CGFloat = 24

    private static func rgba(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Color {
        Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255, opacity: a)
    }
}

extension View {
    /// System thinnest material over the sky, the mockup's tint, and a hairline edge.
    func glassSurface<S: InsettableShape>(_ shape: S, tint: Color, edge: Color) -> some View {
        background(tint, in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(edge, lineWidth: 1))
    }
}

struct GlassPanel<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.glassSurface(shape, tint: Glass.panel(scheme), edge: Glass.edge(scheme))
    }
}

extension View {
    func glassPanel<S: InsettableShape>(_ shape: S) -> some View {
        modifier(GlassPanel(shape: shape))
    }
}
