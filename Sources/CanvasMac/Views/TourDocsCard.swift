import SwiftUI

/// Stays, on any board, until closed.
struct TourDocsCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if model.guideTourV2.showsDocsCard {
            HStack(alignment: .top, spacing: Space.lg) {
                Image(systemName: "book")
                    .font(Typography.paneTitle)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("Read more in the docs")
                        .font(Typography.paneTitle)
                        .foregroundStyle(Glass.ink(scheme))
                    Text("How boards, islands and talking to Bicycle work. Also under Docs in the sidebar.")
                        .font(Typography.label)
                        .foregroundStyle(Glass.ink2(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        BicycleDocsLink.open(from: "tour_card")
                        model.guideTourV2.closeDocsCard(opened: true)
                    } label: {
                        Label(BicycleDocsLink.shown, systemImage: "arrow.up.right")
                            .font(Typography.label.weight(.semibold))
                            .foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, Space.xl)
                            .frame(height: 30)
                            .background(Color.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Open the Bicycle docs in your browser")
                    .accessibilityLabel("Open the Bicycle docs")
                }
                Button {
                    model.guideTourV2.closeDocsCard(opened: false)
                } label: {
                    Image(systemName: "xmark")
                        .font(Typography.labelSmall)
                        .foregroundStyle(Glass.ink3(scheme))
                        .padding(Space.xs)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close the docs card")
            }
            .padding(Space.xl)
            .frame(width: 300, alignment: .leading)
            .glassPanel(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
            .padding(.top, 74)
            .padding(.trailing, Space.xxl)
            .transition(.opacity.combined(with: .move(edge: .trailing)))
        }
    }
}
