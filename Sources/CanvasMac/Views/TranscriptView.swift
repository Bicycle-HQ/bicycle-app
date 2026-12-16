import AppKit
import Base
import Stage
import Work
import JournalKit
import SwiftUI

// Folded straight from the ledger so it shows what the model was given; selectable for bug reports.

/// `title` is nil when the island is gone.
struct IslandLinks {
    let title: (String) -> String?
    let open: (String) -> Void
}

struct TranscriptView: View {
    let scope: ConversationScope
    var islandLinks: IslandLinks? = nil
    /// Off where an empty board should show nothing at all.
    var showsEmptyState = true

    @Environment(AppModel.self) private var model

    @State private var entries: [TranscriptEntry] = []
    @State private var resumed = ResumedSessionFeed()

    var body: some View {
        content
            // Everything this view holds belongs to one scope, so a new board starts it over.
            .onChange(of: scope, initial: true) {
                resumed = ResumedSessionFeed()
                reload()
                refreshResumed()
            }
            .onChange(of: liveAssistantResponse) { previous, current in
                // The provisional row clears only after the durable turn is written.
                if !previous.isEmpty && current.isEmpty { reload() }
            }
            .background(ticker)
            // A typed turn with no live conversation is written with nothing polling; the revision says when.
            .onChange(of: model.voice.transcriptRevision) { _, _ in reload() }
    }

    // MARK: - Reading

    private func reload() {
        let next = (try? model.journal?.transcript(scope)) ?? []
        let heard = { (list: [TranscriptEntry]) in
            list.filter { if case .turn(.user, _) = $0.kind { true } else { false } }.count
        }
        if heard(next) != heard(entries) {
            Trace.line("chat pane reloaded board=\(scope.boardID.map { String($0.uuidString.prefix(8)) } ?? "-")"
                       + " entries=\(next.count) person=\(heard(next))")
        }
        entries = next
    }

    private var resumedRef: Board.ResumedSessionRef? {
        scope.boardID.flatMap { id in model.boards.first { $0.id == id } }?.resumedSession
    }

    private func refreshResumed() {
        if let resumedRef { resumed.refresh(resumedRef) }
    }

    private var isLive: Bool {
        model.voice.isConversationActive(for: scope)
    }

    private var liveAssistantResponse: String {
        guard isLive else { return "" }
        return model.voice.conversation.assistantResponse
    }

    private var liveAssistantStatus: String {
        let conversation = model.voice.conversation
        if conversation.isAssistantSpeaking { return "Speaking…" }
        if conversation.assistantResponseIsGenerating { return "Responding…" }
        return "Preparing audio…"
    }

    /// `TimelineView` rather than a `Task` loop: it stops on its own when the view goes away.
    @ViewBuilder
    private var ticker: some View {
        if isLive || resumedRef != nil {
            TimelineView(.periodic(from: .now, by: 2)) { context in
                Color.clear
                    .frame(width: 0, height: 0)
                    .onChange(of: context.date) { _, _ in
                        if isLive { reload() }
                        refreshResumed()
                    }
            }
        }
    }

    // MARK: - Rendering

    @ViewBuilder
    private var content: some View {
        if entries.isEmpty && liveAssistantResponse.isEmpty && resumed.turns.isEmpty {
            if showsEmptyState { emptyState }
        } else {
            LazyVStack(alignment: .leading, spacing: Space.xl) {
                let placed = placedAsks
                if !resumed.turns.isEmpty {
                    resumedSessionHeader
                    ForEach(Array(resumed.turns.enumerated()), id: \.offset) { _, turn in
                        ChatBubble(side: turn.role == .user ? .mine : .canvas, text: turn.text,
                                   markdown: turn.role != .user, context: turn.role == .user ? nil : resumed.agentName)
                    }
                    Divider()
                }
                ForEach(groups) { group in
                    if group.startsDay {
                        daySeparator(for: group.day)
                    }
                    TranscriptGroupView(stamp: group.stamp) {
                        ForEach(group.entries, id: \.id) { entry in
                            TranscriptRow(entry: entry, islandLinks: islandLinks, ask: placed.byEntry[entry.id])
                        }
                    }
                }
                ForEach(placed.waiting) { NextActionView(ask: $0) }
                if !liveAssistantResponse.isEmpty {
                    if entries.last.map({ !Calendar.current.isDateInToday($0.at) }) ?? true {
                        daySeparator(for: .now)
                    }
                    TranscriptGroupView(stamp: Date.now.formatted(date: .omitted, time: .shortened)) {
                        LiveAssistantRow(text: liveAssistantResponse, status: liveAssistantStatus)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("No messages yet")
                .font(Typography.body.weight(.medium))
            Text("Talk to this board and the conversation will appear here.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, Space.xxxl)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private static let groupGap: TimeInterval = 5 * 60

    /// Each ask sits under the first Bicycle reply written after it was held; an open one with no reply yet goes last.
    private var placedAsks: (byEntry: [Int64: OpenAsk], waiting: [OpenAsk]) {
        let asks = scope.boardID.map { model.asks(board: $0) } ?? []
        var byEntry: [Int64: OpenAsk] = [:]
        var waiting: [OpenAsk] = []
        for ask in asks {
            let reply = entries.first { entry in
                guard case .turn(.canvas, _) = entry.kind, byEntry[entry.id] == nil else { return false }
                return entry.at >= ask.createdAt.addingTimeInterval(-1)
            }
            if let reply { byEntry[reply.id] = ask } else if ask.isOpen { waiting.append(ask) }
        }
        return (byEntry, waiting)
    }

    private struct Group: Identifiable {
        let id: String
        let day: Date
        let startsDay: Bool
        let stamp: String
        var entries: [TranscriptEntry]
    }

    private var groups: [Group] {
        var result: [Group] = []
        var previous: TranscriptEntry?
        for entry in entries {
            let sameDay = previous.map { Calendar.current.isDate(entry.at, inSameDayAs: $0.at) } ?? false
            if let last = previous, sameDay, entry.at.timeIntervalSince(last.at) <= Self.groupGap, !result.isEmpty {
                result[result.count - 1].entries.append(entry)
            } else {
                result.append(Group(id: "\(entry.id)", day: entry.at, startsDay: !sameDay,
                                    stamp: entry.at.formatted(date: .omitted, time: .shortened),
                                    entries: [entry]))
            }
            previous = entry
        }
        return result
    }

    private var resumedSessionHeader: some View {
        Text("From your \(resumed.agentName) session")
            .font(Typography.label)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity)
            .padding(.top, Space.lg)
    }

    private func daySeparator(for date: Date) -> some View {
        VStack(spacing: Space.xl) {
            Divider()
            Text(dayLabel(for: date))
                .font(Typography.label)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, Space.lg)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func dayLabel(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Re-reads the harness file only when its modification date changes.
@MainActor @Observable
final class ResumedSessionFeed {
    private(set) var turns: [SessionTranscript.Turn] = []
    private(set) var agentName = ""
    private var session: RecentAgentSession?
    private var looked = false
    private var readModified: Date?
    private var reading = false

    func refresh(_ ref: Board.ResumedSessionRef) {
        guard !reading, let reader = RecentAgentSessions.reader(for: ref.harness) else { return }
        guard session != nil || !looked else { return }
        reading = true
        agentName = reader.agentName
        let known = session, lastRead = readModified
        Task.detached(priority: .utility) {
            let found = known ?? reader.session(id: ref.id, cwd: ref.cwd)
            let modified = found.flatMap { RecentAgentSessions.modified($0.location) }
            let turns = found.flatMap { found in
                modified == lastRead ? nil : reader.transcript(of: found, whole: true).turns
            }
            await MainActor.run {
                self.reading = false
                self.looked = true
                self.session = found
                guard let turns else { return }
                self.turns = turns
                self.readModified = modified
            }
        }
    }
}

private struct TranscriptGroupView<Rows: View>: View {
    let stamp: String
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        HStack(alignment: .top, spacing: Space.xxl) {
            Text(stamp)
                .font(Typography.label)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .frame(width: 84, alignment: .trailing)
                .padding(.top, Space.xl)
            VStack(alignment: .leading, spacing: Space.lg) {
                rows()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ChatBubble: View {
    enum Side { case canvas, mine }
    let side: Side
    let text: String
    var markdown = false
    var context: String?
    var links: [(id: String, title: String)] = []
    var onLink: (String) -> Void = { _ in }
    var ask: OpenAsk? = nil

    @Environment(\.colorScheme) private var scheme
    static let radius: CGFloat = 22

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        HStack(spacing: 0) {
            if side == .mine { Spacer(minLength: Space.xxxl * 2) }
            VStack(alignment: .leading, spacing: Space.xxs) {
                if let context {
                    Text(context)
                        .font(Typography.labelSmall)
                        .foregroundStyle(Glass.ink3(scheme))
                }
                Group {
                    if markdown {
                        FoldedMarkdown(markdown: text)
                    } else {
                        Text(text)
                            .font(Typography.prose)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .lineSpacing(Space.xxs)
                .foregroundStyle(Glass.ink(scheme))
                if !links.isEmpty {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        ForEach(links, id: \.id) { link in
                            IslandChip(title: link.title) { onLink(link.id) }
                        }
                    }
                    .padding(.top, Space.lg)
                }
                if let ask {
                    NextActionView(ask: ask)
                        .padding(.top, Space.lg)
                }
            }
            .padding(.horizontal, Space.xxl + Space.xs)
            .padding(.vertical, Space.xl)
            .background(side == .mine ? Glass.mine(scheme) : Glass.bubble(scheme), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay {
                if side == .mine { shape.stroke(Glass.edge(scheme), lineWidth: 1) }
            }
            if side == .canvas { Spacer(minLength: Space.xxxl * 2) }
        }
        .frame(maxWidth: .infinity, alignment: side == .mine ? .trailing : .leading)
    }
}

/// Past `lines` source lines (or `characters`), only the start shows until Show more.
private struct FoldedMarkdown: View {
    let markdown: String
    static let lines = 12
    static let characters = 1_200
    @State private var expanded = false

    var body: some View {
        let start = Self.start(of: markdown)
        VStack(alignment: .leading, spacing: Space.xs) {
            MarkdownBodyView(markdown: expanded ? markdown : start ?? markdown)
            if start != nil {
                Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                    .buttonStyle(.link)
                    .font(Typography.label)
            }
        }
    }

    /// Nil when the whole text is short enough to show.
    static func start(of markdown: String) -> String? {
        let all = markdown.components(separatedBy: "\n")
        var start = all.prefix(lines).joined(separator: "\n")
        if start.count > characters {
            start = String(start.prefix(characters))
            if let space = start.lastIndex(of: " ") { start = String(start[..<space]) }
        } else if all.count <= lines {
            return nil
        }
        return start + "…"
    }
}

private struct IslandChip: View {
    let title: String
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Glass.accent(scheme).opacity(0.9))
                    .frame(width: 18, height: 18)
                Text(title)
                    .font(Typography.body.weight(.medium))
                    .foregroundStyle(Glass.ink(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, Space.lg)
            .padding(.trailing, Space.xl + Space.xxs)
            .padding(.vertical, Space.md)
            .background(Glass.chip(scheme), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Show this island on the board")
        .accessibilityLabel("Show \(title) on the board")
    }
}

/// No timestamp: until playback commits it, this is presentation state.
private struct LiveAssistantRow: View {
    let text: String
    let status: String

    var body: some View {
        ChatBubble(side: .canvas, text: text, context: status)
            .accessibilityElement(children: .combine)
    }
}

private struct TranscriptRow: View {
    let entry: TranscriptEntry
    let islandLinks: IslandLinks?
    var ask: OpenAsk? = nil

    private var links: [(id: String, title: String)] {
        guard let islandLinks else { return [] }
        return entry.islandIDs.compactMap { id in islandLinks.title(id).map { (id: id, title: $0) } }
    }

    var body: some View {
        switch entry.kind {
        case let .turn(.user, text):
            if let line = AskPress.chatLine(text) {
                pressLine(line)
            } else if let path = Self.pastedImagePath(text) {
                pastedImage(path: path)
            } else {
                userMessage(text)
            }
        case let .turn(.agent, text) where text.hasPrefix(TaskResultRecord.prefix):
            // Only the result: the task line and Bicycle's measurement are for the voice.
            let result = TaskResultRecord.parse(text)?.result ?? ""
            if !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                assistantMessage(speakerName(.agent), text: result, context: "Task result", markdown: true)
            }
        case let .turn(.agent, text) where text.hasPrefix("[Task failed] "):
            event(title: "Task failed", detail: text.components(separatedBy: " — ").dropFirst().joined(separator: " — "),
                  tint: Palette.warning)
        case let .turn(speaker, text):
            // Show only what came out of the speakers; a reply heard not at all is not shown.
            if let heard = Self.heardPart(Self.withoutInterruptionMarker(text)) {
                assistantMessage(speakerName(speaker), text: Self.withoutCanvasPrefix(heard),
                                 markdown: speaker == .agent, links: links, ask: speaker == .canvas ? ask : nil)
            }
        case let .ended(by):
            event(
                title: "Conversation ended",
                detail: "Ended by \(speakerName(by).lowercased())."
            )
        case let .interrupted(heard, by):
            if heard.isEmpty {
                event(title: by.isEmpty
                        ? "Reply cut before a second played"
                        : "Reply cut before a second played — interrupted by: \(by)",
                      detail: nil)
            } else {
                interruptionFootnote(Self.footnoteLine(heard: heard, by: by))
            }
        case let .summary(summary):
            event(
                title: "Earlier conversation condensed",
                detail: summary.text
            )
        case let .lookupStarted(_, verb, _):
            // The brief is never shown as text.
            event(title: "\(verbLabel(verb)) is working on a task", detail: nil)
        case let .lookupAnswered(_, spoken):
            if spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                event(title: "Task finished", detail: "No spoken response was recorded.")
            } else {
                assistantMessage("Bicycle", text: spoken, context: "Task result")
            }
        case let .lookupFailed(_, reason):
            event(title: "Task failed", detail: reason, tint: Palette.warning)
        case .lookupCancelled:
            event(title: "Task cancelled", detail: nil)
        case .dispatchSent:
            event(title: "Sent to agent", detail: nil)
        case let .dispatchClosed(_, how):
            event(title: "Agent finished", detail: how)
        case let .image(_, filename, data):
            userImage(filename: filename, data: data)
        }
    }

    /// Height-capped so a tall screenshot does not push the conversation off the panel.
    private func userImage(filename: String, data: Data) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: Space.xxxl)
            VStack(alignment: .trailing, spacing: Space.xs) {
                if let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: Space.xxl, style: .continuous))
                        .accessibilityLabel(filename)
                } else {
                    Label(filename, systemImage: "photo")
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    static func pastedImagePath(_ text: String) -> String? {
        guard case let .image(path)? = TurnAttachment.pastedImage(inTurn: text),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    private func pastedImage(path: String) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: Space.xxxl)
            if let image = NSImage(contentsOfFile: path) {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } label: {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 260, maxHeight: 200)
                        .clipShape(RoundedRectangle(cornerRadius: Space.xxl, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Open the image")
                .accessibilityLabel("Pasted image")
            } else {
                ChatBubble(side: .mine, text: "Pasted image")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func userMessage(_ text: String) -> some View {
        ChatBubble(side: .mine, text: text)
    }

    /// `markdown` for an agent's written words; spoken replies stay plain text.
    private func assistantMessage(_ speaker: String, text: String, context: String? = nil, markdown: Bool = false,
                                  links: [(id: String, title: String)] = [], ask: OpenAsk? = nil) -> some View {
        let label = [speaker == "Bicycle" ? nil : speaker, context].compactMap { $0 }.joined(separator: " · ")
        return ChatBubble(side: .canvas, text: text, markdown: markdown, context: label.isEmpty ? nil : label,
                          links: links, onLink: { islandLinks?.open($0) }, ask: ask)
    }

    /// A button press, said as one: not a bubble of words the person typed.
    private func pressLine(_ line: String) -> some View {
        Text(line)
            .font(Typography.label)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Space.xxl)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func event(title: String, detail: String?, tint: Color = .secondary) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(title)
                .font(Typography.label.weight(.semibold))
                .foregroundStyle(tint)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func interruptionFootnote(_ line: String) -> some View {
        Text(line)
            .font(Typography.labelSmall)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Rows recorded before the marker carried seconds omit "at N s".
    static func footnoteLine(heard: String, by: String) -> String {
        var line = "Interrupted"
        if let range = heard.range(of: #"\[interrupted after ([0-9]+(?:\.[0-9]+)?) s\]\s*$"#,
                                   options: .regularExpression) {
            let marker = heard[range]
            if let number = marker.range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression) {
                line += " at \(marker[number]) s"
            }
        }
        if !by.isEmpty { line += " by: \(by)" }
        return line
    }

    static func withoutInterruptionMarker(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\s*(…\s*)?\[interrupted(?: after [0-9]+(?:\.[0-9]+)? s)?\]\s*$"#,
            with: "", options: .regularExpression)
    }

    static func heardPart(_ text: String) -> String? {
        let marker = SpokenReplyHistory.notHeardMarker
        guard let range = text.range(of: marker) else { return text }
        let heard = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        return heard.isEmpty ? nil : heard + "…"
    }

    static func withoutCanvasPrefix(_ text: String) -> String {
        text.hasPrefix(ConversationMessage.canvasLinePrefix)
            ? String(text.dropFirst(ConversationMessage.canvasLinePrefix.count)) : text
    }

    private func speakerName(_ speaker: JournalEvent.Speaker) -> String {
        switch speaker {
        case .user: "You"
        case .canvas: "Bicycle"
        case .agent: "Agent"
        }
    }

    private func verbLabel(_ verb: LookupVerb) -> String {
        HarnessRegistry.current.displayName(for: verb)
    }
}
