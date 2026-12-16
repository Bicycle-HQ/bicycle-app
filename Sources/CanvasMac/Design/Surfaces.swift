import SwiftUI

extension View {
    func cardSurface() -> some View {
        padding(Space.xl)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: Space.md))
    }

    /// Recedes; does not assert.
    func paneSurface() -> some View {
        padding(Space.lg)
            .background(.quaternary.opacity(0.12))
    }

    /// Font, leading and measure travel together: `lineSpacing` is a view modifier and cannot live on a `Font`.
    func prose() -> some View {
        font(Typography.prose)
            .lineSpacing(5)
            .frame(maxWidth: 560, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    func statusPill(_ tint: Color) -> some View {
        font(Typography.labelSmall.weight(.medium))
            .padding(.horizontal, Space.sm)
            .padding(.vertical, Space.xxs)
            .background(tint.opacity(0.12), in: Capsule())
    }
}
