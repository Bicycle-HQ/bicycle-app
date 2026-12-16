import SwiftUI

/// Never shown during the feature segments; gone once the walkthrough starts.
struct ReplayReadyCallToAction: View {
    let boardID: UUID

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let opening = model.guideTourV2.replayCTAState(on: boardID) {
            VStack(spacing: Space.xl) {
                Text(opening ? GuideTourV2.replayOpeningTitle : GuideTourV2.replayReadyTitle)
                    .font(Typography.proseHead)
                    .foregroundStyle(Glass.ink(scheme))
                Text(opening ? "The replay board opens now."
                     : "Your chat is replayed on its own board, the way Bicycle would show it.")
                    .font(Typography.prose)
                    .foregroundStyle(Glass.ink2(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if opening {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await model.guideTourV2.replayCTAPressed(boardID: boardID) }
                    } label: {
                        Label("Show me", systemImage: "play.fill")
                            .font(Typography.paneTitle)
                            .foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, Space.xxxl)
                            .frame(height: 48)
                            .background(Color.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Start the walkthrough of your replay")
                    .accessibilityLabel("Show me the replay")
                }
            }
            .padding(Space.xxxl)
            .frame(maxWidth: 420)
            .glassPanel(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.2), radius: 20, y: 6)
            .padding(Space.xxl)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }
}
