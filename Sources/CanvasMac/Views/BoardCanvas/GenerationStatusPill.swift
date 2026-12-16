import SwiftUI

struct GenerationStatusPill: View {
    let boardID: UUID

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let status = TurnLedgerModel.shared.generation(on: boardID) {
            HStack(spacing: Space.sm) {
                if reduceMotion {
                    Image(systemName: "sparkle")
                        .font(.system(size: 11))
                        .accessibilityHidden(true)
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                        .frame(width: 12, height: 12)
                        .accessibilityHidden(true)
                }
                Text(status.phase.text)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Glass.ink2(scheme))
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.sm)
            .glassPanel(Capsule())
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.phase.text)
            .accessibilityValue("In progress")
            .accessibilityIdentifier("generation-status-pill")
        }
    }
}
