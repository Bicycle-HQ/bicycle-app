import Base
import SwiftUI
import Work

/// A typed answer is read as a verdict for edge-deciding steps ("yes" approves).
struct WorkflowQuestionView: View {
    let question: WorkflowRunner.Question
    let onAnswer: (String, WorkflowVerdict?) -> Void
    let onStop: () -> Void
    @State private var answer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text(question.stepName)
                .font(Typography.label)
                .foregroundStyle(.secondary)
            Text(question.question)
                .font(Typography.paneTitle)
                .fixedSize(horizontal: false, vertical: true)
            if !question.inputs.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xl) {
                        ForEach(Array(question.inputs.enumerated()), id: \.offset) { _, input in
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Text(input.stepName).font(Typography.label)
                                Text(input.detail)
                                    .font(Typography.label)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
            }
            TextField("Your answer", text: $answer, axis: .vertical)
                .lineLimit(2...6)
            HStack(spacing: Space.xl) {
                Button("Stop workflow", action: onStop)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if question.decides {
                    Button("Revise") { onAnswer(answer, .revise) }
                    Button("Approve") { onAnswer(answer, .approve) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Send") { onAnswer(answer, nil) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(Space.xxl)
        .frame(minWidth: 420, maxWidth: 560)
        .onAppear {
            AppModel.trace("workflow question shown: step=\(question.stepID)")
        }
    }
}
