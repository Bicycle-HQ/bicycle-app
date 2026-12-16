import SwiftUI

struct VoiceCaption: View {
    let speaker: String
    let text: String
    let speaking: Bool

    static let maxWidth: CGFloat = 720

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        WidthCap(maxWidth: Self.maxWidth) {
            HStack(spacing: Space.lg) {
                VoiceWave(animated: speaking && !reduceMotion)
                Text(speaker)
                    .font(Typography.prose.weight(.medium))
                    .foregroundStyle(Glass.ink2(scheme))
                    .fixedSize()
                Text(text)
                    .font(Typography.prose)
                    .foregroundStyle(Glass.ink(scheme))
                    .lineLimit(2)
                    .truncationMode(.head)
            }
            .padding(.horizontal, Space.xxl + Space.xxs)
            .padding(.vertical, Space.lg)
            .fixedSize(horizontal: false, vertical: true)
            .glassPanel(Capsule())
        }
        .accessibilityElement(children: .combine)
    }
}

/// `.frame(maxWidth:)` would fill the offered width and stretch the pill across the window.
private struct WidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = min(proposal.width ?? maxWidth, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

private struct VoiceWave: View {
    let animated: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animated)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { index in
                    let phase = (t / 1.1 + Double(index) * 0.15).truncatingRemainder(dividingBy: 1)
                    let height = animated ? 4 + 10 * (0.5 - 0.5 * cos(phase * 2 * .pi)) : 8
                    Capsule()
                        .fill(Glass.ink(scheme))
                        .frame(width: 3, height: height)
                }
            }
            .frame(height: 14)
        }
        .accessibilityHidden(true)
    }
}
