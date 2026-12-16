import AppKit
import Base
import SwiftUI
import Work

// A native island, so the picker is the onboarding view itself, not a web copy.

@MainActor
@Observable
final class GuideFirstBoardModel {
    let agents: [HarnessID]
    let sessions: FirstBoardSessions
    var picked: GuideTour.Choice?

    var onChoice: (GuideTour.Choice) -> Void = { _ in }

    var replayBoardName: String?
    var onBackToReplay: () -> Void = {}
    var folder: String?

    init(agents: [HarnessID], sessions: FirstBoardSessions) {
        self.agents = agents
        self.sessions = sessions
    }
}

struct GuideFirstBoardIsland: View {
    let model: GuideFirstBoardModel?
    @Environment(\.colorScheme) private var scheme

    private var palette: CardPalette { scheme == .dark ? .dark : .light }

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                Text("The tour has ended. Start a board from the sidebar.")
                    .font(RideFont.sans(13))
                    .foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environment(\.cardPalette, palette)
    }

    private func content(_ model: GuideFirstBoardModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let name = model.replayBoardName { backToReplay(model, name: name) }
                picker(model)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func picker(_ model: GuideFirstBoardModel) -> some View {
        RideHeading(eyebrow: "Next", title: "Your first board",
                    lead: model.folder.map { "In \($0): carry on with one of your chats there, or start fresh." }
                        ?? "Start something new, or continue where you left off.")
            .padding(.top, 4)
        FirstBoardPicker(
            newSessionSelected: model.picked.map { if case .newSession = $0 { true } else { false } } ?? false,
            folderSelected: model.picked.map { if case .folder = $0 { true } else { false } } ?? false,
            folderDetail: model.folder.map { "Chosen: \($0). Choose another" } ?? "Choose a folder Bicycle will work in",
            newSessionDetail: model.folder.map { "A fresh board in \($0)" } ?? "A fresh board in Bicycle's own workspace",
            agents: model.agents,
            sessions: model.sessions,
            selectedSession: model.picked.flatMap { if case let .session(s) = $0 { s } else { nil } },
            onNewSession: { model.onChoice(.newSession) },
            onFolder: { model.onChoice(.folder) },
            onFilter: { model.sessions.filter = $0 },
            onSession: { model.onChoice(.session($0)) }
        ) { EmptyView() }
    }

    private func backToReplay(_ model: GuideFirstBoardModel, name: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Your replay").font(RideFont.sans(13, .semibold)).foregroundStyle(palette.ink)
                Text("On the board \u{201C}\(name)\u{201D} in the sidebar.")
                    .font(RideFont.sans(12)).foregroundStyle(palette.muted)
            }
            Spacer(minLength: 8)
            Button("Back to the replay") { model.onBackToReplay() }
                .buttonStyle(RideButtonStyle(kind: .primary, small: true))
                .fixedSize()
        }
    }
}
