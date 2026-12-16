import Base
import SwiftUI

/// The one renderer of an ask: its actions as pills, the primary one filled; once answered, a one-line record.
struct NextActionView: View {
    let ask: OpenAsk

    @Environment(AppModel.self) private var model

    var body: some View {
        if let answer = ask.answer {
            Text(Self.record(ask, answer))
                .font(Typography.label)
                .foregroundStyle(.secondary)
        } else {
            NextActionRow(items: ask.actions.map { action in
                (label: action.label, primary: action.primary, press: { model.accept(askID: ask.id, actionID: action.id) })
            })
        }
    }

    /// What the person did, in one line.
    static func record(_ ask: OpenAsk, _ answer: OpenAsk.Answer) -> String {
        let label = ask.actions.first { $0.id == answer.actionID }?.label ?? answer.actionID
        if answer.actionID.hasPrefix("choose:") { return "You chose \(label)" }
        if case .click = answer.source { return "You pressed \(label)" }
        return "You said \(label)"
    }
}

/// A row of pills that wraps to a column when it does not fit. Shared by asks and starter pills.
struct NextActionRow: View {
    let items: [(label: String, primary: Bool, press: () -> Void)]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.md) { pills }
            VStack(alignment: .leading, spacing: Space.sm) { pills }
        }
    }

    private var pills: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            NextActionButton(label: item.label, primary: item.primary, action: item.press)
        }
    }
}

private struct NextActionButton: View {
    let label: String
    let primary: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Typography.body.weight(.medium))
                .foregroundStyle(primary ? AnyShapeStyle(Palette.onAccent) : AnyShapeStyle(Glass.ink(scheme)))
                .lineLimit(1)
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.sm)
                .background(primary ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Glass.chip(scheme)), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
