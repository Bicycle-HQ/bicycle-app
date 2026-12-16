import Base
import Work
import SwiftUI

// With no live conversation, a blocked agent's question shows here. The overlay is the board's, not a row's,
// so it cannot be panned away and does not need a run row to exist.

/// Renders nothing when there are none.
struct PermissionPrompts: View {
    enum Scope: Equatable {
        case token(String)
        /// What the board asks for: a question must not depend on its run's row existing.
        case session(String)
    }

    let broker: PermissionBroker
    let scope: Scope
    /// Trace only: which surface rendered.
    let host: String

    init(broker: PermissionBroker, token: String, host: String = "run row") {
        self.broker = broker
        self.scope = .token(token)
        self.host = host
    }

    init(broker: PermissionBroker, session: String, host: String = "board") {
        self.broker = broker
        self.scope = .session(session)
        self.host = host
    }

    private var pending: [PermissionBroker.Pending] {
        broker.pending.filter { question in
            switch scope {
            case let .token(token): return question.source.token == token
            case let .session(sessionID): return question.source.sessionID == sessionID
            }
        }
    }

    var body: some View {
        if !pending.isEmpty {
            VStack(alignment: .leading, spacing: Space.md) {
                ForEach(pending) { question in
                    PermissionPromptRow(broker: broker, question: question, host: host)
                }
            }
        }
    }
}

/// A card with its own ground, so the question is not read against the drawing beneath.
struct BoardPermissionOverlay: View {
    let broker: PermissionBroker
    let sessionID: String

    private var isAsking: Bool {
        broker.pending.contains { $0.source.sessionID == sessionID }
    }

    var body: some View {
        if isAsking {
            PermissionPrompts(broker: broker, session: sessionID, host: "board overlay")
                .padding(Space.xl)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Space.xl))
                .overlay(RoundedRectangle(cornerRadius: Space.xl).stroke(.quaternary))
                .shadow(radius: Space.lg, y: Space.xs)
                .frame(maxWidth: 560)
                .padding(Space.xxl)
                .onAppear {
                    Trace.line(
                        "permission overlay appeared on the board session=\(sessionID)")
                }
                .onDisappear {
                    Trace.line(
                        "permission overlay disappeared from the board session=\(sessionID)")
                }
        }
    }
}

private struct PermissionPromptRow: View {
    let broker: PermissionBroker
    let question: PermissionBroker.Pending
    let host: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                Image(systemName: "hand.raised")
                    .foregroundStyle(Palette.warning)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(question.question)
                        .font(Typography.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    // The overlay is not inside a run's row, so it names which run is asking.
                    if !question.source.briefExcerpt.isEmpty {
                        Text(question.source.briefExcerpt)
                            .font(Typography.label)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: Space.md)
                // A question that answers itself in ninety seconds has to say so.
                TimelineView(.periodic(from: question.askedAt, by: 1)) { context in
                    Text(Self.remaining(until: question.expiresAt, now: context.date))
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            HStack(spacing: Space.md) {
                Button("Allow") {
                    broker.answer(requestID: question.id, decision: .allow, via: host)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                // Only when the CLI actually offered the grant.
                if let suggestion = question.suggestion {
                    Button(suggestion.label) {
                        broker.answer(requestID: question.id,
                                      decision: .allowWithSuggestion(suggestion), via: host)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("Deny") {
                    broker.answer(requestID: question.id,
                                  decision: .deny(reason: PermissionBroker.deniedReason), via: host)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(Space.lg)
        .background(Palette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: Space.md))
        // The "did the window render" signal: only this callback knows SwiftUI drew it.
        .onAppear {
            Trace.line(
                "permission prompt SHOWN host=\(host) request=\(question.id) — \(question.question)")
        }
        .onDisappear {
            Trace.line("permission prompt HIDDEN host=\(host) request=\(question.id)")
        }
    }

    /// Clamped at zero.
    static func remaining(until deadline: Date, now: Date) -> String {
        let seconds = max(0, Int(deadline.timeIntervalSince(now)))
        return seconds < 60 ? "\(seconds)s left" : "\(seconds / 60)m \(seconds % 60)s left"
    }
}
