import SwiftUI
import Work

/// Retry resends the failed run's message, Skip goes on without it, Stop ends the loop or workflow. Click only.
struct StepFailureView: View {
    let failure: StepFailurePrompt
    let onRetry: () -> Void
    let onSkip: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text(failure.title)
                .font(Typography.paneTitle)
                .fixedSize(horizontal: false, vertical: true)
            Text(failure.skipNote)
                .font(Typography.label)
                .foregroundStyle(.secondary)
            HStack(spacing: Space.xl) {
                Spacer()
                Button("Stop", action: onStop)
                    .keyboardShortcut(.cancelAction)
                Button("Skip", action: onSkip)
                Button("Retry", action: onRetry)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xxl)
        .frame(minWidth: 420, maxWidth: 560)
        .onAppear { AppModel.trace(failure.trace) }
    }
}
