import Base
import KnowledgeBase
import Decide
import Work
import SwiftUI

struct OutcomeCardList: View {
    @Environment(AppModel.self) private var model

    /// Passed in, not read off the selection: the selection is a board id, cards are keyed by the board's session.
    let sessionID: String?

    var body: some View {
        // Sorted here rather than relying on upstream order.
        let cards = model.outcomes.cards(for: sessionID)
            .sorted { $0.stoppedAt > $1.stoppedAt }

        VStack(alignment: .leading, spacing: 0) {
            if !model.outcomes.storeErrors.isEmpty {
                StoreErrorsBanner(errors: model.outcomes.storeErrors)
            }

            if cards.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(cards) { card in
                            OutcomeCardView(card: card)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No outcome cards yet").font(.callout).foregroundStyle(.secondary)
            Text("A card appears here once a dispatched brief finishes and Bicycle reads back what happened.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct StoreErrorsBanner: View {
    let errors: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(errors.enumerated()), id: \.offset) { _, message in
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08))
    }
}

// MARK: - One card

/// A green checkmark only for `card.isCleanSuccess` (reported complete and verified); other `.ready` cards render under an amber icon.
struct OutcomeCardView: View {
    let card: OutcomeCard
    /// `WhyBlockPresentation` renders nil as nothing.
    var why: WhyBlock? = nil
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            stateBody
            footnote
        }
        .padding(12)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: statusIcon).foregroundStyle(statusTint)
            VStack(alignment: .leading, spacing: 1) {
                Text(card.sessionName).font(.callout.weight(.medium)).lineLimit(1)
                Text(card.stoppedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var statusIcon: String {
        switch card.state {
        case .extracting: "hourglass"
        case .ready: card.isCleanSuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .interrupted: "pause.circle.fill"
        }
    }

    private var statusTint: Color {
        switch card.state {
        case .extracting: .secondary
        case .ready: card.isCleanSuccess ? .green : .orange
        case .failed: .red
        case .interrupted: .orange
        }
    }

    // MARK: Body

    @ViewBuilder
    private var stateBody: some View {
        switch card.state {
        case .extracting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading back what the agent did… (this may take a few moments)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case let .ready(digest):
            ReadyBody(card: card, digest: digest, why: why)
        case let .failed(failure):
            VStack(alignment: .leading, spacing: 6) {
                Text(failure.errorDescription ?? "Extraction failed.")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry") { model.retryOutcome(card) }
                    .controlSize(.small)
            }
        case let .interrupted(reason):
            VStack(alignment: .leading, spacing: 6) {
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry") { model.retryOutcome(card) }
                    .controlSize(.small)
            }
        }
    }

    // MARK: Footnote

    private var footnote: some View {
        HStack(spacing: 10) {
            Label(Self.duration(card.dispatchToStop), systemImage: "play.fill")
                .help("Time from dispatch to Stop")
            if let stopToDigest = card.stopToDigest {
                Label(Self.duration(stopToDigest), systemImage: "text.magnifyingglass")
                    .help("Time from Stop to the finished digest")
            }
            if card.truncated {
                Text("(truncated)")
                    .font(.caption2.weight(.medium))
            }
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        seconds < 60
            ? String(format: "%.1fs", seconds)
            : String(format: "%dm %02ds", Int(seconds) / 60, Int(seconds) % 60)
    }
}

/// No placeholder like "none reported": the schema requires every array to hold at least one statement.
private struct ReadyBody: View {
    let card: OutcomeCard
    let digest: Digest
    let why: WhyBlock?
    @State private var evidenceExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch OutcomeCard.headerLine(for: digest) {
            case .none:
                EmptyView()
            case let .note(text):
                Text(text)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case let .warning(text):
                Text(text)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            section("Summary") {
                Text(digest.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            section("Changed") { bulletList(digest.changes) }
            section("Verified") {
                Text(digest.verification).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            section("Next") { bulletList(digest.nextSteps) }
            section("Blocked") { bulletList(digest.blockers) }
            whySection

            DisclosureGroup("Evidence (\(digest.evidence.count))", isExpanded: $evidenceExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(digest.evidence.enumerated()), id: \.offset) { _, citation in
                        let unverified = digest.evidenceUnverified.contains(citation)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\u{201C}\(citation)\u{201D}")
                                .font(.caption.monospaced())
                                .foregroundStyle(unverified ? .secondary : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if unverified {
                                Text("Could not be found in the transcript.")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption.weight(.medium))
        }
    }

    @ViewBuilder
    private var whySection: some View {
        let blocks = why.map(WhyBlockPresentation.blocks(from:)) ?? []
        if !blocks.isEmpty {
            section("Why") {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        if case let .prose(text) = block {
                            Text(text).font(Typography.body).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func bulletList(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: 6) {
                    Text("•")
                    Text(item).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            }
        }
    }
}
