import Base
import SwiftUI

struct FileContentView: View {
    let board: Board
    let files: BoardFilesModel
    let path: String
    var highlight: ClosedRange<Int>? = nil
    let back: () -> Void
    let showDiff: () -> Void

    @Environment(AppModel.self) private var app
    @State private var text: String?
    @State private var failed = false

    private var isChanged: Bool { files.changes.contains { $0.path == path } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.md) {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Back to files")
                Text(path).font(Typography.label.weight(.semibold)).lineLimit(1).truncationMode(.head)
                Spacer()
                if isChanged {
                    Button("Show diff", action: showDiff)
                        .controlSize(.small)
                }
                Button {
                    FileActions.openInEditor(path, board: board, app: app, folder: files.folder)
                } label: { Image(systemName: "arrow.up.forward.square") }
                    .buttonStyle(.borderless)
                    .help("Open in editor")
                    .accessibilityLabel("Open in editor")
            }
            .padding(Space.xl)
            Divider()
            if let text {
                FileTextView(text: text, highlight: highlight)
            } else if failed {
                Text("Couldn't read this file").font(Typography.body).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: path) {
            text = nil
            text = await files.fileText(path)
            failed = text == nil
        }
    }
}
