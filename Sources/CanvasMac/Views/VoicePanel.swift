import Base
import Runtime
import KnowledgeBase
import Stage
import Work
import SwiftUI

/// Hands-free conversation. Every control appearance comes from `ConversationPresentation.control(readiness:)` in CanvasCore, not from branches here.
struct VoicePanel: View {
    @Environment(AppModel.self) private var model
    let voice: VoiceModel
    let session: AgentSession

    /// Always scoped to this panel's session, or one session's answer renders under all of them.
    private var phase: VoiceModel.Phase { voice.phase(for: session.id) }

    /// One `VoiceModel` backs every session panel, so another session's conversation must not render here.
    private var conversation: ConversationPresentation { voice.conversation }
    private var isThisSession: Bool {
        voice.conversationSessionID == nil || voice.conversationSessionID == session.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                talkControl
                stateChip
                cutReplyControl
                muteControl
                Spacer()
                speakControl
            }

            // Says which session the voice dispatches into: the wrong repository is the worst failure.
            Label("Talking to \(session.voiceLabel)", systemImage: "target")
                .font(.caption)
                .foregroundStyle(.secondary)

            conversationError
            confirmingRow
            partialTranscript
            debugPanel

            if !voice.transcript(for: session.id).isEmpty {
                Text(voice.transcript(for: session.id))
                    .font(.callout.italic())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            replyBody
        }
        .padding(.vertical, 4)
    }

    // MARK: - Talk

    private var talkControl: some View {
        let control = conversation.control(readiness: readiness)

        return Button {
            Task { await voice.toggleConversation(session: session, repoPath: session.cwd) }
        } label: {
            Label(control.title, systemImage: control.systemImage)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(control.isActive ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundStyle(control.isActive ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(!control.isEnabled)
        .opacity(control.isEnabled ? 1 : 0.5)
        .help(control.detail ?? control.title)
        .accessibilityLabel(control.title)
        .accessibilityHint(control.detail ?? "Starts a hands-free conversation")
    }

    private var readiness: ConversationPresentation.Readiness {
        let readiness = BoardContextState.readiness(voice.conversationReadiness, context: model.selectedBoard.map { model.manager.contextState(for: $0.id) } ?? .ready)
        if readiness == .ready, let board = model.selectedBoard { LaunchClock.noteBoardUsable(board.id) }
        return readiness
    }

    // MARK: - The conversation, rendered

    @ViewBuilder
    private var stateChip: some View {
        if conversation.status == .live, isThisSession {
            HStack(spacing: 6) {
                if isWorking { ProgressView().controlSize(.small) }
                Text(conversation.statusLabel)
                    .font(.caption.weight(.medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12))
            .clipShape(Capsule())
            .accessibilityLabel("Conversation state: \(conversation.statusLabel)")
        } else if let detail = conversation.control(readiness: readiness).detail,
                  conversation.status != .live {
            HStack(spacing: 6) {
                if case .preparing = readiness {
                    ProgressView().controlSize(.small)
                } else if conversation.status == .starting {
                    ProgressView().controlSize(.small)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
    }

    private var isWorking: Bool {
        switch conversation.state {
        case .thinking, .speaking: return true
        case .off, .listening, .hearing, .confirming: return false
        }
    }

    /// Labels "text queued to TTS" and "PCM generated" separately: conflating them misdiagnoses a silent gap as a slow LLM.
    @ViewBuilder
    private var debugPanel: some View {
        if isThisSession, let debug = voice.voiceDebug {
            VStack(alignment: .leading, spacing: 8) {
                Label("Voice pipeline debug", systemImage: "ladybug.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)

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
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Data transfers")
                            .font(Typography.label.weight(.semibold))
                        ForEach(debug.transfers) { transfer in
                            debugTransfer(transfer)
                        }
                    }
                }

                if !debug.setupEvents.isEmpty || !debug.eventLog.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(debug.setupEvents + debug.eventLog, id: \.self) { event in
                                DebugLogLine(text: event)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                    .textSelection(.enabled)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private func debugValue(_ label: String, _ value: String, lane: DebugLineLane) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typography.label.weight(.semibold)).foregroundStyle(lane.color)
            Text(value.isEmpty ? "—" : value)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func debugTransfer(_ transfer: VoiceDebugSnapshot.Transfer) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Circle()
                    .fill(transfer.lane.color)
                    .frame(width: 8, height: 8)
                Text("\(transfer.source) → \(transfer.destination)")
                    .font(Typography.label.weight(.semibold))
                Spacer(minLength: 0)
                Text(transfer.lane.rawValue)
                    .font(Typography.labelSmall.monospaced())
                    .foregroundStyle(transfer.lane.color)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 175), alignment: .leading)],
                alignment: .leading,
                spacing: Space.xs
            ) {
                ForEach(transfer.fields) { field in
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(field.name)
                            .font(Typography.labelSmall.monospaced())
                            .foregroundStyle(.secondary)
                        Text(field.value)
                            .font(Typography.labelSmall)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(Space.md)
        .background(transfer.lane.color.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }


    @ViewBuilder
    private var partialTranscript: some View {
        if isThisSession, !conversation.partialTranscript.isEmpty {
            Text(conversation.partialTranscript)
                .font(.callout.italic())
                .foregroundStyle(conversation.state == .thinking ? .secondary : .primary)
                .textSelection(.enabled)
                .animation(.default, value: conversation.partialTranscript)
                .accessibilityLabel("Heard so far: \(conversation.partialTranscript)")
        }
    }

    @ViewBuilder
    private var confirmingRow: some View {
        if isThisSession, let prompt = conversation.confirming {
            VStack(alignment: .leading, spacing: 3) {
                Label("Shall I go ahead?", systemImage: "questionmark.circle.fill")
                    .font(.callout.weight(.semibold))
                // Above the brief: the question being answered is the one the user heard.
                if !prompt.understood.isEmpty {
                    Text(prompt.understood)
                        .font(Typography.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(prompt.brief)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                // Not "Say yes or no": a bare "yes" is too short for the streaming ASR to confirm (see `ConfirmationGate.spokenRequest`).
                VStack(alignment: .leading, spacing: 2) {
                    Text("Say “yes go ahead” or “no stop”.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("A single word like “yes” is often too short to hear — use a few words, and wait for the question to finish if it doesn't catch.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .combine)
        }
    }

    /// A hands-free app that silently stops listening is unrecoverable; this is the button and the reason.
    @ViewBuilder
    private var conversationError: some View {
        if isThisSession, let message = conversation.errorMessage {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Conversation stopped: \(message)")
        }
    }

    // MARK: - Push-to-talk's leftovers
    // `speakControl` and `replyBody` render push-to-talk's `phase`, which nothing moves now; kept for a returning control.

    // MARK: - Stop speaking

    @ViewBuilder
    private var cutReplyControl: some View {
        if isThisSession, voice.canCutReply(for: model.manager.conversationScope(for: session)) {
            Button {
                voice.cutReply()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .controlSize(.small)
            .help("Stop speaking")
            .accessibilityLabel("Stop speaking")
        }
    }

    // MARK: - Mute

    @ViewBuilder
    private var muteControl: some View {
        if isThisSession, voice.canMute(for: model.manager.conversationScope(for: session)) {
            let muted = voice.isMicMuted
            Button {
                voice.toggleMute()
            } label: {
                Label(muted ? "Unmute" : "Mute",
                      systemImage: muted ? "mic.slash.fill" : "mic.fill")
                    .foregroundStyle(muted ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.primary))
            }
            .controlSize(.small)
            .help(muted ? "Unmute" : "Mute")
            .accessibilityLabel(muted ? "Unmute" : "Mute")
        }
    }

    // MARK: - Speak

    @ViewBuilder
    private var speakControl: some View {
        if hasSpeakableReply {
            Button {
                if voice.isSpeaking {
                    voice.stopSpeaking()
                } else {
                    Task { await voice.speakLastReply() }
                }
            } label: {
                Label(voice.isSpeaking ? "Stop" : "Speak",
                      systemImage: voice.isSpeaking ? "stop.fill" : "speaker.wave.2.fill")
            }
            .controlSize(.small)
        }
    }

    private var hasSpeakableReply: Bool {
        switch phase {
        case .answered, .dispatched, .continuingExistingResearch, .lookingUp: return true
        default: return false
        }
    }

    // MARK: - Reply

    @ViewBuilder
    private var replyBody: some View {
        switch phase {
        case let .answered(text):
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.body).textSelection(.enabled)
                if voice.answeringWithoutFacts(for: session.id) { noFactsNote }
            }
        case let .dispatched(brief, spoken):
            VStack(alignment: .leading, spacing: 6) {
                if !spoken.isEmpty { Text(spoken).font(.body).textSelection(.enabled) }
                Label(spoken == DispatchSink.briefReviewNotice ? "Brief ready for review: \(brief)" : "Sent to the session: \(brief)",
                      systemImage: spoken == DispatchSink.briefReviewNotice ? "doc.text" : "paperplane.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .continuingExistingResearch(brief):
            Label("Continuing existing research: \(brief)", systemImage: "arrow.triangle.branch")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        case let .lookingUp(brief):
            Label("Looking up: \(brief)", systemImage: "magnifyingglass")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        case let .failed(reason):
            Label(reason, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        case let .dropped(line):
            Label(line, systemImage: "minus.circle")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        case .unavailable, .preparing, .ready, .listening, .thinking:
            EmptyView()
        }
    }

    /// An answer from an empty fact store is the agent improvising; say so.
    private var noFactsNote: some View {
        Label("No project facts recorded for this session yet — answering without them.",
              systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
