import AppKit
import Base
import Runtime
import SwiftUI
import Work

// One view, two callers: onboarding's last stop and the guide tour's closing island. Each says what is selected and what a click does.

@MainActor
@Observable
final class FirstBoardSessions {
    nonisolated static let count = 5

    private(set) var byAgent: [HarnessID: [RecentAgentSession]]?
    private(set) var count = FirstBoardSessions.count
    var filter: HarnessID?
    /// When set, these are shown instead.
    var only: [RecentAgentSession]?

    var shown: [RecentAgentSession]? {
        if let only { return filter.map { agent in only.filter { $0.harness == agent } } ?? only }
        guard let byAgent else { return nil }
        if let filter { return byAgent[filter] ?? [] }
        return RecentAgentSessions.newest(count, from: byAgent)
    }

    /// True until read.
    var hasAny: Bool { only.map { !$0.isEmpty } ?? byAgent?.values.contains { !$0.isEmpty } ?? true }

    var newest: RecentAgentSession? {
        byAgent.flatMap { RecentAgentSessions.newest(1, from: $0).first }
    }

    /// Reads off the main actor; with `folder`, only sessions that worked in it.
    func load(harnesses: Set<HarnessID>, inFolder folder: String? = nil, count: Int = FirstBoardSessions.count) async {
        let found = await OffPool.run {
            RecentAgentSessions.newestPerHarness(count, harnesses: harnesses, inFolder: folder)
        }
        self.count = count
        byAgent = found
    }
}

struct FirstBoardPicker<Between: View>: View {
    var newSessionSelected: Bool
    var folderSelected: Bool
    var folderDetail: String = "Choose a folder Bicycle will work in"
    var folderHelp: String = ""
    var newSessionDetail: String = "A fresh board in Bicycle's own workspace"
    var agents: [HarnessID]
    @Bindable var sessions: FirstBoardSessions
    var selectedSession: RecentAgentSession?
    var onNewSession: () -> Void
    var onFolder: () -> Void
    var onFilter: (HarnessID?) -> Void
    var onSession: (RecentAgentSession) -> Void
    @ViewBuilder var between: () -> Between

    @Environment(\.cardPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                FirstBoardCard(selected: newSessionSelected, height: 74, choose: onNewSession) {
                    FirstBoardActionBody(symbol: "plus", title: "Start a new session", detail: newSessionDetail)
                }
                FirstBoardCard(selected: folderSelected, height: 74, choose: onFolder) {
                    FirstBoardActionBody(symbol: "folder", title: "Start a board in a folder", detail: folderDetail)
                }
                .help(folderHelp)
            }
            .fixedSize(horizontal: false, vertical: true)
            between()
            if sessions.hasAny {
                sessionsHeader.padding(.top, 6)
                if let shown = sessions.shown, shown.isEmpty, let filter = sessions.filter {
                    emptyAgentBox(filter)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                              alignment: .leading, spacing: 10) {
                        if let shown = sessions.shown {
                            ForEach(shown) { sessionCard($0) }
                        } else {
                            ForEach(0..<2, id: \.self) { _ in SessionCardPlaceholder() }
                        }
                    }
                }
            }
        }
    }

    private var sessionsHeader: some View {
        let heading = Text("Continue where you left off")
            .font(RideFont.sans(14, .semibold))
            .foregroundStyle(palette.ink)
            .fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                heading
                Spacer(minLength: 0)
                agentChips
            }
            VStack(alignment: .leading, spacing: 8) {
                heading
                agentChips
            }
        }
    }

    /// No counts: counting would mean reading every session.
    private var agentChips: some View {
        HStack(spacing: 4) {
            sessionChip(selected: sessions.filter == nil, choose: { onFilter(nil) }) {
                Text("All")
            }
            ForEach(agents, id: \.self) { harness in
                sessionChip(selected: sessions.filter == harness, choose: { onFilter(harness) }) {
                    AgentMark(harness: harness, size: 14)
                }
            }
        }
        .fixedSize()
    }

    private func sessionChip(selected: Bool, choose: @escaping () -> Void,
                             @ViewBuilder label: () -> some View) -> some View {
        Button(action: choose) {
            label()
                .font(RideFont.sans(13, .medium))
                .foregroundStyle(selected ? palette.blue : palette.body)
                .padding(.horizontal, 8)
                .frame(height: 30)
                .background(selected ? palette.blueSoft : palette.cardFill, in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? palette.blue : palette.line, lineWidth: selected ? 1.5 : 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func emptyAgentBox(_ harness: HarnessID) -> some View {
        Text("No \(AgentMark.name(harness)) sessions on this Mac yet.")
            .font(RideFont.sans(13))
            .foregroundStyle(palette.muted)
            .frame(maxWidth: .infinity, minHeight: 64)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    private func sessionCard(_ session: RecentAgentSession) -> some View {
        FirstBoardCard(selected: selectedSession == session, height: 72, vertical: 14, grows: false,
                       choose: { onSession(session) }) {
            VStack(alignment: .leading, spacing: 6) {
                Text(session.title)
                    .font(RideFont.sans(15, .semibold)).foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .help(session.title)
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    AgentMark(harness: session.harness, nameColor: palette.ink)
                    Text("·")
                    HStack(spacing: 3) {
                        Image(systemName: "folder")
                        Text(URL(fileURLWithPath: session.cwd).lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help(OnboardingFlow.tilde(session.cwd))
                    Text("·")
                    Text(FirstBoardPicker<EmptyView>.shortAge(session.lastActivity)).fixedSize()
                }
                .font(RideFont.sans(13))
                .foregroundStyle(palette.muted)
            }
        }
    }
}

extension FirstBoardPicker where Between == EmptyView {
    static func shortAge(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86400)d"
        }
    }
}

extension CardPalette {
    var cardFill: Color { isDark ? row : Color.white.opacity(0.94) }
}

/// `height` is the least it takes; with `grows` a card grows when its text needs the room.
struct FirstBoardCard<Content: View>: View {
    var selected: Bool
    var height: CGFloat
    var vertical: CGFloat = 12
    var grows: Bool = true
    var choose: () -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.cardPalette) private var palette

    var body: some View {
        Button(action: choose) {
            content()
                .padding(.horizontal, 12)
                .padding(.vertical, vertical)
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: grows ? nil : height, alignment: .topLeading)
                .background(selected ? palette.blueSoft : palette.cardFill,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? palette.blue : palette.line, lineWidth: selected ? 2 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct FirstBoardActionBody: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.cardPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(palette.blue)
                .frame(width: 40, height: 40)
                .background(palette.isDark ? Color.white.opacity(0.1) : .white,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.line, lineWidth: 1))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(RideFont.sans(13, .semibold)).foregroundStyle(palette.ink).lineLimit(1)
                Text(detail)
                    .font(RideFont.sans(12))
                    .foregroundStyle(palette.muted)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct AgentMark: View {
    let harness: HarnessID
    var size: CGFloat = 16
    /// Nil takes the surrounding text colour.
    var nameColor: Color?
    @Environment(\.cardPalette) private var palette

    private var tint: Color { Self.tint(harness, palette) }

    static func name(_ harness: HarnessID) -> String {
        OnboardingAgent.all.first { $0.id == harness }?.name ?? harness.rawValue
    }

    /// In dark mode the palette's ink, where near-black would vanish.
    static func tint(_ harness: HarnessID, _ palette: CardPalette) -> Color {
        if harness == .claude { return Color(hex: 0xD97757) }
        return palette.isDark ? palette.ink : Color(hex: 0x141A24)
    }

    var body: some View {
        let name = Self.name(harness)
        if let logo = AgentLogo.image(harness) {
            HStack(spacing: 4) {
                Image(nsImage: logo)
                    .resizable()
                    .renderingMode(.template)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .foregroundStyle(tint)
                Text(name).lineLimit(1).fixedSize()
                    .fontWeight(nameColor == nil ? nil : .medium)
                    .foregroundStyle(nameColor.map(AnyShapeStyle.init) ?? AnyShapeStyle(.foreground))
            }
            .help(name)
        } else {
            Text(name)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(palette.line.opacity(0.6), in: Capsule())
        }
    }
}

/// Sources and licenses are in the AgentLogos folder's README.
@MainActor
enum AgentLogo {
    private static var cache: [String: NSImage?] = [:]

    static func image(_ harness: HarnessID) -> NSImage? {
        if let hit = cache[harness.rawValue] { return hit }
        let url = CanvasResources.bundle.url(forResource: harness.rawValue, withExtension: "svg",
                                             subdirectory: "AgentLogos")
        let image = url.flatMap { NSImage(contentsOf: $0) }
        image?.isTemplate = true
        cache[harness.rawValue] = image
        return image
    }
}

struct SessionCardPlaceholder: View {
    @Environment(\.cardPalette) private var palette
    @State private var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 3).frame(height: 10)
            RoundedRectangle(cornerRadius: 3).frame(width: 90, height: 10)
            Spacer(minLength: 0)
            RoundedRectangle(cornerRadius: 3).frame(width: 120, height: 8)
        }
        .foregroundStyle(palette.line)
        .padding(.horizontal, 12)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 72, maxHeight: 72, alignment: .topLeading)
        .background(palette.row, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
        .opacity(dim ? 0.45 : 1)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
    }
}
