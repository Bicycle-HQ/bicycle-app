import Base
import Runtime
import SwiftUI

/// The one place a debug lane becomes a colour, so both renderers of the panel cannot drift.
extension DebugLineLane {
    var color: Color {
        switch self {
        case .voice: Palette.DebugLane.voice
        case .model: Palette.DebugLane.model
        case .speech: Palette.DebugLane.speech
        case .dispatch: Palette.DebugLane.dispatch
        case .authoring: Palette.DebugLane.authoring
        case .memory: Palette.DebugLane.memory
        case .error: Palette.DebugLane.error
        case .cancelled: Palette.DebugLane.cancelled
        }
    }

    /// Longer than `rawValue` where the bare word would not name the subsystem.
    var label: String {
        switch self {
        case .voice: "voice in"
        case .model: "model"
        case .speech: "speech out"
        case .dispatch: "dispatch"
        case .authoring: "authoring"
        case .memory: "memory"
        case .error: "error"
        case .cancelled: "cancelled"
        }
    }
}

struct DebugLaneLegend: View {
    var body: some View {
        // A wrapping grid: the panel also renders in a narrow island, where eight lanes do not fit on one line.
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 84), alignment: .leading)],
            alignment: .leading,
            spacing: Space.xs
        ) {
            ForEach(DebugLineLane.allCases, id: \.self) { lane in
                HStack(spacing: Space.xs) {
                    Circle()
                        .fill(lane.color)
                        .frame(width: 6, height: 6)
                    Text(lane.label)
                        .font(Typography.labelSmall)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Each row is an observed value; a missing value says so rather than inventing an interpretation.
struct DebugTurnNarrative: View {
    let debug: VoiceDebugSnapshot

    private var interpretedBrief: String? {
        debug.transfers.reversed().lazy.compactMap { transfer in
            transfer.fields.first(where: { $0.name == "brief" })?.value
        }.first
    }

    private var action: VoiceDebugSnapshot.Transfer? {
        debug.transfers.reversed().first { transfer in
            switch transfer.lane {
            case .dispatch, .authoring, .cancelled, .error:
                true
            case .voice, .model, .speech, .memory:
                false
            }
        }
    }

    private var spokenOutput: String {
        if !debug.ttsText.isEmpty { return debug.ttsText }
        if !debug.llmText.isEmpty { return debug.llmText }
        return "No model response recorded yet."
    }

    private var actionValue: String {
        guard let action else { return "No background, authoring, or cancellation action recorded." }
        let status = action.fields.first(where: { $0.name == "status" || $0.name == "presentation" })?.value
        return ["\(action.source) → \(action.destination)", status].compactMap { $0 }.joined(separator: " — ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("This turn")
                .font(Typography.label.weight(.semibold))

            DebugNarrativeRow(
                lane: .voice,
                label: "Heard",
                value: debug.asrFinal.isEmpty ? "Waiting for the final transcription." : debug.asrFinal
            )
            DebugNarrativeRow(
                lane: .model,
                label: "Interpreted as",
                value: interpretedBrief ?? "No structured brief recorded."
            )
            DebugNarrativeRow(lane: .speech, label: "Said back", value: spokenOutput)
            DebugNarrativeRow(lane: action?.lane ?? .dispatch, label: "Did", value: actionValue)
        }
    }
}

private struct DebugNarrativeRow: View {
    let lane: DebugLineLane
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Circle()
                .fill(lane.color)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(label)
                    .font(Typography.labelSmall.weight(.semibold))
                    .foregroundStyle(lane.color)
                Text(value)
                    .font(Typography.labelSmall)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(lane.color.opacity(0.08), in: RoundedRectangle(cornerRadius: Space.xs))
    }
}

/// An unclassified line keeps the dot's width as blank space, so every line's text starts at one edge.
struct DebugLogLine: View {
    let text: String

    private var lane: DebugLineLane? { DebugLineLane.classify(text) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Circle()
                .fill(lane?.color ?? .clear)
                .frame(width: 6, height: 6)
            Text(text)
                .font(Typography.labelSmall.monospaced())
                .foregroundStyle(lane == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
