import Base
import Runtime
import Stage
import Work
import SwiftUI

/// Native islands have no snapshot band; below `placardZoomThreshold` they show the placard instead.
struct NativeIslandDetail<Content: View>: View {
    let label: String
    let about: String
    let zoom: CGFloat
    let canvasSize: CGSize
    let focused: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        if IslandHostModel.detailLevel(zoom: zoom, focused: focused, hasSnapshot: true) == .placard {
            IslandPlacardView(label: label, about: about, zoom: zoom, canvasSize: canvasSize)
        } else {
            content()
        }
    }
}

/// Its bytes are journaled in the payload, so no clipboard or Finder path is needed later.
struct ImageIslandView: View {
    let object: CanvasObject

    var body: some View {
        if let data = object.island?.imageData, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(Space.sm)
                .accessibilityLabel(object.island?.imageFilename ?? object.label ?? "Image")
        } else {
            ContentUnavailableView("Image unavailable", systemImage: "photo")
        }
    }
}

struct PastedTextIslandView: View {
    let object: CanvasObject

    var body: some View {
        ScrollView {
            Text(object.island?.pastedText ?? "")
                .font(Typography.prose)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Space.lg)
        }
    }
}

struct GitHubIslandView: View {
    let object: CanvasObject
    /// Nil for an issue or a repository.
    var onWalk: (() -> Void)? = nil
    let onRefresh: () -> Void

    var body: some View {
        let card = object.island?.github
        VStack(alignment: .leading, spacing: Space.sm) {
            if let snapshot = card?.snapshot {
                content(snapshot)
            } else {
                HStack(spacing: Space.xs) {
                    ProgressView().controlSize(.small)
                    Text("Loading using GitHub CLI…")
                        .font(Typography.labelSmall)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            footer(url: card?.url, fetchedAt: card?.snapshot?.fetchedAt)
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func content(_ s: GitHubSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            if let state = s.state { statePill(state) }
            Text(s.heading)
                .font(Typography.label)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        meta(s)
        if !s.labels.isEmpty {
            Text(s.labels.joined(separator: " · "))
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
        }
        ScrollView {
            if s.body.isEmpty {
                Text("No description.")
                    .font(Typography.prose)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                MarkdownBodyView(markdown: s.body)
            }
        }
    }

    @ViewBuilder
    private func meta(_ s: GitHubSnapshot) -> some View {
        HStack(spacing: Space.sm) {
            if let author = s.author { Text("@\(author)") }
            if let additions = s.additions, let deletions = s.deletions {
                Text("+\(additions)").foregroundStyle(Palette.success)
                    + Text(" −\(deletions)").foregroundStyle(Palette.danger)
            }
            if let files = s.changedFiles { Text("\(files) file\(files == 1 ? "" : "s")") }
            if let review = s.reviewDecision {
                Text(review.replacingOccurrences(of: "_", with: " ").capitalized)
            }
            if let checks = s.checks, checks.passed + checks.failed + checks.pending > 0 {
                checksLabel(checks)
            }
            if let stars = s.stars { Label("\(stars)", systemImage: "star") }
        }
        .font(Typography.labelSmall)
        .foregroundStyle(.secondary)
    }

    private func checksLabel(_ c: GitHubSnapshot.Checks) -> some View {
        let (symbol, color): (String, Color) =
            c.failed > 0 ? ("xmark.circle", Palette.danger)
            : c.pending > 0 ? ("clock", Palette.warning)
            : ("checkmark.circle", Palette.success)
        return Label("\(c.passed)/\(c.passed + c.failed + c.pending) checks", systemImage: symbol)
            .foregroundStyle(color)
    }

    private func statePill(_ state: GitHubSnapshot.State) -> some View {
        let color: Color = switch state {
        case .open: Palette.success
        case .draft: .secondary
        case .merged: Color.purple
        case .closed: Palette.danger
        }
        return Text(state.rawValue.capitalized)
            .font(Typography.labelSmall)
            .padding(.horizontal, Space.xs)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    @ViewBuilder
    private func footer(url: URL?, fetchedAt: Date?) -> some View {
        HStack(spacing: Space.sm) {
            if let fetchedAt {
                Text("GitHub CLI · \(fetchedAt.formatted(.relative(presentation: .named)))")
                    .font(Typography.labelSmall)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: onRefresh) { Image(systemName: "arrow.clockwise").imageScale(.small) }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Refresh using GitHub CLI")
            if let url {
                Button("Open on GitHub ↗") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.bordered)
            }
            if let onWalk {
                Button("Walk me through it", action: onWalk)
                    .buttonStyle(.borderedProminent)
                    .help("Bicycle walks you through this pull request")
            }
        }
        .controlSize(.small)
        .padding(.trailing, Space.lg)
    }
}

/// Everything dispatched is shown in activity, as a ledger (`ActivityLedgerView`).
struct ActivityIslandView: View {
    let session: AgentSession?
    let boardID: UUID
    let onCancel: ((String) -> Void)?

    var body: some View {
        if let session {
            ScrollView {
                ActivityLedgerView(sessionID: session.sessionID, boardID: boardID,
                                   onCancel: onCancel)
                    .padding(Space.md)
            }
        } else {
            Text("No active session")
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
                .padding(Space.md)
        }
    }
}

/// Embeds `VoicePanel` whole and lets its own conditions decide what shows; scrollable because the island is shorter than the panel.
struct TalkIslandView: View {
    let session: AgentSession?
    let voice: VoiceModel

    var body: some View {
        if let session {
            ScrollView {
                VoicePanel(voice: voice, session: session)
                    .padding(.horizontal, Space.md)
            }
        } else {
            Text("No active session")
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
                .padding(Space.md)
        }
    }
}

/// Mirrors `VoicePanel.debugPanel`'s private rendering over the same `VoiceModel.voiceDebug` data.
struct DebugIslandView: View {
    let session: AgentSession?
    let voice: VoiceModel
    let boardID: UUID

    private var isThisSession: Bool {
        guard let session else { return false }
        return voice.conversationSessionID == nil || voice.conversationSessionID == session.id
    }

    var body: some View {
        if isThisSession, let debug = voice.voiceDebug {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    boardIDRow
                    voiceStateRow
                    TurnLedgerRows()
                    activityLines
                    DebugLaneLegend()

                    DebugTurnNarrative(debug: debug)

                    if !debug.metrics.isEmpty {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 145), alignment: .leading)],
                            alignment: .leading, spacing: 4
                        ) {
                            ForEach(debug.metrics) { metric in
                                Text("\(metric.name): \(metric.milliseconds) ms")
                                    .font(.caption.monospacedDigit())
                            }
                        }
                    }

                    if !debug.timeline.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Timeline since you stopped speaking")
                                .font(.caption.weight(.semibold))
                            ForEach(debug.timeline) { event in
                                Text("+\(event.milliseconds) ms  \(event.name)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    debugValue("ASR partial", debug.asrPartial, lane: .voice)
                    debugValue("ASR final", debug.asrFinal, lane: .voice)
                    debugValue("LLM stream", debug.llmText, lane: .model)
                    debugValue("TTS input", debug.ttsText, lane: .speech)
                    Text("PocketTTS PCM: \(debug.ttsFrames) generated · \(debug.ttsPlayedFrames) played · \(debug.ttsSamples) samples")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    if !debug.transfers.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Data transfers")
                                .font(.caption.weight(.semibold))
                            ForEach(debug.transfers) { transfer in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(transfer.lane.color)
                                            .frame(width: 6, height: 6)
                                        Text("\(transfer.source) → \(transfer.destination)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(transfer.lane.color)
                                    }
                                    ForEach(transfer.fields) { field in
                                        Text("\(field.name): \(field.value)")
                                            .font(.caption2.monospaced())
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(6)
                                .background(transfer.lane.color.opacity(0.10))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }

                    // Startup lines are kept apart from the runtime event log; each carries elapsed ms since loads finish unordered.
                    if !debug.setupEvents.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Startup")
                                .font(.caption.weight(.semibold))
                            ForEach(debug.setupEvents, id: \.self) { event in
                                DebugLogLine(text: event)
                            }
                        }
                        .textSelection(.enabled)
                    }

                    if !debug.eventLog.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(debug.eventLog, id: \.self) { event in
                                DebugLogLine(text: event)
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if !DebugActivityLog.shared.lines.isEmpty || !TurnLedgerModel.shared.turns.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    voiceStateRow
                    TurnLedgerRows()
                    activityLines
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if DebugModeFlag.shared.isOn {
            boardIDRow
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("Debug is off")
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
                .padding(Space.md)
        }
    }

    @ViewBuilder
    private var activityLines: some View {
        let lines = DebugActivityLog.shared.lines
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tour and work")
                    .font(.caption.weight(.semibold))
                ForEach(Array(lines.suffix(80).reversed().enumerated()), id: \.offset) { _, line in
                    DebugLogLine(text: line)
                }
            }
            .textSelection(.enabled)
        }
    }

    // MARK: - Board ID

    private var boardIDRow: some View {
        HStack(spacing: 6) {
            Text("Board \(boardID.uuidString.lowercased())")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Button("Copy board ID") {
                AppKitSurfaces.copyToClipboard(boardID.uuidString.lowercased())
            }
            .buttonStyle(.borderless)
            .font(.caption2)
        }
    }

    // MARK: - Voice readiness/state

    @ViewBuilder
    private var voiceStateRow: some View {
        let conversation = voice.conversation
        let readiness = voice.conversationReadiness

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isVoiceBusy(conversation: conversation, readiness: readiness) {
                    ProgressView().controlSize(.small)
                }
                Text("Voice: \(conversation.statusLabel)")
                    .font(.caption.weight(.semibold))
            }
            // Once live, the detail equals `statusLabel`, so it shows only mid-startup or when the control is disabled.
            if conversation.status != .live,
               let detail = conversation.control(readiness: readiness).detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func isVoiceBusy(
        conversation: ConversationPresentation,
        readiness: ConversationPresentation.Readiness
    ) -> Bool {
        switch conversation.status {
        case .live:
            switch conversation.state {
            case .thinking, .speaking: return true
            case .off, .listening, .hearing, .confirming: return false
            }
        case .starting:
            return true
        case .idle, .failed, .stopping:
            if case .preparing = readiness { return true }
            return false
        }
    }

    @ViewBuilder
    private func debugValue(_ label: String, _ value: String, lane: DebugLineLane) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(lane.color)
            Text(value.isEmpty ? "—" : value)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
